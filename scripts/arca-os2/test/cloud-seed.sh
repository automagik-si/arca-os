#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
umask 022
repo=$(cd "$(dirname "$0")/../../.." && pwd)
python3 - "$repo/os2/mkosi.extra/usr/lib/arca-os2" <<'PY'
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading

lib = Path(sys.argv[1])
session = secrets.token_hex()
digest = secrets.token_hex(32)
record = f"scope=operator\nsha256={digest}\n"
declaration = "add element inet arca_perimeter ingress_tcp { 443 }\n"
valid = dict(version=1, hostname="node", node={"enabled": True}, tokens={"a.hash": record}, ingressPortsNft=declaration)
gcp = "/computeMetadata/v1/instance/attributes/arca-seed"
token = "/latest/api/token"
data = "/latest/user-data"
calls = []


class Metadata(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, body=b""):
        calls.append((self.command, self.path, status))
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_PUT(self):
        if self.path != token or self.headers.get("X-aws-ec2-metadata-token-ttl-seconds") != "60":
            return self.reply(403)
        self.reply(token_status, session.encode())

    def do_GET(self):
        if self.path == gcp:
            if self.headers.get("Metadata-Flavor") != "Google":
                return self.reply(403)
        elif self.path == data:
            if self.headers.get("X-aws-ec2-metadata-token") != session:
                return self.reply(401)
        else:
            return self.reply(400)
        self.reply(status, payload)


def executable(name, body):
    path = tmp / name
    path.write_text("#!/bin/sh\n" + body + "\n")
    path.chmod(0o755)
    return str(path)


def fresh(vendor="Google Compute Engine", field="product_name"):
    global payload, status, token_status
    calls.clear()
    payload = json.dumps(valid).encode()
    status = token_status = 200
    shutil.rmtree(root, ignore_errors=True)
    (root / "run/arca-os2").mkdir(parents=True)
    first.touch()
    state.mkdir(parents=True)
    (root / "etc/arca").mkdir(parents=True)
    (root / "etc/arca/node.json").symlink_to("/usr/lib/arca-os2/node.json")
    dmi.mkdir()
    (dmi / field).write_text(vendor + "\n")


def snapshot():
    def contents(path):
        if path.is_symlink():
            return path.readlink()
        if path.is_file():
            return path.read_bytes()
    return {p: (p.lstat().st_mode, contents(p)) for p in root.rglob("*")}


def apply(reject=False):
    before = snapshot()
    result = subprocess.run([tmp / "apply-cloud-seed"], env=env, capture_output=True, timeout=10)
    log = result.stderr + result.stdout
    for private in (session, digest, "scope=", "enabled", "ingress_tcp"):
        assert private.encode() not in log
    assert (result.returncode != 0) == reject, (calls, log)
    if reject:
        assert b"arca-os2-cloud-seed:" in log and snapshot() == before
    assert not list(root.rglob(".arca-seed.*")) and not list(root.rglob("cloud-seed.*"))


def check_file(path, mode, text):
    assert path.stat().st_mode & 0o777 == mode and path.read_text() == text


loopback = socket.inet_ntoa(struct.pack("!I", socket.INADDR_LOOPBACK))
with tempfile.TemporaryDirectory() as directory, HTTPServer((loopback, 0), Metadata) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    tmp = Path(directory)
    root = tmp / "root"
    dmi = root / "dmi"
    first = root / "run/arca-os2/first-boot"
    state = root / "var/lib/arca-os2"
    applied = state / ".cloud-seed-applied"
    esp = state / ".esp-seed-installed"
    for name in ("apply-seed", "apply-cloud-seed", "drives"):
        shutil.copy(lib / name, tmp)
    executable("boot-message", 'boot_message() { echo "$*" >&2; }')
    executable("getent", "exit 0")
    executable("ip", "exit 0")
    executable("sleep", 'echo "$1" >>"$ARCA_SEED_ROOT/../sleeps"')
    executable("curl", """
for url do :; done
case "$url" in "$ARCA_CLOUD_SEED_IMDS_URL"/*) ;; *) exit 1 ;; esac
if [ -f "$ARCA_SEED_ROOT/../offline" ]; then exit 7; fi
exec "$REAL_CURL" "$@"
""")
    executable("nft", 'test "$*" = "-c -f -" && cat >/dev/null')
    perimeter = executable("perimeter", (lib / "perimeter").read_text().replace("/usr/lib/arca-os2/", f"{lib}/"))
    env = dict(os.environ, PATH=f"{tmp}:{os.environ['PATH']}", ARCA_SEED_ROOT=str(root), REAL_CURL=shutil.which("curl"),
               ARCA_CLOUD_SEED_DMI_DIR=str(dmi), ARCA_SEED_PERIMETER=perimeter,
               ARCA_CLOUD_SEED_IMDS_URL=f"http://{loopback}:{server.server_port}")

    fresh("QEMU")
    apply()
    check_file(applied, 0o600, "")
    assert not calls
    assert not (tmp / "sleeps").exists()
    fresh()
    (tmp / "offline").touch()
    apply(reject=True)
    assert not calls and (tmp / "sleeps").read_text().splitlines() == ["1"] * 4
    (tmp / "offline").unlink()
    (tmp / "sleeps").unlink()
    for marker in (esp, applied):
        fresh()
        (root / "etc/hostname").write_text("existing")
        marker.touch()
        before = snapshot()
        apply()
        assert not calls and snapshot() == before
        marker.unlink()
        marker.symlink_to("missing")
        before = snapshot()
        apply()
        assert not calls and snapshot() == before
    fresh()
    first.unlink()
    apply()
    assert not calls and not applied.exists()

    fresh()
    apply()
    assert calls == [("GET", gcp, 200)]
    check_file(applied, 0o600, "")
    assert not esp.exists()
    check_file(root / "etc/hostname", 0o644, "node\n")
    check_file(root / "etc/arca/node.json", 0o640, '{"enabled":true}\n')
    check_file(root / "etc/arca-os/ingress-ports.nft", 0o644, declaration)
    check_file(root / "var/lib/arca/tokens/a.hash", 0o400, record)
    for path in ("var/lib/arca", "var/lib/arca/tokens"):
        assert (root / path).stat().st_mode & 0o777 == 0o700
    before = snapshot()
    apply()
    assert len(calls) == 1 and snapshot() == before

    fresh("Amazon EC2", "sys_vendor")
    apply()
    assert calls == [("PUT", token, 200), ("GET", data, 200)] and applied.exists()
    check_file(root / "var/lib/arca/tokens/a.hash", 0o400, record)
    fresh("EC2", "board_vendor")
    token_status = 403
    apply(reject=True)
    assert calls == [("PUT", token, 403)]
    for vendor, code in (("Google", 404), ("Amazon Web Services", 404), ("EC2", 200)):
        fresh(vendor, "bios_vendor")
        status, payload = code, b""
        apply()
        assert len(calls) == (1 if vendor == "Google" else 2)
        assert applied.exists() and not (root / "etc/hostname").exists()

    for code in (301, 401, 500):
        fresh()
        status = code
        apply(reject=True)
        assert calls == [("GET", gcp, code)]
    assert not (tmp / "sleeps").exists()
    for change in (
        dict(extra=True), dict(version=2), dict(version="1"), dict(hostname="bad.name"),
        dict(hostname="a\n"), dict(hostname="a"*64), dict(node=[]), dict(node=None),
        dict(tokens=[]), dict(tokens={"owner-approval.hash": record}), dict(tokens={"approved-action.hash": record}),
        dict(tokens={"../a.hash": record}), dict(tokens={"a.hash": record.rstrip()}),
        dict(tokens={"a.hash": record+"tools="+"a"*4096+"\n"}), dict(tokens={"a.hash": 1}),
        dict(ingressPortsNft="flush ruleset"), dict(ingressPortsNft="#"*16385),
        dict(ingressPortsNft="\0"), dict(ingressPortsNft=None),
    ):
        fresh()
        payload = json.dumps(valid | change).encode()
        apply(reject=True)
    for body in (b"", b"[]", b"{}", b"{", b'{"version":1}{}', b'{"version":1}\0',
                 b'{"version":0,"version":1}', b'{"version":1,"node":{"x":NaN}}',
                 b'{"version":1,"node":{"x":"\xff"}}', b'{"version":1}'.ljust(65537)):
        fresh()
        payload = body
        apply(reject=True)
    fresh()
    payload = b'{"version":1}'.ljust(65536)
    apply()
    assert applied.exists()
    # Fail the last staging copy after the other files have been staged beside their targets.
    fresh()
    (root / "etc/arca-os").mkdir()
    for path in ("var/lib/arca", "var/lib/arca/tokens"):
        (root / path).mkdir(mode=0o700)
    env["REAL_MKTEMP"] = shutil.which("mktemp")
    executable("mktemp", 'case "$1" in */tokens/*) touch "$ARCA_SEED_ROOT/../failed"; exit 1 ;; esac\nexec "$REAL_MKTEMP" "$@"')
    apply(reject=True)
    assert (tmp / "failed").exists()
    server.shutdown()
print("Cloud commissioning tests passed")
PY
