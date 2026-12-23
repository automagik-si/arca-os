#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Install a no-TPM bare-metal image on a VM shaped like a two-NVMe server and check the running node.

The image is not modified. systemd-stub takes extra kernel arguments from the VM's SMBIOS table, and they
define a shell on a second serial port, so the checks can look inside a host without a login.
"""
import argparse
import base64
import hashlib
import json
import os
import re
import shutil
import socket
import struct
import subprocess
import sys
import time
from pathlib import Path

SYSTEM, DATA = "ARCASYS01", "ARCADATA01"
MAC, ADDRESS, GATEWAY = "02:00:00:00:01:01", "192.0.2.10", "192.0.2.9"
PEER_MAC = "02:00:00:00:99:99"
DRIVE = 960197124096
MIB = 1 << 20
PROBE = """[Unit]
DefaultDependencies=no
After=local-fs.target
[Service]
ExecStart=/usr/bin/bash
StandardInput=tty
TTYPath=/dev/ttyS1
Restart=always
"""
failures = []


def check(name, passed, detail=""):
    print(f"{'PASS' if passed else 'FAIL'}  {name}" + (f"  [{detail}]" if detail else ""), flush=True)
    if not passed:
        failures.append(name)


def run(*command, **options):
    return subprocess.run(command, check=True, capture_output=True, text=True, **options).stdout


def used_drive(path, size):
    "A drive with an old partition table and old data at places a new layout will cover, and at its end."
    with open(path, "wb") as drive:
        drive.truncate(size)
    run("sfdisk", "-q", str(path), input="label: gpt\nsize=100M\nsize=+\n" if size <= 1 << 33 else "label: gpt\nsize=9G\nsize=80G\nsize=+\n")
    with open(path, "r+b") as drive:
        for offset in [101 * MIB, size // 3, size // 2, size - 3 * MIB] + [g << 30 for g in (8, 16, 80, 285, 300) if g << 30 < size]:
            drive.seek(offset)
            drive.write(os.urandom(MIB))


def digest(path):
    with open(path, "rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def esp_offset(path):
    return json.loads(run("sfdisk", "-J", str(path)))["partitiontable"]["partitions"][0]["start"] * 512


class Shell:
    "The probe's shell on the second serial port."

    def __init__(self, path):
        self.socket = socket.socket(socket.AF_UNIX)
        self.socket.connect(str(path))
        self.buffer, self.count = b"", 0

    def until(self, marker, seconds):
        deadline = time.monotonic() + seconds
        while marker not in self.buffer:
            self.socket.settimeout(max(0.1, deadline - time.monotonic()))
            try:
                data = self.socket.recv(65536)
            except TimeoutError:
                raise SystemExit(f"FAIL  the VM did not answer within {seconds} s")
            if not data:
                raise SystemExit("FAIL  the VM stopped or restarted by itself")
            self.buffer += data
        found, self.buffer = self.buffer.split(marker, 1)
        return found

    def ready(self, seconds):
        # Input typed before the shell opens the port is lost, so ask until it answers.
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            self.socket.sendall(b"stty -echo; echo rea''dy\n")
            self.socket.settimeout(3)
            try:
                while b"ready" not in self.buffer:
                    data = self.socket.recv(65536)
                    if not data:
                        raise SystemExit("FAIL  the VM stopped or restarted by itself")
                    self.buffer += data
                return
            except TimeoutError:
                continue
        raise SystemExit(f"FAIL  no answer from the probe within {seconds} s")

    def __call__(self, script, seconds=60):
        self.count += 1
        mark = f"@{self.count}@"
        code = base64.b64encode(script.encode()).decode()
        lines = ["p="] + [f"p=${{p}}{code[i:i + 500]}" for i in range(0, len(code), 500)]
        lines.append("echo $p | base64 -d >/run/probe; sh /run/probe >/run/probe.out 2>&1; r=$?; "
                     f"echo; echo '{mark}''start'; base64 /run/probe.out; echo \"{mark}\"\"end $r;\"")
        self.socket.sendall("\n".join(lines).encode() + b"\n")
        self.until(f"{mark}start".encode(), seconds)
        body = self.until(f"{mark}end ".encode(), seconds)
        code = int(self.until(b";", 10))
        return code, base64.b64decode(re.sub(rb"[^A-Za-z0-9+/=]", b"", body)).decode(errors="replace").strip()


class Wire:
    "The far end of the VM's network cable: whole Ethernet frames in UDP datagrams."

    def __init__(self):
        self.socket = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.socket.bind(("127.0.0.1", 0))
        spare = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        spare.bind(("127.0.0.1", 0))
        self.port, self.remote = self.socket.getsockname()[1], spare.getsockname()[1]
        spare.close()

    def ask(self, frame, accept, tries=5):
        for _ in range(tries):
            self.socket.sendto(frame.ljust(60, b"\0"), ("127.0.0.1", self.remote))
            deadline = time.monotonic() + 1
            while (left := deadline - time.monotonic()) > 0:
                self.socket.settimeout(left)
                try:
                    answer = self.socket.recv(65536)
                except TimeoutError:
                    break
                if accept(answer):
                    return answer
        return None


def raw_mac(text):
    return bytes.fromhex(text.replace(":", ""))


def checksum(data):
    total = sum(struct.unpack(f"!{len(data) // 2}H", data))
    while total >> 16:
        total = (total & 0xFFFF) + (total >> 16)
    return ~total & 0xFFFF


def ipv4(protocol, payload):
    head = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + len(payload), 1, 0, 64, protocol, 0,
                       socket.inet_aton(GATEWAY), socket.inet_aton(ADDRESS))
    head = head[:10] + struct.pack("!H", checksum(head)) + head[12:]
    return raw_mac(MAC) + raw_mac(PEER_MAC) + b"\x08\x00" + head + payload


def tcp_syn(port):
    pseudo = socket.inet_aton(GATEWAY) + socket.inet_aton(ADDRESS) + struct.pack("!BBH", 0, 6, 20)
    segment = struct.pack("!HHIIBBHHH", 40000, port, 1, 0, 5 << 4, 2, 1024, 0, 0)
    return segment[:16] + struct.pack("!H", checksum(pseudo + segment)) + segment[18:]


def network(wire):
    arp = b"\xff" * 6 + raw_mac(PEER_MAC) + b"\x08\x06" + struct.pack("!HHBBH", 1, 0x0800, 6, 4, 1) + \
        raw_mac(PEER_MAC) + socket.inet_aton(GATEWAY) + b"\0" * 6 + socket.inet_aton(ADDRESS)
    answer = wire.ask(arp, lambda f: f[12:14] == b"\x08\x06" and f[20:22] == b"\0\x02" and f[28:32] == socket.inet_aton(ADDRESS))
    check("the static address from the seed answers on the wire", bool(answer) and answer[22:28] == raw_mac(MAC))
    echo = struct.pack("!BBHHH", 8, 0, 0, 7, 7) + b"arca-os2"
    echo = echo[:2] + struct.pack("!H", checksum(echo)) + echo[4:]
    check("ping from the gateway", bool(wire.ask(ipv4(1, echo), lambda f: f[12:14] == b"\x08\0" and f[23] == 1 and f[34] == 0)))
    answered = wire.ask(ipv4(6, tcp_syn(22)), lambda f: f[12:14] == b"\x08\0" and f[23] == 6, tries=2)
    check("TCP port 22 gets no answer", answered is None)


class Node:
    def __init__(self, directory, code, wire):
        self.directory, self.code, self.wire = directory, code, wire
        self.boots = 0

    def start(self, data=True, medium=None, shell=True):
        self.boots += 1
        self.log = self.directory / f"boot-{self.boots}.log"
        shell_path = self.directory / f"shell-{self.boots}"
        d = self.directory

        def drive(name, device):
            return ["-drive", f"if=none,id={name},format=raw,discard=unmap,detect-zeroes=unmap,file={d}/{name}.raw", "-device", device]
        command = [
            "qemu-system-x86_64", "-machine", "q35,accel=kvm", "-cpu", "host", "-smp", "4", "-m", "6G",
            "-display", "none", "-monitor", "none", "-no-reboot",
            "-drive", f"if=pflash,unit=0,format=raw,readonly=on,file={self.code}",
            "-drive", f"if=pflash,unit=1,format=raw,file={d}/vars.fd",
            *drive("system", f"nvme,drive=system,serial={SYSTEM},bootindex=2"),
            *(drive("data", f"nvme,drive=data,serial={DATA}") if data else []),
            *drive("sata1", "ide-hd,drive=sata1,bus=ide.0,serial=SATA0001"),
            *drive("sata2", "ide-hd,drive=sata2,bus=ide.1,serial=SATA0002"),
            "-device", "qemu-xhci", *drive("usb", "usb-storage,drive=usb,serial=USB00001,removable=on"),
            *(drive(medium, f"usb-storage,id=medium,drive={medium},serial=MEDIUM01,removable=on,bootindex=1") if medium else []),
            "-qmp", f"unix:{d}/qmp-{self.boots},server=on,wait=off",
            "-netdev", f"dgram,id=lan,local.type=inet,local.host=127.0.0.1,local.port={self.wire.remote},"
                       f"remote.type=inet,remote.host=127.0.0.1,remote.port={self.wire.port}",
            "-device", f"virtio-net-pci,netdev=lan,mac={MAC}",
            "-device", "ipmi-bmc-sim,id=bmc0", "-device", "isa-ipmi-kcs,bmc=bmc0",
            "-smbios", "type=11,value=io.systemd.stub.kernel-cmdline-extra="
                       "systemd.set_credential_binary=systemd.extra-unit.vm-probe.service:"
                       f"{base64.b64encode(PROBE.encode()).decode()} systemd.wants=vm-probe.service",
            "-serial", f"file:{self.log}", "-serial", f"unix:{shell_path},server=on,wait=off",
        ]
        with open(d / f"qemu-{self.boots}.log", "w") as errors:
            self.process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=errors, stderr=errors)
        if not shell:
            return None
        while not shell_path.exists():
            if self.process.poll() is not None:
                raise SystemExit("FAIL  QEMU did not start: " + (d / f"qemu-{self.boots}.log").read_text())
            time.sleep(0.2)
        node = Shell(shell_path)
        node.ready(900)
        node("systemctl is-system-running --wait", 900)
        return node

    def unplug_medium(self):
        with socket.socket(socket.AF_UNIX) as control:
            control.connect(str(self.directory / f"qmp-{self.boots}"))
            replies = control.makefile()
            replies.readline()
            for command in ({"execute": "qmp_capabilities"}, {"execute": "device_del", "arguments": {"id": "medium"}}):
                control.sendall(json.dumps(command).encode() + b"\n")
                # Events may arrive before the reply.
                while not (reply := json.loads(replies.readline())).keys() & {"return", "error"}:
                    pass
                if "error" in reply:
                    raise SystemExit(f"FAIL  QEMU refused {command['execute']}: {reply['error']['desc']}")

    def wait_for(self, text, seconds):
        deadline = time.monotonic() + seconds
        while text not in self.console() and time.monotonic() < deadline and self.process.poll() is None:
            time.sleep(2)
        return text in self.console()

    def cut_power(self):
        self.process.kill()
        self.process.wait()

    def console(self):
        return self.log.read_text(errors="replace") if self.log.exists() else ""


def inspect(node, version, arca, encrypted_expected=False, data=True):
    def text(script, seconds=60):
        return node(script, seconds)[1]

    check("image version", text(". /usr/lib/os-release; echo $IMAGE_VERSION") == version, version)
    installed = text("/usr/local/bin/arca --version")
    check("Arca version", arca in installed, installed)
    for unit in ("arca.service", "arca-boot-ok.service", "arca-os2-storage-pools.service", "arca-perimeter.service"):
        state = text(f"systemctl is-active {unit}")
        check(f"{unit} is active", state == "active", state)
    failed = text("systemctl --failed --no-legend --plain | cut -d' ' -f1")
    check("no failed unit", failed == "", failed.replace("\n", " "))
    pools_end = int(text("systemctl show -P ExecMainExitTimestampMonotonic arca-os2-storage-pools.service") or 0)
    arca_start = int(text("systemctl show -P ExecMainStartTimestampMonotonic arca.service") or 0)
    check("Arca started after the pools were done", 0 < pools_end < arca_start, f"{(arca_start - pools_end) / 1e6:.2f} s apart")
    raw = text("cat /run/arca-os/storage-pools.json")
    report = json.loads(raw)
    print("      " + json.dumps(report), flush=True)
    check("report is root-owned, mode 0644", text("stat -c '%a %U %G' /run/arca-os/storage-pools.json") == "644 root root")
    pools = report.get("pools", [])
    check("report lists both pools", report.get("schema") == 1 and [(p["vg"], p["thinPool"]) for p in pools] ==
          [("vg_nvme0", "thin0"), ("vg_nvme1", "thin1")])
    for pool, serial, usable in zip(pools, (SYSTEM, DATA), (True, data)):
        name = f"{pool['vg']}/{pool['thinPool']}"
        check(f"{name} is on drive {serial}", pool["serial"] == serial)
        check(f"{name} reports encrypted={str(encrypted_expected).lower()}", pool["encrypted"] is encrypted_expected)
        if not usable:
            check(f"{name} carries an error", bool(pool.get("error")), pool.get("error", ""))
            continue
        check(f"{name} has no error", "error" not in pool, pool.get("error", ""))
        # The volumes of this check change the fill level, so it does not count when reports are compared.
        levels = [pool.pop("dataPercent", None), pool.pop("metadataPercent", None)]
        check(f"{name} reports its fill level", all(isinstance(level, (int, float)) and 0 <= level < 100 for level in levels), str(levels))
        facts = text(f"lvs --noheadings --nosuffix --units b --separator ' ' -o lv_size,segtype,lv_active,lv_when_full,chunk_size,"
                     f"lv_metadata_size,lv_health_status {name} | tail -n 1").split()
        check(f"{name} matches LVM", facts[:5] == [str(pool["sizeBytes"]), "thin-pool", "active", "error", "65536"], " ".join(facts))
    profile = json.loads(text("cat /run/arca-os/security-profile.json"))
    check("no TPM, volumes unencrypted, Secure Boot off", (profile["tpm2_present"], profile["encryption"], profile["secure_boot"]) ==
          (False, "none-opt-in", False), json.dumps({k: profile[k] for k in ("tpm2_present", "encryption", "secure_boot", "secure_boot_profile")}))
    links = json.loads(text("ip -j addr"))
    mine = [a["local"] for link in links if link.get("address") == MAC for a in link["addr_info"] if a["family"] == "inet"]
    check("static address on the interface with the seeded MAC", mine == [ADDRESS], " ".join(mine))
    check("hostname from the seed", text("cat /proc/sys/kernel/hostname") == "dell-vm")
    check("SATA and USB drives are not mounted or mapped", text("lsblk -nro TYPE,MOUNTPOINTS /dev/sda /dev/sdb /dev/sdc | grep -Ev '^(disk|part) ?$'") == "")
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--installer", action="store_true", help="install from a USB medium with arca-installer instead of writing the drive directly")
    parser.add_argument("image", type=Path)
    parser.add_argument("ovmf_code", type=Path, help="without Secure Boot, such as OVMF_CODE_4M.fd")
    parser.add_argument("ovmf_vars", type=Path)
    parser.add_argument("directory", type=Path, help="new directory for the VM, with 15 GB free")
    args = parser.parse_args()
    image = args.image.resolve(strict=True)
    info = dict(line.split("=", 1) for line in (image / "ca.info").read_text().splitlines())
    if (info["profile"], info["encryption_profile"], info["secure_boot_profile"]) != ("bare-metal", "no-tpm2-opt-in", "no-secure-boot-opt-in"):
        raise SystemExit("this check needs a bare-metal image with both opt-in profiles; vm-test.sh covers the others")
    run("sha256sum", "-c", "--quiet", "SHA256SUMS", cwd=image)
    version = info["image_version"]
    arca = (Path(__file__).resolve().parent.parent / "arca/arca.version").read_text().strip().removeprefix("v")
    d = args.directory.absolute()
    d.mkdir(mode=0o700)
    shutil.copy(args.ovmf_vars, d / "vars.fd")
    seed = d / "seed" / "arca-seed"
    (seed / "network").mkdir(parents=True)
    (seed / "network/10-uplink.network").write_text(
        f"[Match]\nMACAddress={MAC}\n\n[Network]\nAddress={ADDRESS}/29\nGateway={GATEWAY}\nDNS=192.0.2.53\n")
    (seed / "hostname").write_text("dell-vm\n")
    (seed / "storage.conf").write_text(f"data={DATA}\nerase={DATA}\nsystem-pool=yes\n")

    for name, size in (("system", DRIVE), ("data", DRIVE), ("sata1", 8 << 30), ("sata2", 8 << 30), ("usb", 4 << 30)):
        used_drive(d / f"{name}.raw", size)
    bystanders = {name: digest(d / f"{name}.raw") for name in ("sata1", "sata2", "usb")}
    raw = image / f"ArcaOS_{version}.raw"
    target = d / "medium.raw" if args.installer else d / "system.raw"
    run("dd", f"if={raw}", f"of={target}", "bs=4M", "conv=notrunc,fsync")
    esp = f"{target}@@{esp_offset(target)}"
    if args.installer:
        (d / "seed/arca-installer").write_text(f"target={SYSTEM}\nerase={SYSTEM}\n")
        run("mcopy", "-i", esp, str(d / "seed/arca-installer"), "::/")
    run("mcopy", "-s", "-i", esp, str(seed), "::/")

    wire = Wire()
    node = Node(d, args.ovmf_code.resolve(strict=True), wire)
    try:
        if args.installer:
            node.start(medium="medium", shell=False)
            check("the installer finished", node.wait_for("Unplug the USB disk to restart", 1800))
            node.unplug_medium()
            # QEMU runs with -no-reboot, so the restart ends it.
            node.process.wait(timeout=120)
            # Both disks share one ESP identity: the machine stops, or boots the installed drive for the first time.
            node.start(medium="medium", shell=False)
            node.wait_for("another disk already holds Arca OS 2", 300)
            check("a medium left in place does not install again", "Arca OS 2 installer: erasing" not in node.console())
            node.cut_power()

        print("== first boot", flush=True)
        shell = node.start()
        first = inspect(shell, version, arca)
        network(wire)
        check("a used erase consent is gone", shell("cat /etc/arca-os/storage.conf")[1] == f"data={DATA}\nsystem-pool=yes")
        check("the seed left the ESP", shell("ls /boot/arca-seed")[0] != 0)
        layout = shell(f"lsblk -nro PARTN,PARTLABEL,SIZE /dev/disk/by-id/nvme-*{SYSTEM} | sort -un | grep .")[1]
        print("      " + layout.replace("\n", "; "), flush=True)
        engine = shell("df --output=size -BG /var/lib/arca-engine | tail -n 1")[1]
        check("engine is mounted", engine.strip().endswith("G"), engine.strip())
        wanted = {}
        for vg, thin in (("vg_nvme0", "thin0"), ("vg_nvme1", "thin1")):
            code, out = shell(f"lvcreate -qq -y -V 4G -n probe --thinpool {thin} {vg} && dd if=/dev/urandom of=/dev/{vg}/probe "
                              f"bs=1M count=256 oflag=direct conv=fsync status=none && head -c 268435456 /dev/{vg}/probe | sha256sum", 180)
            wanted[vg] = out.split()[0] if code == 0 else ""
            check(f"a thin volume in {vg} takes data", bool(wanted[vg]), "" if code == 0 else out)
        uuids = shell("vgs --noheadings -o vg_name,vg_uuid | sort")[1]
        node.cut_power()

        def survived(shell, groups):
            for vg in groups:
                out = shell(f"lvchange -ay -K {vg}/probe && head -c 268435456 /dev/{vg}/probe | sha256sum", 180)[1]
                check(f"the volume in {vg} kept its data", bool(wanted[vg]) and wanted[vg] in out)

        print("== second boot, after a hard power-off", flush=True)
        shell = node.start()
        check("the report is unchanged", inspect(shell, version, arca) == first)
        check("the volume groups were not recreated", shell("vgs --noheadings -o vg_name,vg_uuid | sort")[1] == uuids)
        survived(shell, wanted)
        node.cut_power()

        print("== third boot, without the data drive", flush=True)
        inspect(shell := node.start(data=False), version, arca, data=False)
        survived(shell, ["vg_nvme0"])
        node.cut_power()

        print("== fourth boot, data drive back", flush=True)
        shell = node.start()
        check("both pools are back", inspect(shell, version, arca) == first)
        survived(shell, wanted)
        node.cut_power()
    finally:
        if node.boots and node.process.poll() is None:
            node.cut_power()
    for name, before in bystanders.items():
        check(f"{name} is untouched, byte for byte", digest(d / f"{name}.raw") == before)
    print(f"{len(failures)} failed: {', '.join(failures)}" if failures else "Install VM checks passed")
    sys.exit(bool(failures))


if __name__ == "__main__":
    main()
