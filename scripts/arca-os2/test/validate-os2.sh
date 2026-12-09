#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
repo=$(cd "$here/../.." && pwd)
tmp=$(mktemp -d)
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

find "$here" "$repo/os2" -type f \( -name '*.sh' -o -perm /111 \) -print0 |
    xargs -0 shellcheck -S warning -x -P "$repo" "$repo/kernel/build-os2-kernel.sh"
grep -qxF 'MinimumVersion=27.1' "$repo/os2/mkosi.conf"
if command -v mkosi >/dev/null; then
    [[ $(mkosi --version) == 'mkosi 27.1' ]]
    mkosi -C "$repo/os2" --image-version 202601010001 summary >"$tmp/mkosi"
    grep -q 'Image ID: ArcaOS' "$tmp/mkosi"
    grep -q 'Image Version: 202601010001' "$tmp/mkosi"
    mkosi -C "$repo/os2/initrd" summary >"$tmp/initrd"
    grep -q "Extra Trees: $repo/os2/initrd-tree" "$tmp/initrd"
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
    parser = ConfigParser(interpolation=None)
    parser.read(path)
    return parser[section]

slots = [
    ("esp", "esp", "1G"),
    ("usr-a", "usr", "3G"),
    ("usr-a-verity", "usr-verity", "256M"),
    ("usr-a-verity-sig", "usr-verity-sig", "16M"),
    ("usr-b", "usr", "3G"),
    ("usr-b-verity", "usr-verity", "256M"),
    ("usr-b-verity-sig", "usr-verity-sig", "16M"),
    ("root", "root", "8G"),
    ("arca-state", "linux-generic", "64G"),
    ("arca-engine", "linux-generic", "200G"),
]
layout = [config(p, "Partition") for p in sorted((os2 / "repart.d").glob("*.conf"))]
assert [(p["Label"], p["Type"], p["SizeMinBytes"]) for p in layout] == slots
assert all(p["SizeMinBytes"] == p["SizeMaxBytes"] and p["Weight"] == "0" for p in layout[:-1])
assert "SizeMinBytes" not in config(os2 / "mkosi.repart/12-usr-verity-sig.conf", "Partition")
assert all(p["NoAuto"] == "yes" and "Format" not in p for p in layout[4:7])
assert all(p["Encrypt"] == "tpm2" for p in layout[-3:])
assert [p["MountPoint"] for p in layout[-3:]] == [
    "/:noexec,nodev,nosuid", "/var/lib/arca:noexec,nodev,nosuid",
    "/var/lib/arca-engine:exec,dev,nosuid",
]
engine = layout[-1]
assert engine["Format"] == "xfs" and engine["Weight"] == engine["PaddingWeight"] == "1000"
assert config(os2 / "rehearsal.d/40-arca-state.conf.d/10-size.conf", "Partition")["SizeMaxBytes"] == "4G"
assert config(os2 / "rehearsal.d/50-arca-engine.conf.d/10-size.conf", "Partition")["SizeMinBytes"] == "4G"
provision = (os2 / "initrd-tree/usr/lib/arca-os2/provision").read_text()
assert "--tpm2-pcrs=7" in provision and "--tpm2-public-key-pcrs=11" in provision
boot_ok = (os2 / "mkosi.extra/usr/lib/arca-os2/boot-ok").read_text()
assert 'xfs_info "$engine"' in boot_ok and "reflink=1" in boot_ok
assert provision.index("TPM 2.0 resource manager missing") < provision.index("systemd-repart --dry-run=no")
units = os2 / "mkosi.extra/usr/lib/systemd/system"
assert config(units / r"var-lib-arca\x2dengine.mount", "Mount")["Options"] == "exec,dev,nosuid"
assert config(units / "arca.service", "Service")["User"] == "arca"
assert "boot-complete.target" in config(units / "arca-boot-ok.service", "Unit")["Before"]
assert config(units / "systemd-bless-boot.service.d/arca.conf", "Unit")["Requires"] == "arca-boot-ok.service"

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
assert targets[-1]["TriesLeft"] == "3" and targets[-1]["PathRelativeTo"] == "boot"

mkosi = config(os2 / "mkosi.conf", "Content")
drivers = set(mkosi["KernelInitrdModules"].split())
required = set("""
ixgbe i40e ice mlx5_core mlx5_ib bnxt_en igb igc e1000e r8169 tg3 sfc virtio_net
nvme nvme_core mpt3sas megaraid_sas smartpqi hpsa ahci sd_mod scsi_transport_sas vmd
virtio_blk virtio_scsi dm_crypt dm_verity dm_thin_pool xfs ext4 erofs overlay
kvm kvm_intel kvm_amd vhost_vsock vhost_net tun bridge nf_tables wireguard
ipmi_si ipmi_devintf ipmi_ssif ipmi_msghandler tpm_tis tpm_crb efivarfs acpi_ipmi ast i2c_i801 skx_edac
""".split())
assert required <= drivers, required - drivers
assert NEEDED <= set(mkosi["Packages"].split())
assert re.search(r"(?m)^CONFIG_DRM_AST=m$", (repo / "kernel/os2.config").read_text())
assert re.search(r"(?m)^CONFIG_EDAC_SKX=m$", (repo / "kernel/os2.config").read_text())

def write_manifest(name, packages):
    (tmp / name).write_text(json.dumps({"packages": [{"name": p} for p in sorted(packages)]}))

write_manifest("good.json", NEEDED | {"apt", "dpkg", "gcc-14-base"})
write_manifest("missing.json", NEEDED - {"systemd-repart"})
for forbidden in ("incus-osd", "lxc-utils", "docker.io", "containerd", "kubelet", "openssh-server",
                  "python3-minimal", "qemu-system-x86", "gcc-14", "clang-19"):
    write_manifest(f"{forbidden}.json", NEEDED | {forbidden})
PY
python3 "$here/audit.py" "$tmp/good.json"
expect_failure 'missing required packages: systemd-repart' python3 "$here/audit.py" "$tmp/missing.json"
for name in incus-osd lxc-utils docker.io containerd kubelet openssh-server python3-minimal qemu-system-x86 gcc-14 clang-19; do
    expect_failure "forbidden packages: $name" python3 "$here/audit.py" "$tmp/$name.json"
done
# Final tree check must reject a forbidden Debian bootstrap executable if it survived cleanup.
mkdir -p "$tmp/image/usr/bin"
touch "$tmp/image/usr/bin/apt-get"
expect_failure 'forbidden executable matches /usr/bin/apt' env "BUILDROOT=$tmp/image" "$repo/os2/mkosi.finalize.d/90-audit"

# systemd-analyze validates the units against a root containing executables and the host's dependency units.
unit_root=$tmp/unit-root
mkdir -p "$unit_root/usr/lib/systemd" "$unit_root/etc" "$unit_root/usr/local/bin" "$unit_root/usr/lib/arca-os2"
cp -a /usr/lib/systemd/system "$unit_root/usr/lib/systemd/"
cp -a "$repo/os2/"{mkosi.extra,initrd-tree,rehearsal-tree}/usr/lib/systemd/system/. "$unit_root/usr/lib/systemd/system/"
for executable in usr/lib/arca-os2/{boot-ok,provision,enrollment-console,rehearsal} usr/local/bin/arca usr/bin/test; do
    install -D -m0755 /usr/bin/true "$unit_root/$executable"
done
printf 'ID=debian\n' >"$unit_root/etc/os-release"
systemd-analyze --root="$unit_root" verify --man=no --generators=no --recursive-errors=no \
    arca.service arca-boot-ok.service arca-console.service arca-os2-provision.service \
    arca-os2-rehearsal.service boot.mount var-lib-arca.mount 'var-lib-arca\x2dengine.mount'

expect_failure '--ca prod requires --prod-fingerprints' "$here/build.sh" --ca prod --check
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
"$here/hardware-intake.sh" --sanitized >"$tmp/intake"
for line in 'CPU, memory and NUMA' 'PCI IDs and bindings' 'TPM 2.0 devices and PCR banks' 'dbDefault' 'IPMI and BMC'; do
    grep -Fq "$line" "$tmp/intake"
done
printf '%s\n' 'Arca OS 2 validation passed'
