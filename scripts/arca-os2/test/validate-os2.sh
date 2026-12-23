#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
repo=$(cd "$here/../.." && pwd)
tmp=$(readlink -f "$(mktemp -d)")
trap 'python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$tmp"' EXIT

expect_failure() {
    local pattern=$1
    shift
    if "$@" > "$tmp/failure" 2>&1; then
        printf 'Unexpected success: %s\n' "$*" >&2
        exit 1
    fi
    grep -Fq -- "$pattern" "$tmp/failure" || { cat "$tmp/failure" >&2; exit 1; }
}

find "$here" "$repo/os2" -type f \( -name '*.sh' -o -name boot-message -o -perm /111 \) -print0 |
    xargs -0 shellcheck -S warning -x -P "$repo" "$repo/kernel/build-os2-kernel.sh"
grep -qxF 'MinimumVersion=27.1' "$repo/os2/mkosi.conf"
if command -v mkosi >/dev/null; then
    [[ $(mkosi --version) == 'mkosi 27.1' ]]
    mkosi -C "$repo/os2" --image-version 202601010001 summary >"$tmp/mkosi"
    grep -q 'Image ID: ArcaOS' "$tmp/mkosi"
    grep -q 'Image Version: 202601010001' "$tmp/mkosi"
    grep -Fq "$repo/os2/mkosi.prepare" "$tmp/mkosi"
    grep -Fq "$repo/os2/mkosi.postinst" "$tmp/mkosi"
    mkosi -C "$repo/os2/initrd" summary >"$tmp/initrd"
    grep -Fq "$repo/os2/initrd-tree" "$tmp/initrd"
    if grep -q 'Remove Packages: dpkg' "$tmp/initrd"; then
        printf '%s\n' 'initrd would purge dpkg before other maintainer scripts finish' >&2
        exit 1
    fi
else
    printf '%s\n' 'mkosi runtime parser unavailable; checking committed config text'
fi

PYTHONDONTWRITEBYTECODE=1 python3 - "$repo" "$tmp" "$here" <<'PY'
from configparser import ConfigParser
import json
from pathlib import Path
import re
import sys

repo, tmp, scripts = map(Path, sys.argv[1:])
sys.path.insert(0, str(scripts))
from audit import NEEDED

os2 = repo / "os2"

def config(path, section):
    parser = ConfigParser(interpolation=None, strict=False)
    parser.read(path)
    return parser[section]

slots = [
    ("esp", "esp", "2G"),
    ("usr-a", "usr", "4G"),
    ("usr-a-verity", "usr-verity", "256M"),
    ("usr-a-verity-sig", "usr-verity-sig", "1M"),
    ("usr-b", "usr", "4G"),
    ("usr-b-verity", "usr-verity", "256M"),
    ("usr-b-verity-sig", "usr-verity-sig", "1M"),
    ("root", "root", "8G"),
    ("arca-state", "linux-generic", "64G"),
    ("arca-engine", "linux-generic", "200G"),
    ("arca-pool0", "linux-generic", "8G"),
]
layout = [config(p, "Partition") for p in sorted((os2 / "repart.d").glob("*.conf"))]
assert [(p["Label"], p["Type"], p["SizeMinBytes"]) for p in layout] == slots
assert all(p["SizeMinBytes"] == p["SizeMaxBytes"] for p in layout[:-2])
assert all(p["Weight"] == ("1000" if p["Type"] == "usr-verity-sig" else "0") for p in layout[:-2])
assert "SizeMinBytes" not in config(os2 / "mkosi.repart/12-usr-verity-sig.conf", "Partition")
assert all(p["NoAuto"] == "yes" and "Format" not in p for p in layout[4:7])
assert all(p["Encrypt"] == "tpm2" for p in layout[-4:])
assert [p["MountPoint"] for p in layout[-4:-1]] == [
    "/:noexec,nodev,nosuid", "/var/lib/arca:noexec,nodev,nosuid",
    "/var/lib/arca-engine:exec,dev,nosuid",
]
engine, pool0 = layout[-2:]
pool1 = config(os2 / "mkosi.extra/usr/lib/arca-os2/data-drive.d/10-arca-pool1.conf", "Partition")
assert engine["Format"] == "xfs" and engine["SizeMaxBytes"] == "1536G" and "PaddingWeight" not in engine
# Without CopyBlocks, repart would put a file system into an encrypted pool partition.
for pool in (pool0, pool1):
    assert pool["CopyBlocks"] == "/run/arca-os2/blank" and pool["Encrypt"] == "tpm2"
    assert not any(key in pool for key in ("Format", "MountPoint", "SizeMaxBytes"))
assert (pool1["Label"], pool1["Type"]) == ("arca-pool1", "linux-generic")
assert config(os2 / "rehearsal.d/40-arca-state.conf.d/10-size.conf", "Partition")["SizeMaxBytes"] == "4G"
assert config(os2 / "rehearsal.d/50-arca-engine.conf.d/10-size.conf", "Partition")["SizeMaxBytes"] == "4G"
assert config(os2 / "rehearsal.d/60-arca-pool0.conf.d/10-size.conf", "Partition")["SizeMinBytes"] == "1G"
provision = (os2 / "initrd-tree/usr/lib/arca-os2/provision").read_text()
assert "--tpm2-pcrs=7" in provision and "--tpm2-public-key-pcrs=11" in provision
opt_in = sorted((os2 / "no-tpm2.d").glob("*/*.conf"))
assert [(p.parent.name, dict(config(p, "Partition"))) for p in opt_in] == [
    (f"{name}.conf.d", {"encrypt": "off"}) for name in ("30-root", "40-arca-state", "50-arca-engine", "60-arca-pool0")
]
assert all((os2 / "repart.d" / p.parent.name.removesuffix(".d")).exists() for p in opt_in)
assert "$tpm2 || definitions=/usr/lib/arca-os2/repart-no-tpm2.d" in provision
assert 'die "$name is not encrypted and this image requires TPM 2.0 encryption"' in provision
assert provision.index("! $tpm2 || die") < provision.index('dmsetup create "$name"')
assert provision.index('[ "$profile" = no-tpm2-opt-in ] || die') < provision.index('dmsetup create "$name"')
assert "refusing a disk that mixes encrypted and unencrypted volumes" in provision
assert provision.index("run_hooks") < provision.index("systemd-cryptsetup attach")
boot_ok = (os2 / "mkosi.extra/usr/lib/arca-os2/boot-ok").read_text()
assert 'xfs_info "$engine"' in boot_ok and "reflink=1" in boot_ok
assert "runuser -u arca -- curl -q --silent --max-time 1 --unix-socket /run/arca/arca.sock" in boot_ok
# tmpfiles tightens /root, so repart must not create it under the provisioning umask.
assert "/root" not in config(os2 / "repart.d/30-root.conf", "Partition")["MakeDirectories"].split()
tmpfiles = (os2 / "mkosi.extra/usr/lib/tmpfiles.d/arca.conf").read_text().splitlines()
assert {"d /root 0700 root root -", "z /root 0700 root root -"} <= set(tmpfiles)
jail_rules = [line for line in tmpfiles if line.split()[1:2] == ["/var/lib/arca-engine/jails"]]
assert sorted(jail_rules) == [
    "d /var/lib/arca-engine/jails 0750 root arca -",
    "z /var/lib/arca-engine/jails 0750 root arca -",
], jail_rules
assert provision.index("/usr/lib/arca-os2/security-mode") < provision.index("systemd-repart --dry-run=no")
assert 'SYSTEMD_REPART_MKFS_OPTIONS_XFS="-K -m reflink=1,crc=1"' in provision
assert "efivars/SecureBoot" not in provision
assert provision.index("/usr/lib/arca-os2/secure-boot-mode") < provision.index("systemd-repart --dry-run=no")
assert "secure_boot_profile=%s\\nsecure_boot_at_initrd=%s" in provision
assert provision.index("'1 2 3 4')") < provision.index("if $tpm2") < provision.index('[ -b "$(part 10)" ]') \
    < provision.index(": >/run/arca-os2/first-boot")
assert provision.index("'1 2 3 4')") < provision.index("        install_from_usb\n") < provision.index("if $tpm2")
assert "arca-pool" not in provision[provision.index("systemd-cryptsetup attach"):], "pools are opened by the host, not the initrd"
build = (scripts / "build.sh").read_text()
assert "enroll=manual\nif [[ $secure == required ]]; then\n    enroll=force\nfi" in build
assert build.index('cp -a "$repo/os2/." "$work/media/"') < build.index('chmod -R go-w "$work/media"')
assert '! -type l -perm /022' in (os2 / "mkosi.finalize.d/90-audit").read_text()
assert "printf '\\nsecure-boot-enroll %s\\n' \"$enroll\"" in build
esp = (os2 / "mkosi.repart/00-esp.conf").read_text()
assert esp.index("CopyFiles=/efi:/") < esp.index("CopyFiles=/boot:/")
assert not re.search(r"^\s*default\b", (os2 / "mkosi.extra/boot/loader/loader.conf").read_text(), re.M)
assert 'rm -f -- "$BUILDROOT/efi/loader/loader.conf"' in (os2 / "mkosi.finalize.d/10-loader").read_text()
assert "secure_boot_profile=" in (scripts / "audit-build.sh").read_text()
assert 'python3 "$here/esp.py" "$build/$prefix.raw" loader/loader.conf' in (scripts / "audit-build.sh").read_text()
assert '"$here/loader-policy.sh" "$build/loader.conf" "$media/mkosi.extra/boot/loader/loader.conf" "$enroll"' \
    in (scripts / "audit-build.sh").read_text()
assert "secure_boot_profile=" in (os2 / "mkosi.finalize.d/90-audit").read_text()
units = os2 / "mkosi.extra/usr/lib/systemd/system"
preset = (units.parent / "system-preset/00-arca.preset").read_text().splitlines()
assert {"enable arca-link.service", "enable arca-perimeter.service", "enable arca-security-profile.service",
        "enable arca-os2-seed.service", "enable arca-os2-cloud-seed.service",
        "enable arca-os2-storage-pools.service",
        "disable nftables.service", "disable drbd.service"} <= set(preset)
assert config(units / "systemd-networkd.service.d/arca-perimeter.conf", "Unit")["Requires"] == "arca-perimeter.service"
perimeter = config(units / "arca-perimeter.service", "Unit")
assert "network-pre.target" in perimeter["Before"].split() and perimeter["DefaultDependencies"] == "no"
assert "nft list table inet arca_perimeter" in (units.parents[1] / "arca-os2/boot-ok").read_text()
seed = config(units / "arca-os2-seed.service", "Unit")
assert seed["DefaultDependencies"] == "no" and seed["ConditionPathExists"] == "/run/arca-os2/first-boot"
assert set(seed["RequiresMountsFor"].split()) == {"/boot", "/var/lib/arca"}
assert {"boot.mount", "systemd-sysusers.service"} <= set(seed["After"].split())
assert {"arca-perimeter.service", "network-pre.target", "systemd-networkd.service", "systemd-tmpfiles-setup.service",
        "arca.service"} <= set(seed["Before"].split())
assert config(units / "arca-os2-seed.service", "Service")["Type"] == "oneshot"
assert config(units / "arca-os2-seed.service", "Install")["WantedBy"] == "sysinit.target"

cloud_name = "arca-os2-cloud-seed.service"
cloud = config(units / cloud_name, "Unit")
assert cloud["DefaultDependencies"] == "no" and cloud["ConditionPathExists"] == "/run/arca-os2/first-boot"
assert cloud["RequiresMountsFor"] == "/var/lib/arca" and cloud["Conflicts"] == "shutdown.target"
assert cloud["Requires"] == "arca-os2-seed.service"
assert {"arca-os2-seed.service", "systemd-networkd.service", "arca-perimeter.service"} <= set(cloud["After"].split())
assert {"arca.service", "arca-link.service", "arca-console.service", "shutdown.target"} <= set(cloud["Before"].split())
assert config(units / cloud_name, "Service")["ExecStart"] == "/usr/lib/arca-os2/apply-cloud-seed"
assert config(units / cloud_name, "Install")["WantedBy"] == "multi-user.target"
assert (units / "multi-user.target.wants" / cloud_name).readlink() == Path("..") / cloud_name

# A failed pool must delay Arca at most, never keep it from starting.
pools_name = "arca-os2-storage-pools.service"
pools = config(units / pools_name, "Unit")
arca_unit = config(units / "arca.service", "Unit")
assert pools_name in arca_unit["Wants"].split() and pools_name in arca_unit["After"].split()
assert pools_name not in arca_unit.get("Requires", "").split()
# Without D-Bus Arca cannot tell a stop of the host from an update of itself, and shuts no guest down.
assert {"dbus.service", "network.target"} <= set(arca_unit["After"].split())
assert config(units / "arca.service", "Service")["TimeoutStopSec"] == "2min"
# The health check reads the pool report of this boot, never an unfinished one.
assert {"arca.service", "arca-boot-ok.service"} <= set(pools["Before"].split()) and "OnFailure" not in pools
assert {"arca-os2-seed.service", "systemd-tmpfiles-setup.service"} <= set(pools["After"].split())
assert config(units / pools_name, "Service")["TimeoutStartSec"] == "8min"
# An upgrade of an older image applies no presets, so /usr itself has to enable the unit.
assert (units / "multi-user.target.wants" / pools_name).readlink() == Path("..") / pools_name
assert "L /etc/lvm/lvm.conf - - - - /usr/lib/arca-os2/lvm.conf" in tmpfiles
assert {"dm_thin_pool", "kvm"} <= set((units.parents[1] / "modules-load.d/arca.conf").read_text().split())

rules = (units.parents[1] / "arca-os2/nftables/perimeter.nft").read_text()
chain = [line.strip() for line in rules[rules.index("chain input {"):rules.index("chain fabric {")].splitlines()]
chain = [line for line in chain if line and line != "}"]
assert "type filter hook input priority filter; policy drop;" in chain
pos = {line: index for index, line in enumerate(chain)}
order = ['iif "lo" accept', 'ct state invalid counter drop comment "invalid"', "ct state established,related accept",
         'ip saddr @banned_v4 counter drop comment "banned"', 'tcp dport @admin_tcp counter drop comment "no admin ports"',
         "iifname @fabric_ifaces jump fabric", "tcp dport @ingress_tcp accept",
         "udp dport @ingress_udp accept", 'counter drop comment "default deny"']
assert [pos[line] for line in order] == sorted(pos[line] for line in order)
assert chain[-1] == 'counter drop comment "default deny"'
for name in ("SYN flood", "port scan"):
    assert sum(f'comment "{name}"' in line and "add @banned_v" in line and "limit rate over" in line
               for line in chain) == 2
sets = dict(re.findall(r"set (\w+) \{(.*?)\n\t\}", rules, re.S))
assert all("elements" not in sets[name] for name in ("ingress_tcp", "ingress_udp", "fabric_ifaces", "fabric_tcp", "fabric_udp"))
assert "elements = { 22, 7445 }" in sets["admin_tcp"]
assert all("flags dynamic, timeout" in body for name, body in sets.items() if name.startswith(("banned", "syn", "probe")))
assert not re.search(r"\b(22|ssh)\b[^\n]*accept", rules)
# The image has no /etc/protocols, so nft only resolves its built-in protocol keywords.
assert "ipv6-icmp" not in rules
assert config(units / r"var-lib-arca\x2dengine.mount", "Mount")["Options"] == "exec,dev,nosuid"
assert config(units / "arca.service", "Service")["User"] == "arca"
for name in ("arca.service", "arca-boot-ok.service"):
    assert "systemd-user-sessions.service" in config(units / name, "Unit")["After"].split()
health = config(units / "arca-boot-ok.service", "Unit")
assert {"/boot", "/var/lib/arca-engine"} == set(health["RequiresMountsFor"].split())
after_health = [line for line in (units / "arca-boot-ok.service").read_text().splitlines() if line.startswith("ExecStartPost=")]
assert after_health == ["ExecStartPost=/usr/lib/arca-os2/os-update confirm", "ExecStartPost=-/usr/lib/arca-os2/fc-images"]
# A trial has two minutes for Arca and three for the network and Arca Link, and restarts even if a unit never ends.
assert config(units / "arca-boot-ok.service", "Service")["TimeoutStartSec"] == "8min"
deadline = config(units / "arca-boot-deadline.timer", "Timer")
assert deadline["OnBootSec"] == "15min" and deadline["Unit"] == "arca-boot-fail-reboot.service"
assert (units / "timers.target.wants/arca-boot-deadline.timer").readlink() == Path("../arca-boot-deadline.timer")
for key in ("Wants", "After"):
    assert config(units / "boot.mount", "Unit")[key] == "arca-os2-esp-check.service"
assert "dirsync" in config(units / "boot.mount", "Mount")["Options"].split(",")
# Not fsck.fat -a: a repair can destroy the boot loader, so the helper tries it on a copy first. It never holds up a start.
esp_check = config(units / "arca-os2-esp-check.service", "Service")
assert esp_check["ExecStart"] == "-/usr/lib/arca-os2/os-update check-boot"
assert esp_check["TimeoutStartSec"] == "5min" and esp_check["PrivateMounts"] == "yes" and "RemainAfterExit" not in esp_check
assert "boot-complete.target" in health["Before"].split()
assert config(units / "arca-boot-ok.service", "Install")["WantedBy"] == "multi-user.target"
# An update keeps /etc, so the link ships in /usr for nodes enabled before WantedBy existed.
assert (units / "multi-user.target.wants/arca-boot-ok.service").readlink() == Path("../arca-boot-ok.service")
assert health["OnFailure"] == "arca-boot-fail-reboot.service"
reboot = config(units / "arca-boot-fail-reboot.service", "Service")
assert reboot["Type"] == "oneshot" and reboot["ExecStart"] == "/usr/lib/arca-os2/reboot-unblessed"
assert config(units / "systemd-bless-boot.service.d/arca.conf", "Unit")["Requires"] == "arca-boot-ok.service"
watchdog = config(units.parent / "system.conf.d/10-arca-watchdog.conf", "Manager")
assert watchdog["RuntimeWatchdogSec"] == "60s" and watchdog["RebootWatchdogSec"] == "5min"
# The helper publishes app images here and links them into the jails, so both sit on the engine volume.
fc = json.loads((units.parents[1] / "arca-os2/firecracker.json").read_text())
engine_mount = config(units / r"var-lib-arca\x2dengine.mount", "Mount")["Where"]
assert [Path(fc[key]).parent for key in ("images", "jails", "store")] == [Path(engine_mount)] * 3, fc
# Only root may write the folder; Arca reads it through its group.
assert [line for line in tmpfiles if line.split()[1] == fc["images"]] == [f"d {fc['images']} 0750 root arca -"]
fc_unit = units / "arca-fc-images.service"
assert config(fc_unit, "Unit")["RequiresMountsFor"] == engine_mount
assert config(fc_unit, "Unit")["Before"] == "arca.service"
assert config(fc_unit, "Unit")["After"] == "systemd-tmpfiles-setup.service boot.mount"
assert "User" not in config(fc_unit, "Service") and config(fc_unit, "Service")["RemainAfterExit"] == "yes"
assert "enable arca-fc-images.service" in preset
# A disk that hangs must not keep Arca and the health check from starting, so the unit ends and nothing requires it.
assert config(fc_unit, "Service")["TimeoutStartSec"] == "2min" and config(fc_unit, "Service")["TimeoutStopSec"] == "10s"
assert not [path for path in units.rglob("*") if path.is_file() and re.search(
    rf"^(Requires|Requisite|BindsTo|PartOf)=.*{re.escape(fc_unit.name)}", path.read_text(), re.M)]
# An update keeps /etc, so nodes installed from an earlier image start the unit through the link in /usr.
assert (units / "multi-user.target.wants" / fc_unit.name).readlink() == Path("..") / fc_unit.name
usr = units.parents[2]
pam = (usr / "lib/arca-os2/sudo.pam").read_text()
assert "pam_unix.so" in pam and "pam_nologin" not in pam
# Arca may run two programs as root. The staged release of an interrupted update goes at the next boot.
assert (usr / "lib/arca-os2/sudoers").read_text().splitlines()[-1] == \
    "arca ALL=(root) NOPASSWD: /usr/local/sbin/arca-fc-helper, /usr/lib/arca-os2/os-update"
assert "D /var/lib/arca-os2/update 0700 root root -" in (usr / "lib/tmpfiles.d/arca.conf").read_text().splitlines()
assert "L+ /etc/pam.d/sudo - - - - /usr/lib/arca-os2/sudo.pam" in (usr / "lib/tmpfiles.d/arca.conf").read_text()
# The root is created empty, so runuser for boot-ok and the console needs its own PAM service.
runuser = (usr / "lib/arca-os2/runuser.pam").read_text()
assert "auth     sufficient pam_rootok.so" in runuser and "pam_deny.so" in runuser
assert "L+ /etc/pam.d/runuser - - - - /usr/lib/arca-os2/runuser.pam" in (usr / "lib/tmpfiles.d/arca.conf").read_text()

transfers = sorted((os2 / "mkosi.extra/usr/lib/sysupdate.d").glob("*.transfer"))
assert len(transfers) == 4
for path in transfers:
    assert config(path, "Transfer") == {"protectversion": "%A", "verify": "no"}
    args = config(path, "Source")
    assert args["Type"] == "regular-file" and args["Path"] == "/var/lib/arca-os2/update"
    assert "@v" in args["MatchPattern"]
targets = [config(path, "Target") for path in transfers]
assert [t["MatchPartitionType"] for t in targets[:3]] == ["usr", "usr-verity", "usr-verity-sig"]
assert all(t["InstancesMax"] == "2" for t in targets)
# Only the restart that the owner approves gives a staged version its tries.
assert targets[-1]["TriesLeft"] == targets[-1]["TriesDone"] == "0" and targets[-1]["PathRelativeTo"] == "boot"

mkosi = config(os2 / "mkosi.conf", "Content")
assert {"panic=10", "gpt"} <= set(mkosi["KernelCommandLine"].split())
# /usr is EROFS; without this the fstab generator mounts it with rootfstype=ext4.
assert "mount.usrfstype=erofs" in mkosi["KernelCommandLine"].split()
assert "rootflags=noexec,nodev,nosuid,x-systemd.device-timeout=6min" in mkosi["KernelCommandLine"].split()
assert "mount.usrflags=ro,x-systemd.device-timeout=6min" in mkosi["KernelCommandLine"].split()
assert (os2 / "initrd-tree/usr/lib/modules-load.d/arca-os2.conf").read_text().split() == ["erofs"]
usr_mount = config(os2 / "initrd-tree/usr/lib/systemd/system/sysusr-usr.mount.d/arca-os2.conf", "Unit")
assert usr_mount["After"] == usr_mount["Wants"] == "systemd-modules-load.service"
unit = config(os2 / "initrd-tree/usr/lib/systemd/system/arca-os2-provision.service", "Unit")
service = config(os2 / "initrd-tree/usr/lib/systemd/system/arca-os2-provision.service", "Service")
assert service["TimeoutStartSec"] == "5min" and service["NotifyAccess"] == "all"
assert "systemd-modules-load.service" in unit["After"].split()
assert {"sysusr-usr.mount", "systemd-veritysetup@usr.service"} <= set(unit["Before"].split())
assert unit["OnFailure"] == "emergency.target"
assert mkosi["MicrocodeHost"] == "no"
assert {"lvm2", "thin-provisioning-tools", "wireguard-tools", "drbd-utils", "nftables"} <= NEEDED
assert "dmsetup" in config(os2 / "initrd/mkosi.conf", "Content")["Packages"].split()
assert [mkosi[key] for key in ("Timezone", "Locale", "RootPassword", "RootShell")] == [
    "UTC", "C.UTF-8", "hashed:!", "/usr/bin/false",
]
drivers = set(mkosi["KernelInitrdModules"].split())
required = set("""
ixgbe i40e ice be2net mlx4_core mlx4_en mlx4_ib mlx5_core mlx5_ib bnxt_en igb igc e1000e
r8169 tg3 bnx2 bnx2x sfc virtio_net gve ena mgag200
nvme nvme_core mpt3sas megaraid_sas smartpqi hpsa ahci sd_mod scsi_transport_sas vmd
virtio_blk virtio_scsi dm_crypt dm_verity dm_thin_pool xfs ext4 erofs overlay
kvm kvm_intel kvm_amd vhost_vsock vhost_net tun bridge nf_tables wireguard
ipmi_si ipmi_devintf ipmi_ssif ipmi_msghandler tpm_tis tpm_crb efivarfs acpi_ipmi ast virtio_gpu skx_edac
""".split())
assert required <= drivers, required - drivers
assert "drbd-utils" in mkosi["VolatilePackages"].split()
assert "drbd-utils" not in mkosi["Packages"].split()
assert "crun" not in mkosi["Packages"].split()
assert NEEDED <= set(mkosi["Packages"].split() + mkosi["VolatilePackages"].split())
kernel = set((repo / "kernel/os2.config").read_text().splitlines())
settings = {
    "CONFIG_DRM_AST=m", "CONFIG_EDAC_SKX=m", "CONFIG_CRYPTO_AES_NI_INTEL=y", "CONFIG_CRYPTO_XTS=y",
    "CONFIG_CRYPTO_SHA256=y", "CONFIG_CRYPTO_SHA512=y", "CONFIG_MEMCG=y", "CONFIG_BPF_SYSCALL=y",
    "CONFIG_ITCO_WDT=y", "CONFIG_IPMI_WATCHDOG=m", "CONFIG_I2C_I801=y",
    "CONFIG_NET_VENDOR_EMULEX=y", "CONFIG_BE2NET=m", "CONFIG_BE2NET_HWMON=y", "CONFIG_HWMON=y",
    "CONFIG_BE2NET_BE2=y", "CONFIG_BE2NET_BE3=y", "CONFIG_BE2NET_LANCER=y", "CONFIG_BE2NET_SKYHAWK=y",
    "CONFIG_BLK_DEV_DM=m", "CONFIG_DM_THIN_PROVISIONING=m", "CONFIG_WIREGUARD=m", "CONFIG_MICROCODE=y",
    "CONFIG_NFT_CT=m", "CONFIG_NFT_LIMIT=m",
    "CONFIG_NET_VENDOR_GOOGLE=y", "CONFIG_GVE=m", "CONFIG_NET_VENDOR_AMAZON=y", "CONFIG_ENA_ETHERNET=m",
    "CONFIG_NET_VENDOR_BROADCOM=y", "CONFIG_NET_VENDOR_INTEL=y", "CONFIG_NET_VENDOR_MELLANOX=y",
    "CONFIG_SCSI_HPSA=m", "CONFIG_TIGON3=m", "CONFIG_BNX2=m", "CONFIG_BNX2X=m",
    "CONFIG_PCI_IOV=y", "CONFIG_BNX2X_SRIOV=y", "CONFIG_IXGBE=m", "CONFIG_MLX4_CORE=m", "CONFIG_MLX4_EN=m",
    "CONFIG_MLX4_CORE_GEN2=y", "CONFIG_MLX4_INFINIBAND=m", "CONFIG_DRM_MGAG200=m",
    "CONFIG_FW_LOADER=y", "CONFIG_FW_LOADER_COMPRESS=y", "CONFIG_FW_LOADER_COMPRESS_XZ=y",
    "CONFIG_FW_LOADER_COMPRESS_ZSTD=y",
    "CONFIG_USB_RTL8152=m", "CONFIG_USB_NET_CDCETHER=m", "CONFIG_USB_NET_CDC_NCM=m", "CONFIG_USB_NET_AX88179_178A=m",
}
assert settings <= kernel, settings - kernel
# The initrd mounts the ESP before any module for it could load.
assert {"CONFIG_VFAT_FS=y", "CONFIG_NLS_CODEPAGE_437=y", "CONFIG_NLS_ISO8859_1=y"} <= kernel
nvidia_unit = os2 / "mkosi.extra/usr/lib/systemd/system/arca-nvidia-init.service"
assert config(nvidia_unit, "Unit")["Before"] == "arca.service"
assert config(nvidia_unit, "Unit")["ConditionPathExists"] == "/usr/share/nvidia/version"
assert config(nvidia_unit, "Service")["TimeoutStartSec"] == "2min"
assert "enable arca-nvidia-init.service" in preset
# Arca's root helper accepts the CDI spec only at this path, as JSON, and only when root owns it.
assert "cdi_out=${ARCA_NVIDIA_CDI_OUT:-/run/cdi/nvidia.json}" in (os2 / "mkosi.extra/usr/lib/arca-os2/nvidia-init").read_text().splitlines()
assert "User" not in config(nvidia_unit, "Service")
# Only build.sh adds this key, with the NVIDIA driver. An older helper refuses the whole file for it.
assert "gpuServices" not in json.loads((os2 / "mkosi.extra/usr/lib/arca-os2/firecracker.json").read_text())
# The in-tree driver is DRBD 8.4; DRBD 9 is LINBIT's out-of-tree module.
assert not any(line.startswith("CONFIG_BLK_DEV_DRBD=") for line in kernel)
audit = (scripts / "audit-build.sh").read_text()
assert 'python3 "$here/microcode.py" "$build/$prefix.efi"' in audit and "rbd amdgpu be2net r8152 cdc_ether cdc_ncm ax88179_178a" in audit
assert "mount.usrfstype=erofs" in audit and "usr/lib/modules-load.d/arca-os2.conf" in audit
assert "modinfo -F firmware" in (os2 / "mkosi.finalize.d/90-audit").read_text()

pins = repo / "scripts/arca"
tag = (pins / "arca.version").read_text().strip()
assert re.fullmatch(r"v\d+\.\d+\.\d+", tag) and re.fullmatch(r"[0-9a-f]{40}", (pins / "arca.commit").read_text().strip())
sums = dict(reversed(line.split("  ")) for line in (pins / "arca.SHA256SUMS").read_text().splitlines())
assert all(re.fullmatch(r"[0-9a-f]{64}", digest) for digest in sums.values())
assert {f"arca-{tag[1:]}-linux-x86_64", f"arca-{tag[1:]}-linux-aarch64"} <= set(sums)

def write_manifest(name, packages):
    (tmp / name).write_text(json.dumps({"packages": [{"name": p} for p in sorted(packages)]}))

write_manifest("good.json", NEEDED | {"apt", "dpkg", "gcc-14-base", "libstdc++6", "dmeventd"})
write_manifest("missing.json", NEEDED - {"systemd-repart"})
for package in ("lvm2", "thin-provisioning-tools", "wireguard-tools", "drbd-utils", "libtss2-esys-3.0.2-0t64", "libtss2-rc0t64"):
    write_manifest(f"missing-{package}.json", NEEDED - {package})
for forbidden in ("incus-osd", "lxc-utils", "docker.io", "containerd", "kubelet", "openssh-server",
                  "python3-minimal", "qemu-system-x86", "gcc-14", "clang-19", "crun"):
    write_manifest(f"{forbidden}.json", NEEDED | {forbidden})
PY
python3 "$here/audit.py" "$tmp/good.json"
expect_failure 'missing required packages: systemd-repart' python3 "$here/audit.py" "$tmp/missing.json"
for name in lvm2 thin-provisioning-tools wireguard-tools drbd-utils libtss2-esys-3.0.2-0t64 libtss2-rc0t64; do
    expect_failure "missing required packages: $name" python3 "$here/audit.py" "$tmp/missing-$name.json"
done
for name in incus-osd lxc-utils docker.io containerd kubelet openssh-server python3-minimal qemu-system-x86 gcc-14 clang-19 crun; do
    expect_failure "forbidden packages: $name" python3 "$here/audit.py" "$tmp/$name.json"
done
mkdir -p "$tmp/image/usr/"{bin,sbin/nested}
chmod -R go-w "$tmp/image"
for name in bin/apt-get bin/gcc-14 bin/cc bin/c++ sbin/nested/x86_64-linux-gnu-gcc-14 sbin/nested/dropbear sbin/nested/sshd-session; do
    touch "$tmp/image/usr/$name"
    expect_failure "forbidden executable: /usr/$name" env "BUILDROOT=$tmp/image" "$repo/os2/mkosi.finalize.d/90-audit"
    rm -- "$tmp/image/usr/$name"
done
touch "$tmp/image/usr/bin/tool"
chmod 0664 "$tmp/image/usr/bin/tool"
expect_failure 'group- or world-writable file: /usr/bin/tool' env "BUILDROOT=$tmp/image" "$repo/os2/mkosi.finalize.d/90-audit"
rm -- "$tmp/image/usr/bin/tool"
expect_failure 'missing first-boot root password credential' env "BUILDROOT=$tmp/image" "$repo/os2/mkosi.finalize.d/90-audit"
# Only the image loader.conf reaches the ESP, and it must set the enrollment mode.
mkdir -p "$tmp/loader/boot/loader" "$tmp/loader/efi/loader"
printf 'editor no\n' >"$tmp/loader/boot/loader/loader.conf"
printf '#timeout 3\n' >"$tmp/loader/efi/loader/loader.conf"
expect_failure 'sets no Secure Boot enrollment mode' env "BUILDROOT=$tmp/loader" "$repo/os2/mkosi.finalize.d/10-loader"
printf 'secure-boot-enroll manual\n' >>"$tmp/loader/boot/loader/loader.conf"
BUILDROOT=$tmp/loader "$repo/os2/mkosi.finalize.d/10-loader"
[[ ! -e $tmp/loader/efi/loader/loader.conf && -s $tmp/loader/boot/loader/loader.conf ]]

# systemd-analyze validates the units against a root containing executables and the host's dependency units.
unit_root=$tmp/unit-root
mkdir -p "$unit_root/usr/lib/systemd" "$unit_root/etc" "$unit_root/usr/local/bin" "$unit_root/usr/lib/arca-os2"
cp -a /usr/lib/systemd/system "$unit_root/usr/lib/systemd/"
cp -a "$repo/os2/"{mkosi.extra,rehearsal-tree}/usr/lib/systemd/system/. "$unit_root/usr/lib/systemd/system/"
for executable in usr/lib/arca-os2/{boot-ok,os-update,reboot-unblessed,emergency-diag,enrollment-console,link-standalone,rehearsal,rehearsal-break,rehearsal-peer,perimeter,security-profile,apply-seed,apply-cloud-seed,nvidia-init,fc-images,storage-pools} \
    usr/local/bin/arca usr/bin/test usr/sbin/fsck.fat; do
    install -D -m0755 /usr/bin/true "$unit_root/$executable"
done
printf 'ID=debian\n' >"$unit_root/etc/os-release"
systemd-analyze --root="$unit_root" verify --man=no --generators=no --recursive-errors=no \
    arca.service arca-link.service arca-boot-ok.service arca-boot-fail-reboot.service arca-console.service arca-os2-emergency-diag.service \
    arca-nvidia-init.service arca-fc-images.service \
    arca-boot-deadline.timer arca-os2-esp-check.service arca-os2-rehearsal-break.service arca-os2-rehearsal-peer.service \
    arca-os2-rehearsal.service arca-perimeter.service arca-security-profile.service arca-os2-seed.service \
    arca-os2-cloud-seed.service arca-os2-storage-pools.service boot.mount var-lib-arca.mount 'var-lib-arca\x2dengine.mount'
# The seed runs between the ESP mount and the perimeter and network without an ordering cycle.
mkdir -p "$unit_root/usr/lib/systemd/system/sysinit.target.wants"
ln -sf ../arca-os2-seed.service ../arca-perimeter.service "$unit_root/usr/lib/systemd/system/sysinit.target.wants/"
python3 "$here/test/unit-order.py" "$unit_root" multi-user.target --expect arca-os2-seed.service arca-os2-cloud-seed.service boot.mount \
    arca-os2-esp-check.service systemd-sysusers.service arca-perimeter.service network-pre.target systemd-networkd.service \
    systemd-tmpfiles-setup.service var-lib-arca.mount arca-nvidia-init.service arca-fc-images.service arca.service arca-link.service arca-console.service arca-os2-storage-pools.service
python3 "$here/test/unit-order.py" "$unit_root" emergency.target --expect arca-os2-emergency-diag.service

# Check the initrd transaction with the mount and verity units produced by systemd's generators.
initrd_root=$tmp/initrd-root
generated=$tmp/generated
mkdir -p "$initrd_root/usr/lib/systemd" "$generated"
cp -a /usr/lib/systemd/system "$initrd_root/usr/lib/systemd/"
units=$initrd_root/usr/lib/systemd/system
cp -a "$repo/os2/initrd-tree/usr/lib/systemd/system/." "$units/"
cmdline=$(python3 - "$repo/os2/mkosi.conf" <<'PY'
from configparser import ConfigParser
import sys

config = ConfigParser(interpolation=None)
config.read(sys.argv[1])
print(" ".join(config["Content"]["KernelCommandLine"].split()))
PY
)
for name in fstab veritysetup; do
    SYSTEMD_IN_INITRD=1 SYSTEMD_PROC_CMDLINE="$cmdline usrhash=111111112222333344445555555555550123456789abcdef0123456789abcdef" \
        "/usr/lib/systemd/system-generators/systemd-$name-generator" "$generated" "$generated" "$generated" \
        >"$tmp/$name-generator.log" 2>&1 || { cat "$tmp/$name-generator.log" >&2; exit 1; }
done
cp -a "$generated/." "$units/"
for volume in root usr; do
    grep -Fxq 'JobRunningTimeoutSec=6min' "$units/dev-mapper-$volume.device.d/50-device-timeout.conf"
    grep -Fxq 'After=arca-os2-provision.service' "$units/dev-mapper-$volume.device.d/arca-os2.conf"
done
python3 "$here/test/unit-order.py" "$initrd_root" initrd.target veritysetup.target \
    --expect arca-os2-provision.service systemd-modules-load.service systemd-veritysetup@usr.service sysusr-usr.mount sysroot.mount
python3 "$here/test/unit-order.py" "$initrd_root" emergency.target --expect arca-os2-emergency-diag.service

for file in lib/arca-os2/boot-message lib/arca-os2/drives lib/arca-os2/emergency-diag lib/systemd/system/arca-os2-emergency-diag.service; do
    cmp "$repo/os2/initrd-tree/usr/$file" "$repo/os2/mkosi.extra/usr/$file"
done
diag=$tmp/emergency-diag
no_awk=$tmp/no-awk
mkdir -p "$no_awk" "$diag/bin" "$diag/efivars"
for command in cat chmod cut grep jq ls mkdir mv od sed sort tail tee tr; do
    ln -s "$(command -v "$command")" "$no_awk/$command"
done
for command in lsblk sleep; do
    printf '%s\n' '#!/bin/sh' 'exit 0' >"$diag/bin/$command"
done
# In emergency mode systemd refuses the clean restart.
printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$*" >>"$SYSTEMCTL_CALLS"' 'case "$1" in is-active) echo "${PROVISION:-failed}" ;; esac' \
    '[ "$*" != "--no-block reboot" ]' >"$diag/bin/systemctl"
printf '%s\n' '#!/bin/sh' \
    "echo 'arca-os2-provision: unexpected ESP partition'" \
    "echo 'arca-os2-provision: systemd-repart failed (exit 13); check boot journal'" \
    "echo 'arca-os2-provision: installer target SERIAL01: /dev/nvme0n1 already carries LVM2_member; add erase=SERIAL01 to arca-installer to erase it'" \
    "echo 'arca-os2-provision: invalid storage.conf: repeated key; nothing was written'" \
    "echo 'arca-boot-ok: the storage pools were not checked'" \
    "echo 'arca-boot-ok: this version cannot open the storage pool arca-pool1'" \
    "echo 'PrivateKey=synthetic-fixture'" >"$diag/bin/journalctl"
chmod +x "$diag/bin/"*
touch "$diag/tty0" "$diag/ttyS0"
printf '%s\n' 'synthetic-efi-content' >"$diag/efivars/LoaderFixture"
for tree in initrd-tree mkosi.extra; do
    sed -e "s|/dev/|$diag/|g; s|/sys/firmware/efi/efivars/|$diag/efivars/|g" -e 's/\[ -c /[ -f /g' \
        "$repo/os2/$tree/usr/lib/arca-os2/emergency-diag" >"$diag/run"
    # A version on trial restarts by itself, so systemd-boot can fall back, and so does one that may be on trial.
    counter=$diag/efivars/LoaderBootCountPath-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f
    touch "$counter"
    SYSTEMCTL_CALLS=$diag/trial PATH="$diag/bin:$no_awk" /bin/sh "$diag/run" restart >/dev/null
    [[ $(tail -n 2 "$diag/trial") == $'--no-block reboot\n--force reboot' ]]
    rm "$counter"
    SYSTEMCTL_CALLS=$diag/hidden PATH="$diag/bin:$no_awk" /bin/sh "$diag/run" restart | grep -Fq 'restarts in 5 minutes'
    [[ $(tail -n 2 "$diag/hidden") == $'--no-block reboot\n--force reboot' ]]
    PROVISION=activating SYSTEMCTL_CALLS=$diag/calls PATH="$diag/bin:$no_awk" /bin/sh "$diag/run" restart
    touch "$diag/efivars/LoaderInfo-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f"
    SYSTEMCTL_CALLS=$diag/calls PATH="$diag/bin:$no_awk" /bin/sh "$diag/run" restart
    SYSTEMCTL_CALLS=$diag/calls PATH="$diag/bin:$no_awk" /bin/sh "$diag/run" >"$diag/journal"
    if grep -q reboot "$diag/calls"; then
        echo 'emergency diagnostics restarted a version that is not on trial' >&2
        exit 1
    fi
    for output in "$diag/tty0" "$diag/ttyS0" "$diag/journal"; do
        grep -Fxq 'Arca OS 2 emergency diagnostics' "$output"
        grep -Fxq 'arca-os2-provision: unexpected ESP partition' "$output"
        grep -Fxq 'arca-os2-provision: systemd-repart failed (exit 13); check boot journal' "$output"
        grep -Fxq 'arca-os2-provision: installer target SERIAL01: /dev/nvme0n1 already carries LVM2_member; add erase=SERIAL01 to arca-installer to erase it' "$output"
        grep -Fxq 'arca-os2-provision: invalid storage.conf: repeated key; nothing was written' "$output"
        if [[ $tree == mkosi.extra ]]; then
            grep -Fxq 'arca-boot-ok: the storage pools were not checked' "$output"
            grep -Fxq 'arca-boot-ok: this version cannot open the storage pool arca-pool1' "$output"
        fi
        grep -Fq 'LoaderFixture' "$output"
        if grep -Eq 'synthetic-(fixture|efi-content)|awk: not found' "$output"; then
            printf '%s\n' 'emergency diagnostics replayed sensitive input or used awk' >&2
            exit 1
        fi
    done
    rm "$diag/efivars/LoaderInfo-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f"
done
for tree in initrd-tree mkosi.extra; do
    unit=$repo/os2/$tree/usr/lib/systemd/system/arca-os2-emergency-diag.service
    grep -qxF 'ExecStopPost=/usr/lib/arca-os2/emergency-diag restart' "$unit"
    grep -qxF 'TimeoutStopSec=6min' "$unit"
done

# One release has to fit the 3 GiB slots and the 1 GiB ESP of the machines installed first.
fit=$tmp/fit
fits() {
    mkdir -p "$fit"
    truncate -s 0 "$fit/ArcaOS_1.usr-x86-64.a.raw" "$fit/ArcaOS_1.efi"
    truncate -s 4G "$fit/ArcaOS_1.usr-x86-64.a.raw"
    truncate -s "$2" "$fit/ArcaOS_1.efi"
    python3 - "$fit/ArcaOS_1.usr-x86-64-verity.b.raw" "$1" <<'PY'
import struct, sys
header = struct.pack("<8sII16s32sIIQ", b"verity", 1, 1, bytes(16), b"sha256", 4096, 4096, int(sys.argv[2]))
open(sys.argv[1], "wb").write(header.ljust(4096, b"\0"))
PY
    "$here/fit-slots.sh" "$fit" 1
}
fits 786432 480M
[[ $(stat -c %s "$fit/ArcaOS_1.usr-x86-64.a.raw") == $((3 * 1024**3)) ]]
expect_failure '/usr needs 3072 MiB, and installed machines have 3072 MiB for it' fits 786433 1M
expect_failure 'the boot image has 480 MiB, and only two' fits 1 $((480 * 1024**2 + 1))
expect_failure 'dm-verity does not cover this /usr' fits 0 1M
expect_failure 'dm-verity does not cover this /usr' fits 1048577 1M
fits 1 1M
printf data >>"$fit/ArcaOS_1.usr-x86-64.a.raw"
expect_failure 'dm-verity does not cover all of /usr' "$here/fit-slots.sh" "$fit" 1
grep -qxF '"$here/fit-slots.sh" "$work/stage" "$version"' "$here/build.sh"

# boot-ok's socket probe ignores the arca account's .curlrc and fails on a truncated reply.
ok=$tmp/boot-ok
mkdir -p "$ok/bin" "$ok/home"
printf '%s\n' 'request = "DELETE"' 'user-agent = "curlrc-fixture"' 'fail' >"$ok/home/.curlrc"
printf 'flags\t\t: fpu vmx\n' >"$ok/cpuinfo"
# BROKEN names the faults of this fixture, and KNOWN those of the version before a trial.
cat >"$ok/bin/fixture" <<'FIXTURE'
#!/bin/sh
broken() { case " ${BROKEN:-} " in *" $1 "*) ;; *) return 1 ;; esac; }
case "${0##*/} $*" in
    findmnt*)
        ! broken engine-mount || exit 1
        options=rw,relatime
        broken engine-nosuid || options=$options,nosuid
        ! broken engine-exec || options=$options,noexec
        echo "$options" ;;
    xfs_info*)
        ! broken engine-geometry || exit 1
        broken engine-reflink && echo 'meta-data=fixture reflink=0' || echo 'meta-data=fixture reflink=1' ;;
    'nft list table inet arca_perimeter') ! broken perimeter ;;
    'modprobe kvm_intel') ! broken kvm ;;
    'runuser -u arca -- test '*) ! broken kvm ;;
    'runuser -u arca -- sudo '*)
        ! broken helper || exit 1
        broken helper-answer && printf '[1]' || printf '[]' ;;
    runuser*)
        shift 3
        exec env -u CURL_HOME -u XDG_CONFIG_HOME HOME="$FIXTURE_HOME" "$@" ;;
    'systemctl is-active --quiet arca-fc-images.service') ! broken microvm-files ;;
    'systemctl is-active --quiet arca-os2-storage-pools.service') ! broken pools ;;
    'os-update check') [ -z "${UNREACHABLE:-}" ] ;;
    'os-update known '*) case " ${KNOWN:-} " in *" $2 "*) ;; *) exit 1 ;; esac ;;
    sleep*) ;;
    *) exit 1 ;;
esac
FIXTURE
for name in findmnt xfs_info nft modprobe runuser systemctl os-update sleep; do ln -s fixture "$ok/bin/$name"; done
chmod +x "$ok/bin/fixture"
sed -e 's|/proc/cpuinfo|"$CPUINFO_FIXTURE"|' -e 's|/run/arca/arca.sock|"$SOCKET_FIXTURE"|' -e 's|/dev/kvm |/dev/null |g' \
    -e 's|/usr/lib/arca-os2/os-update|os-update|' -e "s|/run/arca-os2/|$ok/run/|" \
    "$repo/os2/mkosi.extra/usr/lib/arca-os2/boot-ok" >"$ok/boot-ok"
cp "$repo/os2/mkosi.extra/usr/lib/arca-os2/boot-message" "$ok/"
cat >"$ok/server.py" <<'SERVER'
import os, socket, sys
# A relative name keeps the socket under sun_path's 108 bytes for any TMPDIR.
path, mode, log = sys.argv[1:]
os.chdir(os.path.dirname(path))
path = os.path.basename(path)
server = socket.socket(socket.AF_UNIX)
server.bind(path)
server.listen()
child = os.fork()
if child:
    with open(path + ".pid", "w") as out:
        out.write(str(child))
    os._exit(0)
devnull = os.open(os.devnull, os.O_RDWR)
for fd in (0, 1, 2):
    os.dup2(devnull, fd)
while True:
    peer, _ = server.accept()
    request = b""
    while not request.endswith(b"\r\n\r\n"):
        request += peer.recv(1)
    with open(log, "ab") as out:
        out.write(request)
    reply = {"notfound": b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n",
             "truncated": b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nshort"}[mode]
    peer.sendall(reply)
    peer.close()
SERVER
boot_ok() {
    local mode=$1
    rm -f "$ok/sock" "$ok/sock.pid" "$ok/requests"
    python3 "$ok/server.py" "$ok/sock" "$mode" "$ok/requests"
    local result=0
    (cd "$ok" && PATH="$ok/bin:$PATH" FIXTURE_HOME="$ok/home" CPUINFO_FIXTURE="$ok/cpuinfo" SOCKET_FIXTURE=sock \
        sh "$ok/boot-ok" "${@:2}") || result=$?
    kill "$(cat "$ok/sock.pid")"
    return "$result"
}
# This node has no pools, like a disk made by an older image.
[[ ! -e $ok/run ]]
boot_ok notfound
grep -q '^GET / ' "$ok/requests"
if grep -Eqi '^DELETE|curlrc-fixture' "$ok/requests"; then
    printf '%s\n' "boot-ok's curl read the arca account's .curlrc" >&2
    exit 1
fi
expect_failure 'Arca socket did not answer' boot_ok truncated
UNREACHABLE=1 expect_failure 'the machine is not as reachable as before this version' boot_ok notfound
# A fault that the version before a trial had too is no reason to refuse this one, and no other fault is excused.
declare -A faults=(
    [engine-mount]='engine is not mounted as XFS' [engine-exec]='engine requires exec,dev' [engine-nosuid]='engine requires nosuid'
    [engine-geometry]='cannot read XFS geometry' [engine-reflink]='engine requires XFS reflink=1'
    [perimeter]='the Layer 1 perimeter is not loaded' [kvm]='KVM is advertised but /dev/null is unavailable to arca'
    [microvm-files]='the microVM boot files do not match this image' [pools]='the storage pools were not checked' [helper]='Firecracker helper self-test failed'
    [helper-answer]='unexpected Firecracker helper self-test response')
# The two pools have their own cases below. os-update drops a name that is not made of letters and hyphens.
[[ $(grep -oE "fault [a-z][a-z-]{0,31} '[^']*'" "$ok/boot-ok" | wc -l) == "$((${#faults[@]} + 2))" ]]
for fault in "${!faults[@]}"; do
    BROKEN=$fault expect_failure "${faults[$fault]}" boot_ok notfound
    BROKEN=$fault KNOWN="${!faults[*]}" boot_ok notfound >"$tmp/known" 2>&1
    grep -qF "${faults[$fault]}, and so it was before this version" "$tmp/known"
    others=" ${!faults[*]} "
    BROKEN=$fault KNOWN=${others/ $fault / } expect_failure "${faults[$fault]}" boot_ok notfound
    [[ $(BROKEN=$fault boot_ok notfound faults) == "$fault" && ! -e $ok/requests ]]
done
[[ -z $(boot_ok notfound faults) ]]
[[ $(BROKEN='engine-exec engine-nosuid helper' boot_ok truncated faults | tr '\n' ' ') == 'engine-exec engine-nosuid helper ' ]]
# Arca's socket is the way to the next update, so it is never excused.
KNOWN="${!faults[*]} arca socket" expect_failure 'Arca socket did not answer' boot_ok truncated
# storage-pools.sh covers when a pool is marked; one that merely has an error does not fail the check.
for pool in pool0 pool1; do
    [[ $pool == pool0 ]] && name=system-pool || name=data-pool
    mkdir -p "$ok/run/pools/$pool"
    touch "$ok/run/pools/$pool/error"
    boot_ok notfound
    touch "$ok/run/pools/$pool/regression"
    expect_failure "this version cannot open the storage pool arca-$pool" boot_ok notfound
    KNOWN="${!faults[*]}" expect_failure "this version cannot open the storage pool arca-$pool" boot_ok notfound
    KNOWN=$name boot_ok notfound >/dev/null 2>&1
    [[ $(boot_ok notfound faults) == "$name" ]]
    rm "$ok/run/pools/$pool/regression"
done

mkdir "$tmp/bin"
printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$BOOT_STATUS"; exit "${BOOT_STATUS_EXIT:-0}"' >"$tmp/bin/bless-boot"
printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$*" >> "$REBOOT_CALLS"' >"$tmp/bin/systemctl"
printf '%s\n' '#!/bin/sh' 'printf "{\"trying\":%s}\n" "${TRYING:-false}"' 'exit "${STATUS_EXIT:-0}"' >"$tmp/bin/os-update"
chmod +x "$tmp/bin/"{bless-boot,systemctl,os-update}
printf 'IMAGE_VERSION=202601010003\n' >"$tmp/os-release"
sed -e 's|/usr/lib/systemd/systemd-bless-boot|bless-boot|; s|/usr/lib/arca-os2/os-update|os-update|' \
    -e 's|/usr/lib/os-release|"$RELEASE_FIXTURE"|' \
    "$repo/os2/mkosi.extra/usr/lib/arca-os2/reboot-unblessed" >"$tmp/reboot-unblessed"
(
    export PATH="$tmp/bin:$PATH" REBOOT_CALLS="$tmp/reboots" RELEASE_FIXTURE="$tmp/os-release"
    # A version that is not on trial stays up, also after a fallback, where systemd counts the start as well.
    for status in good bad clean indeterminate; do
        BOOT_STATUS=$status sh "$tmp/reboot-unblessed"
    done
    export STATUS_EXIT=1
    for status in good bad clean; do
        BOOT_STATUS=$status sh "$tmp/reboot-unblessed"
    done
    if BOOT_STATUS=indeterminate BOOT_STATUS_EXIT=1 sh "$tmp/reboot-unblessed"; then
        printf 'Rollback handler ignored a failed status query\n' >&2
        exit 1
    fi
    [[ ! -e $REBOOT_CALLS ]]
    BOOT_STATUS=indeterminate sh "$tmp/reboot-unblessed"
    [[ $(cat "$REBOOT_CALLS") == '--no-block reboot' ]]
    export STATUS_EXIT=0
    TRYING=true BOOT_STATUS=clean sh "$tmp/reboot-unblessed"
    [[ $(wc -l <"$REBOOT_CALLS") == 2 ]]
    printf '%s\n' '[ "$*" != "--no-block reboot" ]' >>"$tmp/bin/systemctl"
    TRYING=true BOOT_STATUS=clean sh "$tmp/reboot-unblessed"
    [[ $(tail -n 1 "$REBOOT_CALLS") == '--force reboot' ]]
)

sed 's|exec /usr/sbin/mkfs.xfs|exec printf "%s\\n"|' \
    "$repo/os2/initrd-tree/usr/lib/arca-os2/mkfs/mkfs.xfs" >"$tmp/mkfs-xfs"
bash "$tmp/mkfs-xfs" -m uuid=fixture -m reflink=1 /dev/fixture -m reflink=1,crc=1 >"$tmp/xfs-args"
printf '%s\n' -m uuid=fixture /dev/fixture -m reflink=1,crc=1 | diff -u - "$tmp/xfs-args"

# The shared lock directory stays real during dpkg's volatile package install.
mkdir -p "$tmp/lock-image/var"
ln -s /run/lock "$tmp/lock-image/var/lock"
BUILDROOT=$tmp/lock-image "$repo/os2/mkosi.prepare" final
[[ -d $tmp/lock-image/var/lock && ! -L $tmp/lock-image/var/lock ]]
BUILDROOT=$tmp/lock-image "$repo/os2/mkosi.postinst" final
[[ $(readlink "$tmp/lock-image/var/lock") == ../run/lock && ! -e $tmp/lock-image/run/lock ]]

expect_failure '--ca prod requires --prod-fingerprints' "$here/build.sh" --ca prod --check
mkdir "$tmp/pin-check"
touch "$tmp/plain-pin"
ln -s plain-pin "$tmp/linked-pin"
expect_failure 'trusted pin must be a regular file without a symlink' env "ARCA_PROD_CA_DIR=$tmp/pin-check" \
    "$here/build.sh" --ca prod --prod-fingerprints "$tmp/linked-pin" --check
if command -v cert-to-efi-sig-list >/dev/null && command -v sign-efi-sig-list >/dev/null &&
    command -v cert-to-efi-hash-list >/dev/null; then
    export ARCA_PROD_CA_DIR=$tmp/synthetic
    "$repo/scripts/arca/provision-prod-ca.sh" --ca-dir "$ARCA_PROD_CA_DIR" \
        --org 'Synthetic S0 fixture' --dbx-esl "$repo/scripts/test/dbx/revoked-efi-binary.esl" >"$tmp/ca.log" 2>&1
    cp "$ARCA_PROD_CA_DIR/FINGERPRINTS" "$tmp/trusted"
    "$here/build.sh" --ca prod --prod-fingerprints "$tmp/trusted" --check >"$tmp/verified"
    grep -q '^update_ca_sha256=' "$tmp/verified"
    sed -E 's/^(update_ca_sha256=).*/\10000000000000000000000000000000000000000000000000000000000000000/' \
        "$tmp/trusted" >"$tmp/bad"
    expect_failure 'trusted FINGERPRINTS does not match' "$here/build.sh" --ca prod --prod-fingerprints "$tmp/bad" --check
else
    printf '%s\n' 'Synthetic CA test needs efitools; run this suite again in the builder'
fi

# Plain copies of the signing key stay in memory during a build. A build that was killed leaves one, and the next removes it.
staging=$tmp/staging
mkdir -p "$staging/ca/files" "$staging/ca/certs"
for name in update-E1 secureboot-DB-1-R1; do
    openssl req -new -x509 -newkey rsa:2048 -noenc -subj "/CN=$name" -keyout "$staging/ca/certs/$name.key" \
        -out "$staging/ca/files/$name.crt" 2>/dev/null
done
for pin in update_ca:update-E1 secureboot_db1:secureboot-DB-1-R1; do
    hash=$(openssl x509 -in "$staging/ca/files/${pin#*:}.crt" -outform DER | sha256sum | cut -d' ' -f1)
    printf '%s_sha256=%s\n' "${pin%%:*}" "${hash^^}"
done >"$staging/ca/FINGERPRINTS"
sed -n '/^work=/,/"\$media\/mkosi.crt"$/p' "$here/build.sh" >"$staging/lines"
cat >"$staging/build" <<'EOF'
set -euo pipefail
umask 077
source "$here/common.sh"
source "$staging/lines"
key=$(realpath -e "$media/mkosi.key")
[[ $(stat -f -c %T "$key") == tmpfs && $(stat -c %a "$key") == 600 ]]
cmp "$key" "$bundle/certs/secureboot-DB-1-R1.key"
if grep -rl -e '-----BEGIN .*PRIVATE KEY' "$work"; then exit 1; fi
printf '%s\n' "$keydir" "$work" >"$staging/$name"
eval "${1:-}"
EOF
stage_key() { # NAME [COMMANDS at the end of the build]
    name=$1 ca=${ca:-test} pin=${pin:-} bundle=${bundle:-} ARCA_TEST_CA_DIR=$staging/ca \
        bash "$staging/build" "${2:-}"
}
left_nothing() {
    local path
    while read -r path; do [[ ! -e $path ]] || { printf 'left behind: %s\n' "$path" >&2; exit 1; }; done <"$staging/$1"
}
export here repo staging
ca='' pin=''
stage_key first >"$staging/log" 2>&1 || { cat "$staging/log" >&2; exit 1; }
left_nothing first
# shellcheck disable=SC2016
if (stage_key killed 'kill -KILL $$') >"$staging/log" 2>&1; then exit 1; fi
[[ -d $(head -n 1 "$staging/killed") ]]
# While one build runs, another one removes the copy of the killed build and nothing else.
export -f stage_key
# shellcheck disable=SC2016
stage_key running 'stage_key second; [[ -e $key ]]' >"$staging/log" 2>&1 || { cat "$staging/log" >&2; exit 1; }
head -n 1 "$staging/killed" >"$staging/killed-key"
for name in killed-key running second; do left_nothing "$name"; done
if [[ -s $tmp/trusted ]]; then
    ca=prod pin=$tmp/trusted bundle=$ARCA_PROD_CA_DIR stage_key production >"$staging/log" 2>&1 || { cat "$staging/log" >&2; exit 1; }
    left_nothing production
fi
python3 -c 'import shutil,sys; shutil.rmtree(sys.argv[1])' "$(tail -n 1 "$staging/killed")"

# An update index is still checked and published after the CA has ended, and only with the right CA.
mkdir -p "$staging/tree"
for name in ended strange; do
    openssl req -new -x509 -newkey rsa:2048 -noenc -subj "/CN=$name" -not_before 20200101000000Z -not_after 20200102000000Z \
        -keyout "$staging/$name.key" -out "$staging/$name.crt" 2>/dev/null
done
echo '{}' >"$staging/tree/index.json"
openssl smime -text -sign -signer "$staging/ended.crt" -inkey "$staging/ended.key" -in "$staging/tree/index.json" \
    -out "$staging/tree/index.sjson"
sed -n '/^verify_meta()/,/^}/p' "$here/publish-build.sh" >"$staging/verify"
# shellcheck disable=SC2016
verify_index() { chain=$staging/$1.crt tree=$staging/tree work=$staging bash -euc 'source "$1"; verify_meta index' _ "$staging/verify"; }
verify_index ended
expect_failure 'certificate verify error' verify_index strange

openssl genpkey -algorithm ED25519 -out "$tmp/signing.key"
openssl pkey -in "$tmp/signing.key" -pubout -out "$tmp/signing.pub"
for file in index update; do
    printf '{"version":"202601010001"}\n' > "$tmp/$file.json"
    "$here/sign-metadata.sh" "$tmp/signing.key" "$tmp/signing.pub" "$tmp/$file.json"
    [[ $(stat -c %s "$tmp/$file.json.sig") == 64 ]]
    printf '\n' >>"$tmp/$file.json"
    expect_failure 'Signature Verification Failure' openssl pkeyutl -verify -rawin -pubin \
        -inkey "$tmp/signing.pub" -sigfile "$tmp/$file.json.sig" -in "$tmp/$file.json"
done
# The release layout Arca reads: the version with its files, and the channel with the same signed metadata.
release=$tmp/release/202601010001
mkdir -p "$release/x86_64"
expect_failure 'is later than now in UTC' "$here/release-assets.sh" "$tmp/release" 209901010000 testing "$tmp/assets"
printf 'part' >"$release/x86_64/ArcaOS_202601010001.efi.gz"
jq -n --arg sha256 "$(printf part | sha256sum | cut -d' ' -f1)" '{version: "202601010001", channels: ["testing"],
    origin: "arca-os2/tpm2/required", files: [{component: "os", type: "update-efi", size: 4, sha256: $sha256,
    filename: "x86_64/ArcaOS_202601010001.efi.gz"}, {component: "os", type: "image-raw", size: 9, sha256: "", filename: "x86_64/a.img.gz"}]}' \
    >"$release/update.json"
expect_failure 'publish and sign the version first' "$here/release-assets.sh" "$tmp/release" 202601010001 testing "$tmp/assets"
"$here/sign-metadata.sh" "$tmp/signing.key" "$tmp/signing.pub" "$release/update.json"
expect_failure 'not in the stable channel' "$here/release-assets.sh" "$tmp/release" 202601010001 stable "$tmp/assets"
expect_failure 'nothing proves that installed machines can take this version' \
    "$here/release-assets.sh" "$tmp/release" 202601010001 testing "$tmp/assets"
echo proof >"$release/lifecycle.proof"
expect_failure 'the tree has no ArcaOS_202601010001.crun-source.tar' \
    "$here/release-assets.sh" "$tmp/release" 202601010001 testing "$tmp/assets"
[[ ! -e $tmp/assets ]]
printf 'sources\n' >"$release/ArcaOS_202601010001.crun-source.tar"
"$here/release-assets.sh" "$tmp/release" 202601010001 testing "$tmp/assets" >/dev/null
[[ $(cd "$tmp/assets" && find . -type f | LC_ALL=C sort | tr '\n' ' ') == "\
./arca-os2-tpm2-required-202601010001/ArcaOS_202601010001.crun-source.tar \
./arca-os2-tpm2-required-202601010001/ArcaOS_202601010001.efi.gz \
./arca-os2-tpm2-required-202601010001/update.json ./arca-os2-tpm2-required-202601010001/update.json.sig \
./arca-os2-tpm2-required-testing/update.json ./arca-os2-tpm2-required-testing/update.json.sig " ]]
mkdir "$tmp/efivars" "$tmp/existing-certs"
openssl req -new -x509 -key "$tmp/signing.key" -subj /CN=Intake-fixture -outform DER -out "$tmp/intake.der"
python3 - "$tmp" <<'PY'
from pathlib import Path
import struct
import sys
import uuid

root = Path(sys.argv[1])
guid = uuid.UUID("a5c059a1-94e4-4aa7-87b5-ab155c2bf072").bytes_le

def esl(der):
    entry = bytes(16) + der
    return guid + struct.pack("<III", 28 + len(entry), 0, len(entry)) + entry

db = root / "efivars/dbDefault-8be4df61-93ca-11d2-aa0d-00e098032b8c"
db.write_bytes(bytes(4) + esl(b"invalid") + esl((root / "intake.der").read_bytes()))
PY
printf '%s\n' '#!/bin/sh' 'printf "modprobe %s\n" "$*"; exit 1' >"$tmp/bin/modprobe"
printf '%s\n' '#!/bin/sh' 'printf "ipmitool %s\n" "$*"' >"$tmp/bin/ipmitool"
printf '%s\n' '#!/bin/sh' 'printf "tpm2_getcap %s\n" "$*"' >"$tmp/bin/tpm2_getcap"
chmod +x "$tmp/bin/"{modprobe,ipmitool,tpm2_getcap}
sed 's|^uefi=.*|uefi=$UEFI_FIXTURE|' "$here/hardware-intake.sh" >"$tmp/hardware-intake"
PATH="$tmp/bin:$PATH" UEFI_FIXTURE="$tmp/efivars" sh "$tmp/hardware-intake" --sanitized \
    --cert-dir "$tmp/existing-certs" >"$tmp/intake" 2>"$tmp/intake-warnings"
for line in 'CPU, memory and NUMA' 'PCI IDs and bindings' 'TPM 2.0 devices and PCR banks' 'dbDefault' 'IPMI and BMC'; do
    grep -Fq "$line" "$tmp/intake"
done
grep -Fxq 'Warning: could not parse dbDefault X.509 entry 1' "$tmp/intake-warnings"
grep -Fxq 'dbDefault X.509 entries reported: 2' "$tmp/intake"
grep -Fq 'CN=Intake-fixture' <(tr -d ' ' <"$tmp/intake")
grep -Fxq 'tpm2_getcap properties-fixed' "$tmp/intake"
grep -Fxq 'modprobe -a ipmi_si ipmi_devintf' "$tmp/intake"
grep -Fxq 'ipmitool mc info' "$tmp/intake"
cmp "$tmp/intake.der" "$tmp/existing-certs/dbDefault-2.der"

# Encryption profile: only an explicit opt-in image without any TPM 2.0 device runs unencrypted.
mkdir "$tmp/stub"
printf '%s\n' '#!/bin/sh' '[ "$*" = "settle --timeout=10" ] && exit "${SETTLE_RESULT:-0}"' >"$tmp/stub/udevadm"
chmod +x "$tmp/stub/udevadm"
security_mode() {
    local dir entry
    dir=$(mktemp -d "$tmp/mode.XXXXXX")
    mkdir -p "$dir/dev" "$dir/sys/class" "$dir/acpi"
    [[ $1 == default ]] || printf '%s\n' "$1" >"$dir/profile"
    shift
    for entry in "$@"; do
        if [[ $entry == *=* ]]; then
            mkdir -p "$dir/${entry%/*}"
            printf '%s\n' "${entry#*=}" >"$dir/${entry%%=*}"
        elif [[ $entry == */ ]]; then
            mkdir -p "$dir/$entry"
        else
            mkdir -p "$dir/${entry%/*}"
            touch "$dir/$entry"
        fi
    done
    sed -e "s|/usr/lib/arca-os2/encryption-profile|$dir/profile|g" -e "s|/dev|$dir/dev|g" \
        -e "s|/sys/class|$dir/sys/class|g" -e 's/\[ -c /[ -f /' \
        "$repo/os2/initrd-tree/usr/lib/arca-os2/security-mode" >"$dir/run"
    cp "$repo/os2/initrd-tree/usr/lib/arca-os2/boot-message" "$dir/"
    PATH="$tmp/stub:$PATH" ARCA_OS2_ACPI_TABLES_DIR="$dir/acpi" sh "$dir/run"
}
tpm1=sys/class/tpm/tpm0/tpm_version_major=1
tpm2=sys/class/tpm/tpm0/tpm_version_major=2
tpm1_result=$(security_mode no-tpm2-opt-in "$tpm1" dev/tpm0 acpi/TCPA 2>"$tmp/tpm1-warning")
[[ $tpm1_result == 'no-tpm2-opt-in false' ]]
grep -Fxq 'arca-os2-provision: TPM 1.2 chip(s) ignored under no-tpm2-opt-in; no TPM 2.0 present' "$tmp/tpm1-warning"
expect_failure 'only TPM 1.2 found; TPM 2.0 required' security_mode default "$tpm1" dev/tpm0
expect_failure 'TPM 2.0 resource manager missing' security_mode no-tpm2-opt-in "$tpm2" dev/tpm0
expect_failure 'cannot read TPM version' security_mode no-tpm2-opt-in dev/tpm0
expect_failure 'unknown TPM version' security_mode no-tpm2-opt-in sys/class/tpm/tpm0/tpm_version_major=3 dev/tpm0
expect_failure 'firmware advertises ACPI TPM2 table but no TPM 2.0 kernel device bound; refusing plaintext fallback' \
    security_mode default acpi/TPM2
expect_failure 'firmware advertises ACPI TPM2 table' security_mode default "$tpm1" dev/tpm0 acpi/TPM2
# A TPM 2.0 that is switched off can leave its ACPI table behind.
[[ $(security_mode no-tpm2-opt-in acpi/TPM2 2>"$tmp/tpm2-off") == 'no-tpm2-opt-in false' ]]
grep -Fxq 'arca-os2-provision: firmware advertises a TPM 2.0 that is off or does not answer; new volumes stay unencrypted under no-tpm2-opt-in' "$tmp/tpm2-off"
[[ $(security_mode no-tpm2-opt-in "$tpm1" dev/tpm0 acpi/TPM2) == 'no-tpm2-opt-in false' ]]
expect_failure 'TPM 1.2 chip has a TPM 2.0 resource manager' security_mode no-tpm2-opt-in "$tpm1" dev/tpmrm0
expect_failure 'TPM 2.0 resource manager missing' security_mode default
expect_failure 'TPM 2.0 resource manager missing' security_mode no-tpm2-opt-in "$tpm2" sys/class/tpm/tpm0/pcr-sha256/
expect_failure 'SHA-256 PCR bank is not allocated' security_mode no-tpm2-opt-in "$tpm2" dev/tpmrm0
expect_failure 'cannot read TPM version' security_mode no-tpm2-opt-in "$tpm2" dev/tpmrm1 sys/class/tpm/tpm0/pcr-sha256/
expect_failure 'ambiguous TPM hardware' security_mode no-tpm2-opt-in "$tpm2" sys/class/tpm/tpm1/tpm_version_major=2
expect_failure 'ambiguous TPM hardware' security_mode no-tpm2-opt-in dev/tpm-foo
SETTLE_RESULT=1 expect_failure 'could not settle TPM device discovery' security_mode no-tpm2-opt-in
expect_failure 'unknown encryption profile silent' security_mode silent
[[ $(security_mode default "$tpm2" dev/tpmrm0 sys/class/tpm/tpm0/pcr-sha256/) == 'tpm2 true' ]]
[[ $(security_mode no-tpm2-opt-in "$tpm1" dev/tpm0 sys/class/tpm/tpm1/tpm_version_major=2 \
    dev/tpm1 dev/tpmrm1 sys/class/tpm/tpm1/pcr-sha256/ acpi/TPM2) == 'tpm2 true' ]]
[[ $(security_mode no-tpm2-opt-in sys/class/tpm/) == 'no-tpm2-opt-in false' ]]
[[ $(security_mode no-tpm2-opt-in) == 'no-tpm2-opt-in false' ]]
expect_failure 'unknown encryption profile: none' "$here/build.sh" --encryption-profile none --check

# Secure Boot profile: only an explicit opt-in image boots without Secure Boot, and enforcing stays reported.
secure_boot_mode() {
    local dir=$tmp/secure-$1-$2
    mkdir -p "$dir"
    [[ $1 == default ]] || printf '%s\n' "$1" >"$dir/profile"
    case "$2" in
        on) printf '\007\000\000\000\001' >"$dir/SecureBoot" ;;
        off) printf '\007\000\000\000\000' >"$dir/SecureBoot" ;;
    esac
    sed -e "s|/usr/lib/arca-os2/secure-boot-profile|$dir/profile|g" \
        -e "s|/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c|$dir/SecureBoot|" \
        "$repo/os2/initrd-tree/usr/lib/arca-os2/secure-boot-mode" >"$dir/run"
    cp "$repo/os2/initrd-tree/usr/lib/arca-os2/boot-message" "$dir/"
    sh "$dir/run"
}
for profile in default required; do
    for state in absent off; do
        expect_failure 'enable Secure Boot or enter UEFI setup mode' secure_boot_mode "$profile" "$state"
    done
done
expect_failure 'unknown secure boot profile silent' secure_boot_mode silent on
[[ $(secure_boot_mode default on) == 'required true' ]]
[[ $(secure_boot_mode no-secure-boot-opt-in absent) == 'no-secure-boot-opt-in false' ]]
[[ $(secure_boot_mode no-secure-boot-opt-in off) == 'no-secure-boot-opt-in false' ]]
[[ $(secure_boot_mode no-secure-boot-opt-in on) == 'no-secure-boot-opt-in true' ]]
expect_failure 'unknown secure boot profile: silent' "$here/build.sh" --secure-boot-profile silent --check

# Telemetry reports the posture the initrd recorded and never fails.
printf '%s\n' '#!/bin/sh' '[ "$*" = "-rn -M /usr -o MAJ:MIN" ] || exit 1' \
    'echo "${USR_DEVICE:-253:3}"' >"$tmp/stub/findmnt"
printf '%s\n' '#!/bin/sh' '[ "$*" = "table -- usr" ] || exit 1' \
    'echo "0 6291456 verity 1 /dev/sda2 /dev/sda3 4096 4096"' >"$tmp/stub/dmsetup"
printf '%s\n' '#!/bin/sh' 'echo "root:!:20000:0:99999:7:::"' >"$tmp/stub/getent"
chmod +x "$tmp/stub/"{findmnt,dmsetup,getent}
security_profile() {
    local root=$tmp/profile-$1
    mkdir -p "$root/run/arca-os2" "$root/usr/lib/arca-os2" "$root/sys/firmware/efi/efivars"
    mkdir -p "$root/sys/dev/block/253:3/dm"
    printf '%s\n' usr >"$root/sys/dev/block/253:3/dm/name"
    printf '%s\n' "$2" >"$root/usr/lib/arca-os2/encryption-profile"
    printf '%s\n' "${@:4}" >"$root/run/arca-os2/posture"
    [[ -z ${SB_PROFILE:-} ]] || printf '%s\n' "$SB_PROFILE" >"$root/usr/lib/arca-os2/secure-boot-profile"
    if [[ ${SB_STATE:-on} == on ]]; then
        printf '\007\000\000\000\001' >"$root/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c"
    fi
    if [[ $3 == tpm ]]; then
        mkdir -p "$root/dev" "$root/sys/class/tpm/tpm1/pcr-sha256"
        touch "$root/dev/tpmrm1"
    elif [[ $3 == tpm1 ]]; then
        mkdir -p "$root/dev" "$root/sys/class/tpm/tpm0"
        printf '1\n' >"$root/sys/class/tpm/tpm0/tpm_version_major"
        touch "$root/dev/tpm0"
    fi
    sed -e "s#/run/#$root/run/#g" -e "s#/sys/#$root/sys/#g" -e "s#/usr/lib/arca-os#$root/usr/lib/arca-os#g" \
        -e "s#/usr/sbin/#$root/usr/sbin/#g" -e "s#/usr/bin/#$root/usr/bin/#g" \
        -e "s#/dev/tpmrm\*#$root/dev/tpmrm*#" -e 's/\[ -c /[ -f /' \
        "$repo/os2/mkosi.extra/usr/lib/arca-os2/security-profile" >"$root/run.sh"
    PATH="$tmp/stub:$no_awk" /bin/sh "$root/run.sh" >"$root/log"
    cat "$root/run/arca-os/security-profile.json"
}
security_profile opt-in no-tpm2-opt-in tpm1 profile=no-tpm2-opt-in tpm2_present=false \
    volume_root=none-opt-in volume_arca-state=none-opt-in volume_arca-engine=none-opt-in >"$tmp/opt-in.json"
jq -e '.profile == "no-tpm2-opt-in" and .encryption == "none-opt-in" and .tpm2_present == false and .verity
    and .secure_boot and .secure_boot_enforced and .uki_signed and .root_locked and (.ssh_server | not) and (.package_manager | not)
    and (.warnings | index("data volumes are unencrypted by explicit no-tpm2-opt-in") != null)' "$tmp/opt-in.json" >/dev/null
grep -q '^<4>Security warning: data volumes are unencrypted' "$tmp/profile-opt-in/log"
security_profile sealed tpm2 tpm profile=tpm2 tpm2_present=true \
    volume_root=luks2-tpm2 volume_arca-state=luks2-tpm2 volume_arca-engine=luks2-tpm2 >"$tmp/sealed.json"
jq -e '.encryption == "luks2-tpm2" and .tpm2_present and .warnings == [] and .unlock_hooks == []
    and .secure_boot_profile == "required" and .secure_boot' "$tmp/sealed.json" >/dev/null
SB_PROFILE=no-secure-boot-opt-in SB_STATE=absent security_profile no-secure-boot tpm2 tpm profile=tpm2 tpm2_present=true \
    secure_boot_profile=no-secure-boot-opt-in secure_boot_at_initrd=false \
    volume_root=luks2-tpm2 volume_arca-state=luks2-tpm2 volume_arca-engine=luks2-tpm2 >"$tmp/no-secure-boot.json"
jq -e '.secure_boot_profile == "no-secure-boot-opt-in" and (.secure_boot | not) and (.secure_boot_enforced | not) and (.uki_signed | not)
    and .encryption == "luks2-tpm2" and .warnings == ["Secure Boot is disabled by explicit no-secure-boot-opt-in"]' \
    "$tmp/no-secure-boot.json" >/dev/null
grep -q '^<4>Security warning: Secure Boot is disabled by explicit' "$tmp/profile-no-secure-boot/log"
USR_DEVICE=253:0 security_profile unverified-usr tpm2 tpm profile=tpm2 tpm2_present=true \
    volume_root=luks2-tpm2 volume_arca-state=luks2-tpm2 volume_arca-engine=luks2-tpm2 >"$tmp/unverified-usr.json"
jq -e '(.verity | not) and .warnings == ["/usr is not verified by dm-verity"]' "$tmp/unverified-usr.json" >/dev/null
SB_STATE=absent security_profile secure-boot-off tpm2 tpm profile=tpm2 tpm2_present=true secure_boot_at_initrd=true \
    volume_root=luks2-tpm2 volume_arca-state=luks2-tpm2 volume_arca-engine=luks2-tpm2 >"$tmp/secure-boot-off.json"
jq -e '.secure_boot_profile == "required"
    and .warnings == ["Secure Boot is disabled", "Secure Boot state changed since the initrd ran"]' \
    "$tmp/secure-boot-off.json" >/dev/null
SB_PROFILE=no-secure-boot-opt-in security_profile opt-in-enforcing tpm2 tpm profile=tpm2 tpm2_present=true \
    secure_boot_profile=no-secure-boot-opt-in secure_boot_at_initrd=true \
    volume_root=luks2-tpm2 volume_arca-state=luks2-tpm2 volume_arca-engine=luks2-tpm2 >"$tmp/opt-in-enforcing.json"
jq -e '.secure_boot and .uki_signed and .warnings == []' "$tmp/opt-in-enforcing.json" >/dev/null

# Publishing keeps each Secure Boot profile on its own update tree; trees from before the profile serve required.
publish=$tmp/publish
mkdir -p "$publish/ca/files" "$publish/build" "$publish/tree-required" "$publish/tree-legacy" "$publish/tree-opt-in"
openssl req -new -x509 -key "$tmp/signing.key" -subj /CN=Publish-fixture -out "$publish/ca/files/update-E1.crt"
publish_build() {
    {
        printf 'ca_mode=test\nprofile=bare-metal\nimage_version=202601010001\nencryption_profile=tpm2\n'
        printf 'secure_boot_profile=%s\n' "$1"
        printf 'update_ca_sha256=%s\n' "$(openssl x509 -in "$publish/ca/files/update-E1.crt" -outform DER | sha256sum | cut -d' ' -f1)"
        printf 'update_ed25519_sha256=%s\n' "$(openssl pkey -in "$tmp/signing.key" -pubout -outform DER | sha256sum | cut -d' ' -f1)"
    } >"$publish/build/ca.info"
    echo source >"$publish/build/ArcaOS_202601010001.crun-source.tar"
    (cd "$publish/build" && sha256sum ca.info ArcaOS_*.crun-source.tar >SHA256SUMS)
}
# What lifecycle-test.py writes after it has upgraded every image in use.
publish_proof() {
    printf 'sums=%s\n' "$(sha256sum <"$publish/build/SHA256SUMS" | cut -d' ' -f1)"
    sed -n 's/^\([0-9]*\) tpm2 required \(.*\)$/upgraded=\1 \2/p' "$installed"
}
# A copy with a list of its own: nobody installed a machine with the image for tpm2 without Secure Boot.
mkdir -p "$publish/repo/scripts" "$publish/repo/os2"
cp -a "$here" "$publish/repo/scripts/arca-os2"
installed=$publish/repo/os2/installed-images
list_images() { { cat "$repo/os2/installed-images"; echo 'none tpm2 no-secure-boot-opt-in'; } >"$installed"; }
list_images
publisher=$publish/repo/scripts/arca-os2/publish-build.sh
publish() { ARCA_TEST_CA_DIR=$publish/ca "$publisher" "$publish/build" "$publish/$1" testing "$tmp/signing.key"; }
printf 'required\n' >"$publish/tree-required/.secure-boot-profile"
printf '{}\n' >"$publish/tree-legacy/index.json"
printf 'no-secure-boot-opt-in\n' >"$publish/tree-opt-in/.secure-boot-profile"
publish_build required
expect_failure 'the build has no lifecycle.proof of its own' publish tree-opt-in
publish_proof >"$publish/build/lifecycle.proof"
grep -q '^upgraded=' "$publish/build/lifecycle.proof"
expect_failure 'this tree serves no-secure-boot-opt-in' publish tree-opt-in
sed -i '$d' "$publish/build/lifecycle.proof"
expect_failure 'nothing proves that a machine installed with' publish tree-opt-in
# A list that says nothing must not read as nothing to prove.
publish_proof >"$publish/build/lifecycle.proof"
rm "$installed"
expect_failure 'cannot read os2/installed-images' publish tree-opt-in
: >"$installed"
expect_failure 'names no image with the profiles tpm2 required' publish tree-opt-in
grep -v ' tpm2 required ' "$repo/os2/installed-images" >"$installed"
expect_failure 'names no image with the profiles tpm2 required' publish tree-opt-in
for line in '202612132210 tmp2 required @' '202612132210 tpm2 requird @' '202612132210 tpm2 required' '2026 tpm2 required @' 'none tpm2 maybe' \
    '202612132210 tpm2 required @ @' 'none tpm2 required @'; do
    { cat "$repo/os2/installed-images"; printf '%s\n' "${line//@/$(printf '%064d' 1)}"; } >"$installed"
    expect_failure 'os2/installed-images has a line that is not valid' publish tree-opt-in
done
printf '%s' "$(cat "$repo/os2/installed-images")" >"$installed"
sed -i '$d' "$publish/build/lifecycle.proof"
expect_failure 'nothing proves that a machine installed with' publish tree-opt-in
list_images
# Said on purpose, a profile without machines needs no proof.
publish_build no-secure-boot-opt-in
rm "$publish/build/lifecycle.proof"
expect_failure 'this tree serves required Secure Boot images; publish no-secure-boot-opt-in builds' publish tree-required
expect_failure 'this tree serves required Secure Boot images; publish no-secure-boot-opt-in builds' publish tree-legacy
[[ $(cat "$publish/tree-legacy/.secure-boot-profile") == required ]]
publish_build required
publish_proof >"$publish/build/lifecycle.proof"
expect_failure 'this tree serves no-secure-boot-opt-in Secure Boot images; publish required builds' publish tree-opt-in
# A version is published only with the source of its crun, listed in the build's checksums.
(cd "$publish/build" && sha256sum ca.info >SHA256SUMS)
expect_failure 'the build has no ArcaOS_202601010001.crun-source.tar' publish tree-required
publish_build required
mv "$publish/build/ArcaOS_202601010001.crun-source.tar" "$publish/elsewhere"
(cd "$publish/build" && sha256sum ca.info >SHA256SUMS)
expect_failure 'the build has no ArcaOS_202601010001.crun-source.tar' publish tree-required
grep -qxF 'install -m0644 "$build/$crun_source" "$tree/$version/$crun_source"' "$here/publish-build.sh"
# A machine that ran a version from the future would take no real release again.
sed -i 's/^image_version=.*/image_version=209901010000/' "$publish/build/ca.info"
expect_failure 'is later than now in UTC' publish tree-required
(
    # shellcheck source=scripts/arca-os2/common.sh
    source "$here/common.sh"
    publishable_version "$(date -u +%Y%m%d%H%M)" &&
        publishable_version "$(date -u -d '5 minutes' +%Y%m%d%H%M)" &&
        ! publishable_version "$(date -u -d '15 minutes' +%Y%m%d%H%M)"
) || { printf '%s\n' 'versions are compared with the wrong clock' >&2; exit 1; }

# An image trusts two keys, each good on its own, and a release can retire others.
keys=$tmp/keys
mkdir "$keys"
for name in release offline lost other; do
    openssl genpkey -algorithm ed25519 -out "$keys/$name.key"
    openssl pkey -in "$keys/$name.key" -pubout -out "$keys/$name.pem"
done
"$here/update-keys.sh" "$keys/image" "$keys/release.pem" "$keys/offline.pem" "$keys/lost.pem"
[[ $(cd "$keys/image" && find . -type f -size 32c | sort | tr '\n' ' ') == './offline.pub ./release.pub ./retired/1.pub ' ]]
cmp "$keys/image/retired/1.pub" <(openssl pkey -in "$keys/lost.key" -pubout -outform DER | tail -c 32)
expect_failure 'is given twice' "$here/update-keys.sh" "$keys/same" "$keys/release.pem" "$keys/release.pem"
expect_failure 'is given twice' "$here/update-keys.sh" "$keys/same" "$keys/release.pem" "$keys/offline.pem" "$keys/offline.pem"
openssl genpkey -algorithm x25519 | openssl pkey -pubout -out "$keys/x25519.pem"
expect_failure 'is not an Ed25519 public key' "$here/update-keys.sh" "$keys/same" "$keys/x25519.pem" "$keys/offline.pem"
pin() { openssl pkey -in "$keys/$1.key" -pubout -outform DER | sha256sum | cut -d' ' -f1; }
publish_build required
sed -i '/ed25519/d' "$publish/build/ca.info"
printf 'update_ed25519_sha256=%s\nupdate_offline_ed25519_sha256=%s\n' "$(pin release)" "$(pin offline)" >>"$publish/build/ca.info"
(cd "$publish/build" && sha256sum ca.info ArcaOS_*.crun-source.tar >SHA256SUMS)
publish_proof >"$publish/build/lifecycle.proof"
publish_as() { ARCA_TEST_CA_DIR=$publish/ca "$publisher" "$publish/build" "$publish/tree-opt-in" testing "$keys/$1.key"; }
expect_failure 'Ed25519 signer does not match the image update trust' publish_as other
for name in release offline; do expect_failure 'publish required builds to a separate tree' publish_as "$name"; done
security_profile mixed no-tpm2-opt-in tpm profile=no-tpm2-opt-in tpm2_present=true \
    volume_root=none-opt-in volume_arca-state=luks2-tpm2 >"$tmp/mixed.json"
jq -e '.encryption == "mixed" and (.warnings | length) == 1' "$tmp/mixed.json" >/dev/null
security_profile hooked tpm2 tpm profile=tpm2 tpm2_present=true \
    volume_root=luks2-hook:50-witness volume_arca-state=luks2-tpm2 volume_arca-engine=luks2-tpm2 >"$tmp/hooked.json"
jq -e '.encryption == "luks2" and .warnings == [] and .unlock_hooks == ["50-witness"]
    and .volumes == {"root": "luks2-hook:50-witness", "arca-state": "luks2-tpm2", "arca-engine": "luks2-tpm2"}' \
    "$tmp/hooked.json" >/dev/null

# Early microcode: both vendors as uncompressed cpio members, in .ucode or at the start of .initrd.
python3 - "$tmp" <<'PY'
import gzip
from pathlib import Path
import struct
import sys

out = Path(sys.argv[1])
def newc(files, extra=()):
    data = b""
    regular = [(name, body, 0o100644) for name, body in files.items()]
    for name, body, mode in [*regular, *extra, ("TRAILER!!!", b"", 0)]:
        raw = name.encode() + b"\0"
        head = b"070701" + b"".join(b"%08X" % v for v in (0, mode, 0, 0, 1, 0, len(body), 0, 0, 0, 0, len(raw), 0))
        data += head + raw + b"\0" * (-(110 + len(raw)) % 4) + body + b"\0" * (-len(body) % 4)
    return data
def intel(fix=True):
    body = struct.pack("<9I", 1, 0x100, 0x20250101, 0x50657, 0, 1, 0xBF, 16, 64) + bytes(12) + bytes(range(16))
    total = sum(struct.unpack("<16I", body[:64])) & 0xFFFFFFFF
    return body[:16] + struct.pack("<I", (-total & 0xFFFFFFFF) if fix else 1) + body[20:]
def amd_container(equiv=16, size=64, processor_rev=0x6012):
    patch = bytearray(size)
    struct.pack_into("<H", patch, 24, processor_rev)
    return struct.pack("<III", 0x00414D44, 0, equiv) + bytes(equiv) + struct.pack("<II", 1, size) + patch

intel_path = "kernel/x86/microcode/GenuineIntel.bin"
amd_path = "kernel/x86/microcode/AuthenticAMD.bin"
amd = amd_container()
good = {intel_path: intel(), amd_path: amd}
(out / "ucode-good").write_bytes(newc(good) + b"\x28\xb5\x2f\xfd")
(out / "ucode-no-amd").write_bytes(newc({intel_path: intel()}))
(out / "ucode-no-intel").write_bytes(newc({amd_path: amd}))
(out / "ucode-checksum").write_bytes(newc({**good, intel_path: intel(False)}))
(out / "ucode-amd").write_bytes(newc({**good, amd_path: b"\0" * 32}))
(out / "ucode-amd-short").write_bytes(newc({**good, amd_path: amd_container(size=32)}))
(out / "ucode-amd-equiv").write_bytes(newc({**good, amd_path: amd_container(equiv=17)}))
(out / "ucode-amd-pre-zen").write_bytes(newc({**good, amd_path: amd_container(equiv=0)}))
(out / "ucode-amd-zen").write_bytes(newc({**good, amd_path: amd_container(equiv=0, processor_rev=0x8001)}))
(out / "ucode-dot").write_bytes(newc({intel_path: intel(), "./" + amd_path: amd}))
(out / "ucode-symlink").write_bytes(newc({intel_path: intel()}, [(amd_path, amd, 0o120777)]))
(out / "ucode-duplicate").write_bytes(newc({**good, amd_path: bytes(32)}, [(amd_path, amd, 0o100644)]))
(out / "ucode-shadow").write_bytes(newc({amd_path + ".old": bytes(32), **good}))
(out / "ucode-compressed").write_bytes(gzip.compress(newc(good)))
(out / "ucode-amd-truncated").write_bytes(newc({**good, amd_path: amd + struct.pack("<III", 0x00414D44, 0, 4096)}))
short = bytearray(intel())
struct.pack_into("<I", short, 32, 80)
struct.pack_into("<I", short, 16, 0)
struct.pack_into("<I", short, 16, -sum(struct.unpack_from("<16I", short)) & 0xFFFFFFFF)
(out / "ucode-intel-extended").write_bytes(newc({**good, intel_path: bytes(short) + bytes(16)}))
def pe(sections):
    table, blobs, offset = b"", b"", 0x200
    for name, blob in sections.items():
        table += name.ljust(8, b"\0") + struct.pack("<IIII", len(blob), 0x1000, len(blob), offset + len(blobs)) + bytes(16)
        blobs += blob
    head = b"MZ" + bytes(0x3A) + struct.pack("<I", 0x40) + b"PE\0\0" + struct.pack("<HH", 0x8664, len(sections))
    head += bytes(12) + struct.pack("<HH", 0, 0x22) + table
    return head.ljust(offset, b"\0") + blobs
(out / "uki-good.efi").write_bytes(pe({b".linux": b"\0" * 8, b".ucode": newc(good), b".initrd": b"\x28\xb5\x2f\xfd"}))
(out / "uki-none.efi").write_bytes(pe({b".linux": b"\0" * 8, b".initrd": b"\x28\xb5\x2f\xfd"}))
PY
python3 "$here/microcode.py" "$tmp/ucode-good" | grep -Fxq 'initrd: 1 Intel updates, 1 AMD patches'
python3 "$here/microcode.py" "$tmp/ucode-amd-zen" | grep -Fxq 'initrd: 1 Intel updates, 1 AMD patches'
python3 "$here/microcode.py" "$tmp/uki-good.efi" | grep -Fxq '.ucode: 1 Intel updates, 1 AMD patches'
expect_failure 'lacks an uncompressed early kernel/x86/microcode/AuthenticAMD.bin' python3 "$here/microcode.py" "$tmp/ucode-no-amd"
expect_failure 'lacks an uncompressed early kernel/x86/microcode/GenuineIntel.bin' python3 "$here/microcode.py" "$tmp/ucode-no-intel"
expect_failure 'Intel microcode checksum mismatch' python3 "$here/microcode.py" "$tmp/ucode-checksum"
expect_failure 'invalid AMD microcode container' python3 "$here/microcode.py" "$tmp/ucode-amd"
expect_failure 'invalid AMD microcode patch' python3 "$here/microcode.py" "$tmp/ucode-amd-short"
expect_failure 'invalid AMD microcode container' python3 "$here/microcode.py" "$tmp/ucode-amd-equiv"
expect_failure 'missing AMD equivalence table for pre-Zen patch' python3 "$here/microcode.py" "$tmp/ucode-amd-pre-zen"
expect_failure 'lacks an uncompressed early kernel/x86/microcode/AuthenticAMD.bin' python3 "$here/microcode.py" "$tmp/ucode-dot"
expect_failure 'non-regular early cpio member' python3 "$here/microcode.py" "$tmp/ucode-symlink"
expect_failure 'duplicate early cpio member' python3 "$here/microcode.py" "$tmp/ucode-duplicate"
expect_failure 'ambiguous early cpio member' python3 "$here/microcode.py" "$tmp/ucode-shadow"
expect_failure 'initrd lacks an uncompressed early' python3 "$here/microcode.py" "$tmp/ucode-compressed"
expect_failure 'invalid AMD microcode container' python3 "$here/microcode.py" "$tmp/ucode-amd-truncated"
expect_failure 'truncated Intel extended signature table' python3 "$here/microcode.py" "$tmp/ucode-intel-extended"
expect_failure '.initrd lacks an uncompressed early' python3 "$here/microcode.py" "$tmp/uki-none.efi"

# Exercise release pins offline in a disposable checkout before the other artifact checks.
stage=$tmp/stage
mkdir -p "$stage/scripts/"{arca,arca-os2} "$stage/bundle"
cp "$here/"{stage-arca.sh,common.sh} "$stage/scripts/arca-os2/"
cp "$repo/scripts/arca/"{arca.commit,arca.version} "$stage/scripts/arca/"
release=$(cat "$stage/scripts/arca/arca.version")
cp /bin/true "$stage/bundle/arca"
sha256sum "$stage/bundle/arca" | awk -v name="arca-${release#v}-linux-x86_64" '{print $1 "  " name}' \
    >"$stage/scripts/arca/arca.SHA256SUMS"
for input in arca-fc-helper arca-fc-agent vmlinux workload.ext4 empty.ext4; do
    printf '%s\n' "$input" >"$stage/bundle/$input"
done
cp "$stage/scripts/arca/arca.commit" "$stage/bundle/ARCA_COMMIT"
stage_sums() {
    (cd "$stage/bundle" && sha256sum arca arca-fc-helper arca-fc-agent vmlinux workload.ext4 empty.ext4 ARCA_COMMIT) \
        >"$stage/bundle/SHA256SUMS"
}
stage_arca() {
    "$stage/scripts/arca-os2/stage-arca.sh" "$stage/bundle" "$stage/tree" "$stage"
}
stage_sums
expect_failure 'arca-fc-helper is not an x86-64 ELF' stage_arca
printf '%040d\n' 1 >"$stage/bundle/ARCA_COMMIT"
stage_sums
expect_failure 'ARCA_COMMIT differs from the pinned Arca revision' stage_arca
cp "$stage/scripts/arca/arca.commit" "$stage/bundle/ARCA_COMMIT"
printf 'changed\n' >>"$stage/bundle/arca"
stage_sums
expect_failure 'arca SHA-256 differs from the pinned x86-64 release' stage_arca
[[ ! -e $stage/tree ]]

# A guest that cannot run apps is refused: each part it lacks, in the order of the checks, and then none.
cp /bin/true "$stage/bundle/arca"
for input in arca-fc-helper arca-fc-agent vmlinux; do cp /bin/true "$stage/bundle/$input"; done
mke2fs -qF -t ext4 "$stage/bundle/empty.ext4" 1M 2>/dev/null
guest=$stage/guest
install -D /bin/true "$guest/usr/local/sbin/arca-fc-agent"
stage_guest() {
    rm -f "$stage/bundle/workload.ext4"
    mke2fs -qF -t ext4 -d "$guest" "$stage/bundle/workload.ext4" 4M 2>/dev/null
    stage_sums
    stage_arca
}
expect_failure 'vmlinux has no EROFS' stage_guest
printf 'cannot find valid erofs superblock' >>"$stage/bundle/vmlinux"
for file in usr/bin/ip usr/bin/dbus-daemon usr/lib/x86_64-linux-gnu/libnss_systemd.so.2; do
    expect_failure "workload.ext4 has no /$file" stage_guest
    install -D /bin/true "$guest/$file"
done
mkdir -p "$guest/etc/sysctl.d"
printf 'passwd: files\ngroup: files systemd\n' >"$guest/etc/nsswitch.conf"
expect_failure 'does not look up passwd in systemd' stage_guest
printf 'passwd: files systemd\ngroup: files\n' >"$guest/etc/nsswitch.conf"
expect_failure 'does not look up group in systemd' stage_guest
printf 'passwd: files systemd\ngroup: files systemd\n' >"$guest/etc/nsswitch.conf"
expect_failure 'port below 1024' stage_guest
printf 'net.ipv4.ip_unprivileged_port_start = 0\n' >"$guest/etc/sysctl.d/60-arca-workload.conf"
# The first step after the checks fails here: this checkout has no arca-witness.
expect_failure 'arca-witness' stage_guest

# crun is built from a pinned, signed upstream source. A throwaway key, source and curl stand in for upstream.
grep -qxF '"$here/stage-crun.sh" "$media/mkosi.extra" "$work" "$work/crun-source.tar"' "$here/build.sh"
grep -qxF 'install -m0644 "$work/crun-source.tar" "$work/stage/ArcaOS_$version.crun-source.tar"' "$here/build.sh"
crun=$tmp/crun
mkdir -p "$crun/"{scripts,bin,release/crun-1.32/{src,libocispec/{src,runtime-spec}}}
install -d -m0700 "$crun/key"
cp "$here/"{stage-crun.sh,common.sh} "$crun/scripts/"
gpg --homedir "$crun/key" --batch --quiet --passphrase '' --quick-gen-key 'crun test' ed25519 sign never 2>/dev/null
gpg --homedir "$crun/key" --batch --armor --export >"$crun/scripts/crun.keyring"
upstream=$crun/release/crun-1.32
for file in COPYING COPYING.libcrun libocispec/COPYING libocispec/runtime-spec/LICENSE; do echo "text of $file" >"$upstream/$file"; done
echo '/* Copyright (C) 2017 A. Author */' >"$upstream/src/crun.c"
cat >"$upstream/configure" <<'EOF'
#!/bin/sh
echo "$* $CPPFLAGS $CFLAGS $LDFLAGS" >options
printf 'crun:\n\tcp /bin/true crun\n' >Makefile
EOF
chmod +x "$upstream/configure"
crun_release() {
    tar -czf "$crun/release/crun-1.32.tar.gz" -C "$crun/release" crun-1.32
    sed -i "s/^source_sha=.*/source_sha=$(sha256sum <"$crun/release/crun-1.32.tar.gz" | cut -d' ' -f1)/" "$crun/scripts/stage-crun.sh"
}
cat >"$crun/bin/curl" <<EOF
#!/bin/sh
while [ "\$1" != -o ]; do shift; done
cp "$crun/release/\${3##*/}" "\$2"
EOF
chmod +x "$crun/bin/curl"
stage_crun() {
    out=$(mktemp -d "$crun/out.XXXXXX")
    mkdir "$out/tree" "$out/work"
    (umask 077 && PATH="$crun/bin:$PATH" "$crun/scripts/stage-crun.sh" "$out/tree" "$out/work" "$out/source.tar")
}
crun_release
gpg --homedir "$crun/key" --batch --quiet --armor --detach-sign "$crun/release/crun-1.32.tar.gz"
gpgconf --homedir "$crun/key" --kill all
stage_crun >"$tmp/stage-crun" 2>&1 || { cat "$tmp/stage-crun" >&2; exit 1; }
[[ $(cat "$out/work/crun/crun-1.32/options") == *'--disable-criu'*'-D_FORTIFY_SOURCE='*'-z,now'* ]]
[[ -z $(find "$out/tree/usr" \( -type d ! -perm 0755 \) -o \( -type f -path '*/licenses/*' ! -perm 0644 \) -o \( -name crun -type f ! -perm 0755 \)) ]]
licences=$out/tree/usr/share/licenses/crun
[[ $(ls "$licences" | tr '\n' ' ') == 'Apache-2.0 COPYING COPYING.libcrun COPYING.libocispec NOTICE ' ]]
grep -qF 'Copyright (C) 2017 A. Author' "$licences/NOTICE"
[[ $(tar -tf "$out/source.tar" | tr '\n' ' ') == \
   'crun-source/ crun-source/common.sh crun-source/crun-1.32.tar.gz crun-source/crun-1.32.tar.gz.asc crun-source/crun.keyring crun-source/stage-crun.sh ' ]]
good=$out
printf '%s\n' '#!/bin/sh' 'echo "export LDFLAGS="' >"$crun/bin/dpkg-buildflags"
chmod +x "$crun/bin/dpkg-buildflags"
expect_failure 'dpkg-buildflags gave no hardening flags' stage_crun
mv "$crun/bin/dpkg-buildflags" "$crun/elsewhere"
printf changed >"$upstream/src/changed"
tar -czf "$crun/release/crun-1.32.tar.gz" -C "$crun/release" crun-1.32
expect_failure 'crun-1.32.tar.gz: FAILED' stage_crun
[[ ! -e $out/tree/usr && ! -e $out/source.tar ]]
crun_release
expect_failure 'bad signature on crun-1.32.tar.gz' stage_crun
[[ ! -e $out/tree/usr && ! -e $out/source.tar ]]

# The build audit must notice a crun that is missing, replaced, old or unable to run, and a missing source or notice.
sed -n '/^crun_minimum=/,/build script of crun/p' "$here/audit-build.sh" >"$crun/audit"
[[ $(tail -n 1 "$crun/audit") == *'missing the build script of crun'* ]]
cp "$good/work/crun/crun-source/stage-crun.sh" "$crun/stage-crun.sh"
cat >"$crun/bin/dump.erofs" <<'EOF'
#!/bin/sh
# Prints nothing and succeeds for a missing path, as the real one does.
[ "$1" != --cat ] || { shift; cat "$EROFS${1#--path=}" 2>/dev/null; exit 0; }
[ ! -e "$EROFS${1#--path=}" ] || echo 'regular file'
EOF
cat >"$crun/bin/readelf" <<'EOF'
#!/bin/sh
case "$2" in */crun) echo ' 0x01 (NEEDED)  Shared library: [libone.so.1]' ;; */libone.so.1) echo ' 0x01 (NEEDED)  Shared library: [libtwo.so.2]' ;; esac
EOF
chmod +x "$crun/bin/"{dump.erofs,readelf}
# crun_image VERSION prepares a build, crun_audit audits it.
crun_image() {
    image=$(mktemp -d "$crun/image.XXXXXX")
    mkdir -p "$image/"{usr/{bin,share/licenses,lib/x86_64-linux-gnu},build,tmp,media/mkosi.extra}
    printf '#!/bin/sh\necho "crun version %s"\necho "spec: 1.0.0"\n' "$1" >"$image/usr/bin/crun"
    cp -a "$licences" "$image/usr/share/licenses/"
    cp -a "$image/usr" "$image/media/mkosi.extra/"
    printf '#!/bin/sh\nshift 2\nexec "$@"\n' >"$image/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2"
    echo library | tee "$image/usr/lib/x86_64-linux-gnu/libone.so.1" >"$image/usr/lib/x86_64-linux-gnu/libtwo.so.2"
    cp "$good/source.tar" "$image/build/ArcaOS_1.crun-source.tar"
}
crun_audit() {
    # shellcheck disable=SC2016
    PATH="$crun/bin:$PATH" EROFS=$image/usr media=$image/media audit_tmp=$image/tmp usr=usr.raw build=$image/build prefix=ArcaOS_1 \
        here=$crun LC_ALL=C bash -euo pipefail -c 'die() { echo "$*" >&2; exit 1; }; . "$1"' _ "$crun/audit"
}
crun_image 1.32
crun_audit
for version in 1.21 1.31 1.31.9 1.9 0.33; do
    crun_image "$version"
    expect_failure "crun $version is older than 1.32" crun_audit
done
crun_image UNKNOWN
expect_failure 'cannot read the crun version' crun_audit
crun_image 1.33
expect_failure 'missing the source of crun 1.33' crun_audit
crun_image 1.32
mv "$image/usr/bin/crun" "$image/elsewhere"
expect_failure 'missing /usr/bin/crun' crun_audit
crun_image 1.32
echo '# other' >>"$image/usr/bin/crun"
expect_failure '/usr/bin/crun is not the one this build made' crun_audit
for library in ld-linux-x86-64.so.2 libone.so.1 libtwo.so.2; do
    crun_image 1.32
    mv "$image/usr/lib/x86_64-linux-gnu/$library" "$image/elsewhere"
    expect_failure "the image lacks $library, which crun needs" crun_audit
done
for name in COPYING COPYING.libcrun COPYING.libocispec Apache-2.0 NOTICE; do
    crun_image 1.32
    mv "$image/usr/share/licenses/crun/$name" "$image/elsewhere"
    expect_failure "the image lacks the crun notice $name" crun_audit
done
crun_image 1.32
mv "$image/build/ArcaOS_1.crun-source.tar" "$image/elsewhere"
expect_failure 'missing the source of crun 1.32' crun_audit
crun_image 1.32
tar -cf "$image/build/ArcaOS_1.crun-source.tar" -C "$good/work/crun" crun-source/crun-1.32.tar.gz
expect_failure 'missing the build script of crun' crun_audit

# The build audit reads loader.conf from the emitted ESP: a GPT disk holding a FAT32 ESP with a long file name.
if command -v mkfs.fat >/dev/null && command -v fsck.fat >/dev/null; then
    truncate -s 64M "$tmp/esp.fat"
    mkfs.fat -F 32 -s 1 "$tmp/esp.fat" >/dev/null
    python3 - "$tmp/esp.fat" "$tmp/disk.raw" "$tmp/esp-bad-lfn.fat" "$tmp/disk-bad-lfn.raw" \
        "$tmp/disk-reserved-lfn.raw" <<'PY'
import struct, sys
fat = bytearray(open(sys.argv[1], "rb").read())
reserved, fats = struct.unpack_from("<H", fat, 14)[0], fat[16]
fat_size, root = struct.unpack_from("<II", fat, 36)[0], struct.unpack_from("<I", fat, 44)[0]
data = (reserved + fats * fat_size) * 512
def end(cluster):
    for copy in range(fats):
        struct.pack_into("<I", fat, (reserved + copy * fat_size) * 512 + 4 * cluster, 0x0FFFFFFF)
def put(cluster, entries):
    at = data + (cluster - 2) * 512
    while fat[at]:
        at += 32
    fat[at:at + len(entries)] = entries
    end(cluster)
    return at
def short(name, attributes, cluster, size):
    return name.encode() + bytes([attributes]) + bytes(8) + struct.pack("<H", cluster >> 16) + bytes(4) + struct.pack("<HI", cluster & 0xFFFF, size)
def checksum(name):
    total = 0
    for byte in name.encode():
        total = (((total & 1) << 7) + (total >> 1) + byte) & 0xFF
    return total
text = b"default ArcaOS_*\ntimeout 3\neditor no\n\nsecure-boot-enroll manual\n"
chars = "loader.conf".encode("utf-16-le") + b"\0\0" + b"\xff" * 4
lfn = bytes([0x41]) + chars[:10] + bytes([0x0F, 0, checksum("LOADER~1CON")]) + chars[10:22] + bytes(2) + chars[22:26]
put(root, short("LOADER     ", 0x10, 3, 0))
put(3, short(".          ", 0x10, 3, 0) + short("..         ", 0x10, 0, 0))
lfn_at = put(3, lfn + short("LOADER~1CON", 0x20, 4, len(text)))
fat[data + 2 * 512:data + 2 * 512 + len(text)] = text
end(4)
struct.pack_into("<II", fat, 512 + 488, 0xFFFFFFFF, 0xFFFFFFFF)
open(sys.argv[1], "wb").write(fat)
def gpt(image):
    disk = bytearray(2048 * 512) + image + bytearray(34 * 512)
    struct.pack_into("<8s", disk, 512, b"EFI PART")
    struct.pack_into("<QII", disk, 512 + 72, 2, 128, 128)
    disk[1024:1040] = bytes.fromhex("28732ac11ff8d211ba4b00a0c93ec93b")
    struct.pack_into("<QQ", disk, 1024 + 32, 2048, 2048 + len(image) // 512 - 1)
    return disk
open(sys.argv[2], "wb").write(gpt(fat))
fat[lfn_at + 13] ^= 0xFF
open(sys.argv[3], "wb").write(fat)
open(sys.argv[4], "wb").write(gpt(fat))
fat[lfn_at + 13] ^= 0xFF
fat[lfn_at] |= 0x80
open(sys.argv[5], "wb").write(gpt(fat))
PY
    # dosfstools accepts the positive fixture and reports the long-name checksum fault of the negative one.
    fsck.fat -n "$tmp/esp.fat" >"$tmp/fsck" 2>&1
    if grep -Fiq 'long file name' "$tmp/fsck"; then
        cat "$tmp/fsck" >&2
        exit 1
    fi
    fsck.fat -n "$tmp/esp-bad-lfn.fat" >"$tmp/fsck" 2>&1
    grep -Fq 'Wrong checksum for long file name' "$tmp/fsck"
    [[ $(python3 "$here/esp.py" "$tmp/disk.raw" /loader/loader.conf | tail -n 1) == 'secure-boot-enroll manual' ]]
    expect_failure 'loader/missing.conf is not a single file on the ESP' python3 "$here/esp.py" "$tmp/disk.raw" loader/missing.conf
    expect_failure 'no GPT header' python3 "$here/esp.py" "$tmp/esp.fat" loader/loader.conf
    # Like firmware, the reader then ignores the long name and finds the file only by its short name.
    expect_failure '/loader/loader.conf is not a single file on the ESP' python3 "$here/esp.py" "$tmp/disk-bad-lfn.raw" /loader/loader.conf
    [[ $(python3 "$here/esp.py" "$tmp/disk-bad-lfn.raw" /loader/LOADER~1.CON | tail -n 1) == 'secure-boot-enroll manual' ]]
    # Firmware also drops a long name whose ordinal sets the reserved bit 0x80.
    expect_failure '/loader/loader.conf is not a single file on the ESP' python3 "$here/esp.py" "$tmp/disk-reserved-lfn.raw" /loader/loader.conf
    [[ $(python3 "$here/esp.py" "$tmp/disk-reserved-lfn.raw" /loader/LOADER~1.CON | tail -n 1) == 'secure-boot-enroll manual' ]]
    # The audit accepts the emitted loader.conf only when it equals the generated file and sets each policy once.
    python3 "$here/esp.py" "$tmp/disk.raw" /loader/loader.conf >"$tmp/loader.conf"
    printf 'default ArcaOS_*\ntimeout 3\neditor no\n\nsecure-boot-enroll manual\n' >"$tmp/loader.generated"
    "$here/loader-policy.sh" "$tmp/loader.conf" "$tmp/loader.generated" manual
    expect_failure 'does not set secure-boot-enroll force exactly once' \
        "$here/loader-policy.sh" "$tmp/loader.conf" "$tmp/loader.generated" force
    printf 'editor yes\n' >>"$tmp/loader.conf"
    expect_failure 'the emitted loader.conf differs from the generated one' \
        "$here/loader-policy.sh" "$tmp/loader.conf" "$tmp/loader.generated" manual
    cp "$tmp/loader.conf" "$tmp/loader.generated"
    expect_failure 'does not set editor no exactly once' \
        "$here/loader-policy.sh" "$tmp/loader.conf" "$tmp/loader.generated" manual
    printf 'default ArcaOS_*\neditor no\nsecure-boot-enroll manual\n  secure-boot-enroll=off\n' >"$tmp/loader.conf"
    cp "$tmp/loader.conf" "$tmp/loader.generated"
    expect_failure 'does not set secure-boot-enroll manual exactly once' \
        "$here/loader-policy.sh" "$tmp/loader.conf" "$tmp/loader.generated" manual
else
    printf '%s\n' 'ESP reader test needs mkfs.fat and fsck.fat; run this suite again with dosfstools'
fi

# Perimeter loader: the closed base loads first and only declared set elements are accepted.
lib=$repo/os2/mkosi.extra/usr/lib/arca-os2
printf '%s\n' '#!/bin/sh' 'printf "nft %s\n" "$*" >>"$NFT_CALLS"' 'case "$*" in *" -") cat >>"$NFT_CALLS" ;; esac' \
    'exit "${NFT_EXIT:-0}"' >"$tmp/stub/nft"
mkdir "$tmp/grep-error"
printf '%s\n' '#!/bin/sh' 'exit 2' >"$tmp/grep-error/grep"
chmod +x "$tmp/stub/nft" "$tmp/grep-error/grep"
sed -e "s|/etc/arca-os/ingress-ports.nft|$tmp/ingress-ports.nft|" "$lib/perimeter" >"$tmp/perimeter"
perimeter() { PATH="$tmp/stub:$PATH" NFT_CALLS=$tmp/nft-calls sh "$tmp/perimeter" "$@"; }
perimeter start | grep -Fq 'perimeter is closed'
[[ $(head -n 1 "$tmp/nft-calls") == "nft -f /usr/lib/arca-os2/nftables/perimeter.nft" ]]
grep -Fxq 'flush set inet arca_perimeter ingress_tcp' "$tmp/nft-calls"
cp "$lib/nftables/ingress-ports.nft.example" "$tmp/ingress-ports.nft"
: >"$tmp/nft-calls"
perimeter reload >/dev/null
grep -Fxq 'flush set inet arca_perimeter ingress_tcp' "$tmp/nft-calls"
grep -Fxq 'add element inet arca_perimeter ingress_tcp { 443 }' "$tmp/nft-calls"
for bad in 'flush ruleset' 'add rule inet arca_perimeter input accept' \
    'add element inet arca_perimeter admin_tcp { 2222 }' 'add element inet arca_perimeter ingress_tcp { 443; flush ruleset }' \
    'add element inet arca_perimeter ingress_tcp {' 'add element inet arca_perimeter ingress_tcp { 443,,80 }' \
    'add element inet arca_perimeter ingress_tcp { 443 80 }' 'add element inet arca_perimeter ingress_udp { 65536 }' \
    'add element inet arca_perimeter fabric_ifaces { wg0 }' 'add element inet arca_perimeter fabric_tcp { "wg0" }'; do
    printf '%s\n' "$bad" >"$tmp/ingress-ports.nft"
    : >"$tmp/nft-calls"
    expect_failure 'Rejected' perimeter reload
    perimeter start | grep -Fq 'Rejected'
    [[ $(cat "$tmp/nft-calls") == "nft -f /usr/lib/arca-os2/nftables/perimeter.nft" ]]
done
mkdir "$tmp/directory-declaration"
sed -e "s|/etc/arca-os/ingress-ports.nft|$tmp/directory-declaration|" "$lib/perimeter" >"$tmp/perimeter-dir"
: >"$tmp/nft-calls"
expect_failure 'not a regular file' env PATH="$tmp/stub:$PATH" NFT_CALLS="$tmp/nft-calls" sh "$tmp/perimeter-dir" reload
[[ ! -s $tmp/nft-calls ]]
# A failing grammar checker never lets a declaration reach nft.
cp "$lib/nftables/ingress-ports.nft.example" "$tmp/ingress-ports.nft"
: >"$tmp/nft-calls"
expect_failure 'the grammar check failed' env PATH="$tmp/grep-error:$tmp/stub:$PATH" NFT_CALLS="$tmp/nft-calls" \
    sh "$tmp/perimeter" reload
[[ ! -s $tmp/nft-calls ]]
env PATH="$tmp/grep-error:$tmp/stub:$PATH" NFT_CALLS="$tmp/nft-calls" sh "$tmp/perimeter" start | grep -Fq 'grammar check failed'
[[ $(cat "$tmp/nft-calls") == "nft -f /usr/lib/arca-os2/nftables/perimeter.nft" ]]
: >"$tmp/nft-calls"
expect_failure 'the grammar check failed' env PATH="$tmp/grep-error:$tmp/stub:$PATH" NFT_CALLS="$tmp/nft-calls" \
    sh "$lib/perimeter" validate "$tmp/ingress-ports.nft"
[[ ! -s $tmp/nft-calls ]]
rm "$tmp/ingress-ports.nft"
perimeter reload | grep -Fq 'perimeter is closed'
grep -Fxq 'flush set inet arca_perimeter fabric_udp' "$tmp/nft-calls"
sed "s|/usr/lib/arca-os2/nftables/|$lib/nftables/|" "$lib/perimeter" >"$tmp/perimeter-validate"
# Simulate an upgrade that preserves the old root-only jails directory.
if [[ $(id -u) == 0 ]]; then
    tf=$tmp/tmpfiles-root
    jails=$tf/var/lib/arca-engine/jails
    install -d -m 0755 "$tf/etc" "$tf/root"
    install -d -m 0700 -o 0 -g 0 "$jails"
    printf '%s\n' 'root:x:0:0::/root:/bin/sh' 'arca:x:900:874::/var/lib/arca:/usr/sbin/nologin' >"$tf/etc/passwd"
    printf '%s\n' 'root:x:0:' 'arca:x:874:' >"$tf/etc/group"
    systemd-tmpfiles --root="$tf" --create "$repo/os2/mkosi.extra/usr/lib/tmpfiles.d/arca.conf"
    [[ $(stat -c '%a %u:%g' "$jails") == '750 0:874' ]]
    [[ $(stat -c '%a %u:%g' "$tf/root") == '700 0:0' && $(stat -c '%a %u:%g' "$tf/etc") == '755 0:0' ]]
fi

if [[ $(id -u) == 0 ]] && command -v nft >/dev/null; then
    # The image ships no /etc/protocols, so check the rules without it too.
    unshare -m sh -c 'mount --bind /dev/null /etc/protocols && nft -c -f "$1"' sh "$lib/nftables/perimeter.nft"
    cat "$lib/nftables/perimeter.nft" "$lib/nftables/ingress-ports.nft.example" | nft -c -f -
    sh "$tmp/perimeter-validate" validate "$lib/nftables/ingress-ports.nft.example"
    "$here/test/perimeter-netns.sh"
else
    printf '%s\n' 'Perimeter nft -c and namespace tests need root; run this suite again as root'
fi
# Validation checks the declaration against the base table with nft -c and never loads it.
validate() { PATH="$tmp/stub:$PATH" NFT_CALLS=$tmp/nft-calls sh "$tmp/perimeter-validate" validate "$@"; }
: >"$tmp/nft-calls"
validate "$lib/nftables/ingress-ports.nft.example"
[[ $(grep '^nft ' "$tmp/nft-calls") == 'nft -c -f -' ]]
grep -Fxq 'table inet arca_perimeter {' "$tmp/nft-calls"
grep -Fxq 'add element inet arca_perimeter fabric_tcp { 7000-7999 }' "$tmp/nft-calls"
expect_failure 'nft refused the declaration' env NFT_EXIT=1 PATH="$tmp/stub:$PATH" NFT_CALLS="$tmp/nft-calls" \
    sh "$tmp/perimeter-validate" validate "$lib/nftables/ingress-ports.nft.example"
printf 'flush ruleset\n' >"$tmp/bad-declaration"
: >"$tmp/nft-calls"
expect_failure 'Rejected' validate "$tmp/bad-declaration"
[[ ! -s $tmp/nft-calls ]]
expect_failure 'usage' "$lib/perimeter" validate
"$here/test/apply-seed.sh"
"$here/test/cloud-seed.sh"
"$here/test/export-cloud.sh"
"$here/test/enrollment-console.sh"
"$here/test/provision.sh"
"$here/test/fc-images.sh"
"$here/test/installer.sh"
"$here/test/storage-pools.sh"
"$here/test/upgrade-media.sh"

# nvidia-init does nothing without an NVIDIA display controller and stops at the first failing step.
nv=$tmp/nvidia-init
mkdir -p "$nv/bin"
pci_device() {
    mkdir -p "$nv/pci/$1"
    printf '%s\n' "$2" >"$nv/pci/$1/vendor"
    printf '%s\n' "$3" >"$nv/pci/$1/class"
}
for tool in modprobe nvidia-modprobe nvidia-ctk; do
    cat >"$nv/bin/$tool" <<EOF
#!/bin/sh
echo "$tool \$*" >>"$nv/calls"
[ "\${NV_FAIL:-}" != "$tool" ] || exit 1
spec='cdiVersion: 0.6.0'
for arg in "\$@"; do case "\$arg" in --format=json) spec='{"cdiVersion": "0.6.0"}' ;; --output=*) echo "\$spec" >"\${arg#--output=}" ;; esac; done
EOF
    chmod +x "$nv/bin/$tool"
done
nvidia_init() {
    PATH="$nv/bin:$PATH" ARCA_NVIDIA_PCI_DIR="$nv/pci" ARCA_NVIDIA_CDI_OUT="$nv/cdi/nvidia.json" \
        sh "$repo/os2/mkosi.extra/usr/lib/arca-os2/nvidia-init"
}
pci_device 0000:00:02.0 0x8086 0x030000
pci_device 0000:2b:00.1 0x10de 0x040300
nvidia_init
[[ ! -e $nv/calls && ! -e $nv/cdi ]]
pci_device 0000:2b:00.0 0x10de 0x030000
pci_device 0000:41:00.0 0x10de 0x030200
for tool in modprobe nvidia-modprobe nvidia-ctk; do
    if NV_FAIL=$tool nvidia_init; then
        printf 'nvidia-init ignored a failing %s\n' "$tool" >&2
        exit 1
    fi
    [[ ! -e $nv/cdi/nvidia.json ]]
done
rm "$nv/calls"
echo 'cdiVersion: 0.6.0' >"$nv/cdi/nvidia.yaml"
(umask 000 && nvidia_init)
printf '%s\n' 'modprobe nvidia' 'modprobe nvidia_modeset' 'modprobe nvidia_drm' 'modprobe nvidia_uvm' \
    'nvidia-modprobe -c 0 -c 1 -c 255 -m' 'nvidia-modprobe -u -c 0' "nvidia-ctk cdi generate --format=json --output=$nv/cdi/nvidia.json" | cmp - "$nv/calls"
python3 -m json.tool "$nv/cdi/nvidia.json" >/dev/null
[[ $(ls "$nv/cdi") == nvidia.json && $(stat -c '%F %a' "$nv/cdi/nvidia.json") == 'regular file 644' ]]

# The build audit must notice a missing NVIDIA file, although dump.erofs exits 0 for one.
sed -n '/^gpu_services=null/,/^fi/p' "$here/audit-build.sh" >"$tmp/nvidia-audit"
[[ -s $tmp/nvidia-audit ]]
mkdir -p "$tmp/audit-media/nvidia-overlay/usr" "$tmp/audit-bin"
printf '%s\n' nvidia nvidia_modeset nvidia_drm nvidia_uvm >"$tmp/modules.txt"
cat >"$tmp/audit-bin/dump.erofs" <<EOF
#!/bin/sh
[ "\$1 \$2" != '--cat --path=/lib/arca-os2/firecracker.json' ] || exec cat "$tmp/audit-settings"
if [ "\$1" = "--path=\$(cat "$tmp/audit-missing")" ]; then
    echo "<E> erofs: read inode failed @ \${1#--path=}" >&2
else
    printf 'Path : %s\nSize: 1  On-disk size: 1  regular file\n' "\${1#--path=}"
fi
EOF
chmod +x "$tmp/audit-bin/dump.erofs"
nvidia_audit() {
    printf '%s\n' "$1" >"$tmp/audit-missing"
    # shellcheck disable=SC2016
    PATH="$tmp/audit-bin:$PATH" media=$tmp/audit-media build=$tmp usr=$tmp/usr.raw \
        bash -euc 'die() { echo "$*" >&2; exit 1; }; . "$1"' _ "$tmp/nvidia-audit"
}
echo '{"gpuServices": true}' >"$tmp/audit-settings"
nvidia_audit none
for path in /bin/nvidia-smi /bin/nvidia-ctk /share/nvidia/version; do
    expect_failure "missing NVIDIA file /usr$path" nvidia_audit "$path"
done
sed -i /nvidia_uvm/d "$tmp/modules.txt"
expect_failure 'missing NVIDIA module nvidia_uvm' nvidia_audit none
# gpuServices belongs in an image with the driver, and in no other.
for settings in '{}' '{"gpuServices": false}' ''; do
    echo "$settings" >"$tmp/audit-settings"
    expect_failure 'gpuServices in the helper settings must be true' nvidia_audit none
done
mv "$tmp/audit-media/nvidia-overlay" "$tmp/audit-media/no-overlay"
echo '{"gpuServices": true}' >"$tmp/audit-settings"
expect_failure 'gpuServices in the helper settings must be null' nvidia_audit none
cp "$repo/os2/mkosi.extra/usr/lib/arca-os2/firecracker.json" "$tmp/audit-settings"
nvidia_audit none

# The build audit must notice an image that lacks the microVM boot file unit or a part of it.
sed -n '/^check_no_awk() {/,/^}/p; /^# MicroVMs start only from/,/^    die /p' "$here/audit-build.sh" >"$tmp/fc-audit"
grep -Fq 'does not start arca-fc-images.service' "$tmp/fc-audit"
mkdir "$tmp/fc-bin"
cat >"$tmp/fc-bin/dump.erofs" <<'EOF'
#!/bin/sh
file=$FC_ROOT/${2#--path=/}
[ "${file##*/lib/}" != "$FC_MISSING" ] || exit 0
if [ -L "$file" ]; then readlink "$file"; else cat "$file"; fi
EOF
chmod +x "$tmp/fc-bin/dump.erofs"
fc_audit() {
    # shellcheck disable=SC2016
    FC_ROOT=$repo/os2/mkosi.extra/usr FC_MISSING=$1 PATH="$tmp/fc-bin:$PATH" media=$repo/os2 usr=$tmp/usr.raw \
        bash -euc 'die() { echo "$*" >&2; exit 1; }; . "$1"' _ "$tmp/fc-audit"
}
fc_audit none
for file in arca-os2/fc-images arca-os2/firecracker.json systemd/system/arca-fc-images.service; do
    expect_failure "lacks the expected usr/lib/$file" fc_audit "$file"
done
expect_failure 'does not start arca-fc-images.service' fc_audit systemd/system/multi-user.target.wants/arca-fc-images.service

# The driver build refuses kernel files and downloads that do not match their checksums.
mkdir -p "$tmp/nv-kernel" "$tmp/nv-cache" "$tmp/nv-src" "$tmp/nv-stage"
printf 'release=6.18.0-arca-os2\n' >"$tmp/nv-kernel/kernel.info"
printf '%064d  kernel.info\n' 0 >"$tmp/nv-kernel/SHA256SUMS"
sed "s|/var/tmp/arca/tmp-s0-arca-os-2/|$tmp/|" "$here/build-nvidia.sh" >"$tmp/nv-build"
expect_failure 'kernel.info: FAILED' bash "$tmp/nv-build" "$tmp/nv-work" "$tmp/nv-out" "$tmp/nv-kernel"
sed -n "/^python3 - .*<<'PY'$/,/^PY$/p" "$here/build-nvidia.sh" | sed '1d;$d' >"$tmp/nv-fetch.py"
[[ -s $tmp/nv-fetch.py ]]
nvidia_driver=$tmp/nv-cache/nvidia_driver-linux-x86_64-$(cat "$repo/mkosi.images/nvidia/version")-archive.tar.xz
echo tampered >"$nvidia_driver"
expect_failure 'SHA256 mismatch for nvidia_driver' python3 "$tmp/nv-fetch.py" "$repo/mkosi.images/nvidia" "$tmp/nv-cache" "$tmp/nv-src" "$tmp/nv-stage" "$repo/COPYING"
[[ ! -e $nvidia_driver ]]

# The image build accepts only an intact overlay made for exactly this kernel.
sed -n '/^if \[\[ -n \$nvidia \]\]; then/,/^fi/p' "$here/build.sh" >"$tmp/nvidia-overlay"
[[ -s $tmp/nvidia-overlay ]]
echo CONFIG_A=y >"$tmp/nv-kernel/kernel.config"
nvidia_overlay() {
    rm -rf "$tmp/nv-dir" "$tmp/nv-media"
    mkdir -p "$tmp/nv-dir/overlay/usr" "$tmp/nv-media"
    cp -a "$repo/os2/mkosi.extra" "$tmp/nv-media/"
    if [[ -n ${4:-} ]]; then touch "$tmp/nv-dir/overlay/usr/$4"; fi
    printf 'version=1\nkernel=%s\nkernel_config_sha256=%s\n' "$1" "$2" >"$tmp/nv-dir/nvidia.info"
    (cd "$tmp/nv-dir" && sha256sum nvidia.info >SHA256SUMS)
    printf '%s' "$3" >>"$tmp/nv-dir/nvidia.info"
    # shellcheck disable=SC2016
    nvidia=$tmp/nv-dir kernel=$tmp/nv-kernel media=$tmp/nv-media artifacts=$tmp/nv-arca bash -euc 'die() { echo "$*" >&2; exit 1; }; . "$1"' _ "$tmp/nvidia-overlay"
}
nvidia_config=$(sha256sum "$tmp/nv-kernel/kernel.config" | cut -d' ' -f1)
mkdir "$tmp/nv-arca"
# A helper with GPU services has both strings, with other text around them.
gpu_helper=$'\1the spec is /run/cdi/nvidia.jsonmissing\2needs "gpuServices": trueunit\3'
printf '%s' "$gpu_helper" >"$tmp/nv-arca/arca-fc-helper"
nvidia_overlay 6.18.0-arca-os2 "$nvidia_config" ''
[[ -d $tmp/nv-media/nvidia-overlay/usr ]]
fc=usr/lib/arca-os2/firecracker.json
jq -e --slurpfile base "$repo/os2/mkosi.extra/$fc" '. == $base[0] + {gpuServices: true}' "$tmp/nv-media/mkosi.extra/$fc" >/dev/null
[[ $(stat -c %a "$tmp/nv-media/mkosi.extra/$fc") == $(stat -c %a "$repo/os2/mkosi.extra/$fc") ]]
expect_failure 'the NVIDIA overlay carries nvidia-cdi-refresh' nvidia_overlay 6.18.0-arca-os2 "$nvidia_config" '' nvidia-cdi-refresh.service
printf '%s' "${gpu_helper/nvidia.json/nvidia.yaml}" >"$tmp/nv-arca/arca-fc-helper"
expect_failure 'arca-fc-helper does not know /run/cdi/nvidia.json' nvidia_overlay 6.18.0-arca-os2 "$nvidia_config" ''
printf '%s' "${gpu_helper/gpuServices/}" >"$tmp/nv-arca/arca-fc-helper"
expect_failure 'arca-fc-helper does not know "gpuServices": true' nvidia_overlay 6.18.0-arca-os2 "$nvidia_config" ''
[[ $(jq .gpuServices "$tmp/nv-media/mkosi.extra/$fc") == null ]]
printf '%s' "$gpu_helper" >"$tmp/nv-arca/arca-fc-helper"
expect_failure 'built for a different kernel release' nvidia_overlay 6.18.1-arca-os2 "$nvidia_config" ''
expect_failure 'built for a different kernel config' nvidia_overlay 6.18.0-arca-os2 "${nvidia_config//[0-9]/0}" ''
expect_failure 'nvidia.info: FAILED' nvidia_overlay 6.18.0-arca-os2 "$nvidia_config" '# changed'

# Prod CA material must stay untouched by OS 2 changes when a base revision is given.
if [[ -n ${ARCA_OS2_UNTOUCHED_BASE:-} ]]; then
    git -C "$repo" diff --exit-code --stat "$ARCA_OS2_UNTOUCHED_BASE" -- incus-osd/certs incus-osd/internal/secureboot \
        scripts/arca/inject-prod-ca.sh scripts/arca/prod-ca.py scripts/arca/provision-prod-ca.sh scripts/arca/test/prod-ca.sh \
        doc/reference/arca-secure-boot.md
fi
printf '%s\n' 'Arca OS 2 validation passed'
