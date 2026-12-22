# SPDX-License-Identifier: Apache-2.0
"""Prove that a build keeps the promise of Arca OS 2: install once, update for ever.

A throwaway virtual machine is installed with an image that is in use, and gets data and two microVMs in Arca. Rescue
media with the build then upgrade it. The machine must keep its data, start the build, take the next signed release and go
back from it. Without a network the build must give up by itself, so that the installed image starts again. After every
start Arca must answer and run the microVM with the content of its disk. Only then lifecycle.proof is written into the
build, and publish-build.sh publishes nothing without it.

The build is tested as it will be published. A root shell for the test comes in through kernel options that systemd-stub
reads from SMBIOS, which only the owner of the (virtual) hardware can set."""
import argparse
import base64
import gzip
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

HERE = Path(__file__).resolve().parent
MAC = "52:54:00:12:34:56"
ESP, DATA = 1, {8, 9, 10}
LOG_LIMIT = 50 << 20
# A test that is stopped takes its virtual machine with it.
CHILD = ("setpriv", "--pdeathsig", "KILL", "--")
NETWORK = f"[Match]\nMACAddress={MAC}\n\n[Network]\nAddress=10.0.2.77/24\nGateway=10.0.2.2\n"
SHELL = """[Unit]
DefaultDependencies=no
After=arca.service boot.mount arca-os2-seed.service
[Service]
ExecStart=/usr/bin/bash -c 'stty -F /dev/ttyS1 raw -echo; exec 3<>/dev/ttyS1; echo READY >&3; while read -r l <&3; do \
 t=$$(echo "$$l"|base64 -d|bash 2>&1|tail -c 99999|base64 -w0; exit $${PIPESTATUS[2]}); echo "RESULT $$? $$t" >&3; done'
"""


def say(*words):
    print(time.strftime("%H:%M:%S"), *words, flush=True)


def run(*command, **options):
    return subprocess.run([str(c) for c in command], check=True, **options)


class Machine:
    """One virtual machine, held as a child process. Nothing else is ever signalled."""

    def __init__(self, config, name, disk, tpm=None, media=None, seen=True, network=True, extra=(), memory="4G"):
        self.folder, self.text, self.ended, self.changed, self.left = Path(f"{disk}.{name}"), "", False, threading.Condition(), b""
        self.folder.mkdir(exist_ok=True)
        variables = Path(f"{disk}.vars")
        if not variables.exists():
            shutil.copyfile(config.ovmf_vars, variables)
        unit = base64.b64encode(SHELL.encode()).decode()
        options = f"systemd.set_credential_binary=systemd.extra-unit.test-shell.service:{unit} systemd.wants=test-shell.service"
        command = [
            *CHILD, "qemu-system-x86_64", "-machine", f"q35,accel=kvm,smm={'on' if config.secure else 'off'}", "-cpu", "host", "-smp", "2",
            "-m", memory, "-display", "none", "-monitor", "none",
            "-drive", f"if=pflash,unit=0,format=raw,readonly=on,file={config.ovmf_code}",
            "-drive", f"if=pflash,unit=1,format=raw,file={variables}",
            "-chardev", f"socket,id=console,path={self._listen('console')}", "-serial", "chardev:console",
            "-chardev", f"socket,id=shell,path={self._listen('shell')}", "-serial", "chardev:shell",
            "-smbios", f"type=11,value=io.systemd.stub.kernel-cmdline-extra={options}",
            "-drive", f"if=none,id=disk,format=raw,file={disk},discard=unmap,detect-zeroes=unmap",
            # Without a network the machine still has its card, and no gateway answers.
            "-netdev", "user,id=lan" if network else "hubport,hubid=0,id=lan", "-device", f"virtio-net-pci,netdev=lan,mac={MAC}",
        ]
        if config.secure:
            command += ["-global", "driver=cfi.pflash01,property=secure,value=on"]
        # OVMF connects only the devices that have a boot index, so without one it does not see the disk.
        command += ["-device", "nvme,drive=disk,serial=INSTALLED" + (",bootindex=1" if seen else "")]
        if media:
            kind, path = media
            command += ["-drive", f"if=none,id=media,format=raw,readonly=on,file={path}" + (",media=cdrom" if kind == "cd" else "")]
            command += {"usb": ["-device", "qemu-xhci", "-device", "usb-storage,drive=media,removable=on,bootindex=0"],
                        "cd": ["-device", "ide-cd,drive=media,bootindex=0"]}[kind]
        self.tpm = None
        if tpm:
            command += self._start_tpm(tpm)
        with open(self.folder / "qemu.log", "wb") as log:
            self.process = subprocess.Popen([*command, *extra], stdin=subprocess.DEVNULL, stdout=log, stderr=log)
        self.console, self.shell = self._accept("console"), self._accept("shell")
        threading.Thread(target=self._read, daemon=True).start()

    def _start_tpm(self, state):
        Path(state).mkdir(exist_ok=True)
        control = self.folder / "tpm.sock"
        control.unlink(missing_ok=True)
        with open(self.folder / "swtpm.log", "wb") as log:
            self.tpm = subprocess.Popen([*CHILD, "swtpm", "socket", "--tpm2", "--tpmstate", f"dir={state}", "--ctrl", f"type=unixio,path={control}",
                                         "--flags", "not-need-init"], stdin=subprocess.DEVNULL, stdout=log, stderr=log)
        deadline = time.monotonic() + 30
        while not control.exists():
            if self.tpm.poll() is not None or time.monotonic() > deadline:
                raise RuntimeError("swtpm did not start")
            time.sleep(0.1)
        return ["-chardev", f"socket,id=tpm,path={control}", "-tpmdev", "emulator,id=tpm0,chardev=tpm", "-device", "tpm-tis,tpmdev=tpm0"]

    def _listen(self, name):
        path = self.folder / f"{name}.sock"
        path.unlink(missing_ok=True)
        listener = socket.socket(socket.AF_UNIX)
        listener.bind(str(path))
        listener.listen(1)
        listener.settimeout(60)
        setattr(self, name, listener)
        return path

    def _accept(self, name):
        with getattr(self, name) as listener:
            return listener.accept()[0]

    def _read(self):
        size = 0
        with open(self.folder / "console.log", "ab") as log:
            while not self.ended:
                try:
                    data = self.console.recv(65536)
                except OSError:
                    data = b""
                if size < LOG_LIMIT:
                    log.write(data)
                    log.flush()
                    size += len(data)
                with self.changed:
                    self.text = (self.text + data.decode("utf-8", "replace").replace("\r", ""))[-LOG_LIMIT // 10:]
                    self.ended = not data
                    self.changed.notify_all()

    def see(self, pattern, timeout):
        """Wait until the console shows a pattern, and take everything up to it."""
        deadline = time.monotonic() + timeout
        with self.changed:
            while not (found := re.search(pattern, self.text)):
                if self.ended or time.monotonic() > deadline:
                    raise RuntimeError(f"the console never showed {pattern!r}. It ends in:\n{self.text[-2500:]}")
                self.changed.wait(1)
            seen, self.text = self.text[:found.end()], self.text[found.end():]
            return seen

    def _answer(self, word, timeout):
        deadline = time.monotonic() + timeout
        while True:
            while b"\n" in self.left:
                line, self.left = self.left.split(b"\n", 1)
                line = line.decode("ascii", "replace").strip()
                # The firmware writes to this port too, without ending its line.
                if word in line:
                    return line[line.index(word):]
            self.shell.settimeout(max(0.1, deadline - time.monotonic()))
            try:
                data = self.shell.recv(65536)
            except TimeoutError:
                data = b""
            if not data:
                raise RuntimeError(f"no {word} from the test shell. The console ends in:\n{self.text[-2500:]}")
            self.left += data

    def started(self, timeout=900):
        """Wait until a system is up, and say which version runs."""
        self._answer("READY", timeout)
        return self.sh("sed -n 's/^IMAGE_VERSION=//p' /usr/lib/os-release | tr -d '\"'").strip()

    def sh(self, script, timeout=600):
        self.tell(script)
        _, code, *text = self._answer("RESULT", timeout).split(" ")
        text = base64.b64decode(text[0]).decode("utf-8", "replace") if text else ""
        if code != "0":
            raise RuntimeError(f"exit {code} from {script[:300]!r}:\n{text[-2500:]}")
        return text

    def tell(self, script):
        """Run a command without waiting, for one that ends the system."""
        self.shell.sendall(base64.b64encode(script.encode()) + b"\n")

    def off(self, timeout=300):
        self.tell("systemctl --no-block poweroff")
        self.process.wait(timeout)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        """Cut the power. This ends only the two children held here."""
        for child in (self.process, self.tpm):
            if child:
                if child.poll() is None:
                    child.kill()
                child.wait(60)


def table(disk):
    out = run("sfdisk", "--json", disk, capture_output=True, text=True).stdout
    return {int(p["node"][len(str(disk)):].lstrip("p")): p for p in json.loads(out)["partitiontable"]["partitions"]}


def places(disk):
    return {number: (p["start"], p["size"], p["type"], p["uuid"] if number in DATA else "") for number, p in table(disk).items()}


def digests(disk):
    """The SHA-256 of every partition. Blocks of zeros are left out, so the holes of a sparse disk cost no time."""
    sums, block = {}, 1 << 16
    with open(disk, "rb", buffering=0) as file:
        for number, part in table(disk).items():
            start, end, digest = part["start"] * 512, (part["start"] + part["size"]) * 512, hashlib.sha256()
            place = start
            while place < end:
                try:
                    found = os.lseek(file.fileno(), place, os.SEEK_DATA)
                except OSError:
                    break
                place = found - (found - start) % block
                if place >= end:
                    break
                data = os.pread(file.fileno(), min(block, end - place), place)
                if data.count(0) != len(data):
                    digest.update(place.to_bytes(8, "big") + data)
                place += block
            sums[number] = digest.hexdigest()
    return sums


def mtools(tool, disk, *arguments, **options):
    return run(tool, "-i", f"{disk}@@{table(disk)[ESP]['start'] * 512}", *arguments, **options)


def boot_images(disk):
    out = mtools("mdir", disk, "-b", "::/EFI/Linux", capture_output=True, text=True).stdout
    return sorted(line.strip().rsplit("/", 1)[1] for line in out.splitlines() if line.strip().endswith(".efi"))


def copy(source, target):
    """A copy of a machine: its disk, its TPM and its firmware settings."""
    run("cp", "--sparse=always", "--no-preserve=mode", source, target)
    for part in ("vars", "tpm"):
        if Path(f"{source}.{part}").exists():
            run("cp", "-r", f"{source}.{part}", f"{target}.{part}")


def profile(folder):
    info = dict(line.split("=", 1) for line in (folder / "ca.info").read_text().splitlines() if "=" in line)
    return info["image_version"], info.get("encryption_profile", "tpm2"), info.get("secure_boot_profile", "required")


MARK = """set -eu
for folder in /var/lib/arca-os2 /var/lib/arca /var/lib/arca-engine; do
    mkdir -p "$folder/keep-me"
    head -c 8M /dev/urandom >"$folder/keep-me/file"
done
# The disk of a virtual machine that is off.
truncate -s 1G /var/lib/arca-engine/keep-me/vm.raw
mkfs.ext4 -q /var/lib/arca-engine/keep-me/vm.raw
printf 'content of a virtual machine' >/run/content
debugfs -w -R 'write /run/content content' /var/lib/arca-engine/keep-me/vm.raw 2>/dev/null
sha256sum /var/lib/*/keep-me/* >/var/lib/arca/keep-me.sha256
sync
"""
KEPT = """set -eu
sha256sum --check --quiet /var/lib/arca/keep-me.sha256
[ "$(wc -l </var/lib/arca/keep-me.sha256)" = 4 ]
[ "$(debugfs -R 'cat content' /var/lib/arca-engine/keep-me/vm.raw 2>/dev/null)" = 'content of a virtual machine' ]
e2fsck -fn /var/lib/arca-engine/keep-me/vm.raw >/dev/null 2>&1
grep -q '^Address=10.0.2.77/24$' /etc/systemd/network/10-lan.network
"""
# The only program in the microVMs. It counts its starts on its own disk and says so on its console.
GUEST = """package main

import (
	"bytes"
	"fmt"
	"os"
	"syscall"
	"time"
)

func main() {
	_ = syscall.Mount("dev", "/dev", "devtmpfs", 0, "")
	console, _ := os.OpenFile("/dev/console", os.O_WRONLY, 0)
	starts, err := os.OpenFile("/starts", os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err == nil {
		_, err = fmt.Fprintln(starts, time.Now().UnixNano())
	}
	if err == nil {
		err = starts.Sync()
	}
	for ; ; time.Sleep(time.Second) {
		lines, _ := os.ReadFile("/starts")
		first, _, _ := bytes.Cut(lines, []byte("\\n"))
		fmt.Fprintf(console, "DISK first=%s starts=%d error=%v\\n", first, bytes.Count(lines, []byte("\\n")), err)
	}
}
"""
ARCA = """set -eu
arca() { runuser -u arca -- /usr/local/bin/arca "$@"; }
call() { arca call "$1" --config /etc/arca/node.json --token-file /var/lib/arca/keep-me.token --args "$2"; }
answers() {
    for _ in $(seq 120); do ! curl -q -s --max-time 2 -o /dev/null http://localhost:7445/ || return 0; sleep 1; done
    journalctl -b -u arca -n 30 --no-pager; return 1
}
"""
TENANT = ARCA + """
answers
settings=$(jq '.kernel += {serviceCidr: "10.219.0.0/24", workspaceMicrovm: {rootfs: "workload.ext4"}, tenants: {createRate: {count: 2, perSeconds: 3600},
    maxTenants: 2, capacity: {instances: 4, cpu: 8, memory: "16GiB", disk: "64GiB"},
    defaultCaps: {instances: 4, containers: 0, virtualMachines: 4, cpu: 4, memory: "8GiB", disk: "32GiB"}}} |
    .workloads = {listen: "127.0.0.1:8088", app: {name: "apps", settings: {subnet: "10.218.0.0/24", uidRange: 21, dns: ["1.1.1.1"], egress: ["1.1.1.1"],
    kernel: "vmlinux", supervisor: "workload.ext4", scratch: "empty.ext4", helper: ["sudo", "-n", "arca-fc-helper"], maxInstances: 4}}}' /etc/arca/node.json)
printf '%s\\n' "$settings" >/etc/arca/node.new
mv -f /etc/arca/node.new /etc/arca/node.json
arca token mint --scope admin --tools tenant_create,service_create,service_logs,instance_start --id lifecycle \\
    --out /var/lib/arca/keep-me.token --config /etc/arca/node.json >/dev/null
images=/var/lib/arca-engine/store/.vm-imports
mkdir -p "$images"
chmod 0700 "$images"
cat /dev/disk/by-id/virtio-guest >"$images/linux.ext4"
chmod 0600 "$images/linux.ext4"
systemctl restart arca
answers
call tenant_create '{"id": "aaaaaaaa"}'
for name in one two; do
    call service_create '{"tenant": "aaaaaaaa", "name": "'$name'", "template": "cloud-imported-vm", "start": '"$([ $name = one ] && echo true || echo false)"',
        "settings": {"diskImage": "linux.ext4", "vcpu": 1, "memMib": 512}}'
done
"""
# A microVM must run from the same disk as before, one start later.
RUNS = ARCA + """
answers
name=@NAME@
if [ "@START@" ]; then call instance_start '{"tenant": "aaaaaaaa", "service": "'$name'"}'; fi
old=$(cat /var/lib/arca/keep-me.$name 2>/dev/null || echo ' 0')
for _ in $(seq 120); do
    now=$(call service_logs '{"tenant": "aaaaaaaa", "name": "'$name'"}' | grep -o 'DISK first=[0-9]* starts=[0-9]* error=<nil>' | tail -1 | sed 's/.*first=\\([0-9]*\\) starts=\\([0-9]*\\) .*/\\1 \\2/')
    if [ -n "$now" ] && [ "${now#* }" -gt "${old#* }" ]; then
        if [ "${old% *}" ] && [ "${now% *}" != "${old% *}" ]; then echo "microVM $name has another disk: before $old, now $now"; exit 1; fi
        echo "$now" >/var/lib/arca/keep-me.$name
        exit 0
    fi
    sleep 1
done
echo "microVM $name: before $old, now $now"
call service_logs '{"tenant": "aaaaaaaa", "name": "'$name'"}' | tail -c 3000
journalctl -b -u arca -n 30 --no-pager
exit 1
"""
UPDATER = "runuser -u arca -- sudo -n /usr/lib/arca-os2/os-update"


def guest(config):
    """A disk that starts as a microVM."""
    disk = config.work / "guest.ext4"
    if not disk.exists():
        with tempfile.TemporaryDirectory(dir=config.work) as folder:
            Path(folder, "init.go").write_text(GUEST)
            root = Path(folder, "root")
            for name in ("dev", "sbin"):
                (root / name).mkdir(parents=True)
            run("go", "build", "-trimpath", "-o", root / "sbin/init", "init.go", cwd=folder, env={**os.environ, "CGO_ENABLED": "0"})
            run("mkfs.ext4", "-q", "-E", "root_owner=0:0", "-d", root, disk, "64M")
    return ["-drive", f"if=none,id=guest,format=raw,readonly=on,file={disk}", "-device", "virtio-blk-pci,drive=guest,serial=guest"]


def runs(machine, name="one", start=False):
    machine.sh(RUNS.replace("@NAME@", name).replace("@START@", "yes" if start else ""), 900)


def install(config, image, disk):
    """The first start of a new machine, with a network setting and data."""
    version = profile(image)[0]
    copy(image / f"ArcaOS_{version}.raw", disk)
    os.truncate(disk, 300 << 30)
    with tempfile.TemporaryDirectory(dir=config.work) as folder:
        seed = Path(folder, "arca-seed")
        (seed / "network").mkdir(parents=True)
        (seed / "network/10-lan.network").write_text(NETWORK)
        mtools("mcopy", disk, "-s", seed, "::/")
    with Machine(config, "install", disk, config.tpm(disk), extra=guest(config)) as machine:
        # The first start provisions the disk. With Secure Boot it first enrolls the keys of the image and restarts.
        assert machine.started(1800) == version
        machine.sh(TENANT, 900)
        runs(machine)
        machine.sh(MARK + KEPT)
        machine.off()


def upgrade(config, media, disk, **options):
    """One start of the rescue media. The power is cut as soon as they say that they are done."""
    before, layout = digests(disk), places(disk)
    with Machine(config, "upgrade", disk, config.tpm(disk), media=media, memory="6G", **options) as machine:
        machine.see("ARCA OS 2 UPGRADE", 900)
        start = time.monotonic()
        text = machine.see(r"The machine does a (?:reboot|poweroff)", 1800)
        seconds = int(time.monotonic() - start)
    if places(disk) != layout:
        raise RuntimeError(f"the media moved a partition:\n{text}")
    after = digests(disk)
    return text, {number for number in before if before[number] != after[number]}, seconds


def confirmed(machine, version, timeout=600):
    """Wait until the running version has passed its trial."""
    machine.sh(f"""for _ in $(seq {timeout}); do
        if {UPDATER} status | jq -e '.version == "{version}" and (.trying | not)' && [ -e /boot/EFI/Linux/ArcaOS_{version}.efi ]; then exit 0; fi
        sleep 1
    done; {UPDATER} status; ls /boot/EFI/Linux; systemctl --failed --no-pager; exit 1""", timeout * 3)
    machine.sh(KEPT)
    runs(machine)


def release(config, build):
    """Sign a build the way publish-build.sh does, for the test alone. Returns its folder and what Arca sends to os-update."""
    version, encryption, secure = profile(build)
    folder = config.work / f"release-{version}"
    folder.mkdir()
    kinds = {"efi": "update-efi", "usr-x86-64": "update-usr", "usr-x86-64-verity": "update-usr-verity", "usr-x86-64-verity-sig": "update-usr-verity-signature"}
    entries, stream = [], config.work / f"{version}.release"
    for name, kind in kinds.items():
        source, = build.glob(f"ArcaOS_{version}.{name}" + ("" if name == "efi" else ".*.raw"))
        target = folder / f"{source.name}.gz"
        with open(source, "rb") as data, gzip.open(target, "wb", 1) as packed:
            shutil.copyfileobj(data, packed, 1 << 20)
        with open(target, "rb") as data:
            digest = hashlib.file_digest(data, "sha256").hexdigest()
        entries.append({"architecture": "x86_64", "component": "os", "filename": f"x86_64/{target.name}", "sha256": digest,
                        "size": target.stat().st_size, "type": kind})
    metadata = json.dumps({"format": "1.0", "channels": ["testing"], "files": entries, "origin": f"arca-os2/{encryption}/{secure}", "version": version})
    (folder / "update.json").write_text(metadata)
    run("openssl", "pkey", "-in", config.key, "-pubout", "-out", config.work / "update.pub")
    run(HERE / "sign-metadata.sh", config.key, config.work / "update.pub", folder / "update.json")
    with open(stream, "wb") as out:
        out.write((folder / "update.json.sig").read_bytes() + len(metadata).to_bytes(4, "big") + metadata.encode())
        for entry in entries:
            with open(folder / Path(entry["filename"]).name, "rb") as part:
                shutil.copyfileobj(part, out, 1 << 20)
    return folder, stream


def drive(stream):
    return ["-drive", f"if=none,id=release,format=raw,readonly=on,file={stream}", "-device", "virtio-blk-pci,drive=release,serial=release"]


def stage(machine, version, folder, stream):
    digest = hashlib.sha256((folder / "update.json").read_bytes()).hexdigest()
    machine.sh(f"set -o pipefail; head -c {stream.stat().st_size} /dev/disk/by-id/virtio-release | {UPDATER} stage {version} testing {digest}", 1800)


def expect(what, right):
    if not right:
        raise RuntimeError(f"this build cannot be released: {what}")
    say("PASS", what)


def lifecycle(config, installed, build, following):
    old, new, newer = (profile(folder)[0] for folder in (installed, build, following))
    disk = config.work / f"{old}.raw"
    say(f"installing {old}")
    install(config, installed, disk)

    text, changed, seconds = upgrade(config, ("usb", config.media), disk)
    print(text)
    expect(f"rescue media with {new} upgraded {old} in {seconds} seconds", f"ArcaOS_{new}+3-0.efi" in boot_images(disk) and f"ArcaOS_{old}.efi" in boot_images(disk))
    expect("they left the data partitions and the installed version as they were", not changed & ({2, 3, 4} | DATA))

    spare = config.work / f"{old}-no-network.raw"
    copy(disk, spare)
    with Machine(config, "run", disk, config.tpm(disk), extra=drive(config.next_stream)) as machine:
        expect(f"{new} starts", machine.started() == new)
        confirmed(machine, new)
        expect("it is confirmed, with the data, the network settings and the microVM", True)
        stage(machine, newer, config.next_folder, config.next_stream)
        expect(f"it takes the signed release {newer}", True)
        machine.tell(f"sync; {UPDATER} reboot {newer}")
        expect(f"{newer} starts", machine.started() == newer)
        confirmed(machine, newer)
        machine.tell(f"sync; {UPDATER} rollback {new}")
        expect(f"the machine goes back to {new}", machine.started() == new)
        confirmed(machine, new)
        machine.off()
    with Machine(config, "run", spare, config.tpm(spare), network=False) as machine:
        starts = []
        while old not in starts and len(starts) < 5:
            starts.append(machine.started(1200))
        expect(f"without a network {new} gives up and {old} starts again", starts == [new] * 3 + [old])
        machine.sh(KEPT)
        runs(machine)
        runs(machine, "two", start=True)
        expect("Arca answers there, and both microVMs run, the second one for the first time", True)
        machine.off()
    for path in (disk, spare):
        path.unlink()


def main():
    parser = argparse.ArgumentParser(description="Prove that installed machines can take a build, start it, update from it and go back.")
    parser.add_argument("build", type=Path, help="the build to release")
    parser.add_argument("next", type=Path, help="a newer build of the same source, which is never released")
    parser.add_argument("key", type=Path, help="an Ed25519 update key that both trust")
    parser.add_argument("ovmf_code", type=Path)
    parser.add_argument("ovmf_vars", type=Path, help="a store without keys")
    parser.add_argument("installed", type=Path, nargs="+", help="folders of every image in use with the profiles of the build, see os2/installed-images")
    parser.add_argument("--work", type=Path, default=Path("/var/tmp/arca"))
    config = parser.parse_args()

    version, *profiles = profile(config.build)
    images = {}
    for folder in config.installed:
        name = profile(folder)[0]
        with open(folder / f"ArcaOS_{name}.raw", "rb") as raw:
            images[f"{name} {hashlib.file_digest(raw, 'sha256').hexdigest()}"] = folder
    for folder in (config.next, *config.installed):
        if profile(folder)[1:] != tuple(profiles):
            sys.exit(f"{folder} has other profiles than the build")
    for line in (HERE / "../../os2/installed-images").read_text().splitlines():
        name, *others = line.split() or [""]
        if name.isdigit() and others[:2] == profiles and f"{name} {others[2]}" not in images:
            sys.exit(f"machines were installed with {name}, so name the folder of that image too")
    run("sha256sum", "--check", "--quiet", "SHA256SUMS", cwd=config.build)
    config.secure = profiles[1] == "required"
    config.tpm = lambda disk: f"{disk}.tpm" if profiles[0] == "tpm2" else None
    with tempfile.TemporaryDirectory(prefix="lifecycle.", dir=config.work) as work:
        config.work = Path(work)
        folder, _ = release(config, config.build)
        config.next_folder, config.next_stream = release(config, config.next)
        settings = ["start=auto", *(["testkeys=yes"] if "ca_mode=test" in (config.build / "ca.info").read_text().splitlines() else [])]
        run(HERE / "upgrade-media.sh", folder, "testing", config.work / "media", *settings)
        config.media = config.work / "media/arca-upgrade.iso"
        for installed in images.values():
            lifecycle(config, installed, config.build, config.next)
    sums = hashlib.sha256((config.build / "SHA256SUMS").read_bytes()).hexdigest()
    lines = [f"sums={sums}", *(f"upgraded={image}" for image in images)]
    (config.build / "lifecycle.proof").write_text("\n".join(lines) + "\n")
    say(f"PASS {version} can be released")


if __name__ == "__main__":
    main()
