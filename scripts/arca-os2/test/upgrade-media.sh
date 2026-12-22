#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Make rescue media from a small made-up release and read them back.
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
repo=$(cd "$here/../.." && pwd)
tmp=$(mktemp -d)
trap 'python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$tmp"' EXIT
fail() { printf 'upgrade-media test: %s\n' "$*" >&2; exit 1; }

# Without settings the generator leaves the start of an installed machine alone.
generator=$repo/os2/initrd-tree/usr/lib/systemd/system-generators/arca-os2-upgrade
mkdir "$tmp/early"
ARCA_OS2_SETTINGS=$tmp/settings "$generator" "$tmp" "$tmp/early" "$tmp"
[[ -z $(ls -A "$tmp/early") ]] || fail 'the generator changed a normal start'
touch "$tmp/settings"
ARCA_OS2_SETTINGS=$tmp/settings "$generator" "$tmp" "$tmp/early" "$tmp"
for unit in arca-os2-provision.service systemd-repart.service systemd-veritysetup@usr.service; do
    [[ $(readlink "$tmp/early/$unit") == /dev/null ]] || fail "rescue media could start $unit"
done
grep -q '^Requires=.*arca-os2-upgrade.service' "$tmp/early/initrd.target" || fail 'rescue media do not upgrade'
! grep -q 'initrd-\|sysroot' "$tmp/early/initrd.target" || fail 'rescue media could start an installed system'

version=202601010001 release=$tmp/release
mkdir "$release"
python3 - "$tmp/boot.efi" <<'PY'
import struct, sys
names = {b".osrel": b"os", b".ucode": b"microcode", b".linux": b"kernel"}
out = bytearray(1024)
out[:2] = b"MZ"
struct.pack_into("<I", out, 0x3C, 64)
struct.pack_into("<4sHHIIIHH", out, 64, b"PE\0\0", 0x8664, len(names), 0, 0, 0, 240, 0x22)
struct.pack_into("<H", out, 88, 0x20B)
struct.pack_into("<II", out, 88 + 32, 4096, 512)
struct.pack_into("<I", out, 88 + 108, 16)
struct.pack_into("<I", out, 88 + 56, 4096 * 4)
for i, (name, content) in enumerate(names.items()):
    struct.pack_into("<8sIIII", out, 328 + 40 * i, name, len(content), 4096 * (i + 1), 512, len(out))
    out += content.ljust(512, b"\0")
struct.pack_into("<II", out, 88 + 112 + 32, len(out), 8)
open(sys.argv[1], "wb").write(out + b"signed!!")
PY
gzip -c "$tmp/boot.efi" >"$release/ArcaOS_$version.efi.gz"
printf usr | gzip -c >"$release/ArcaOS_$version.usr-x86-64.raw.gz"
entry() { jq -n --arg file "x86_64/$1" --arg type "$2" --arg sha256 "$(sha256sum "$release/$1" | cut -d' ' -f1)" \
    '{component: "os", filename: $file, sha256: $sha256, type: $type}'; }
{ entry "ArcaOS_$version.efi.gz" update-efi; entry "ArcaOS_$version.usr-x86-64.raw.gz" update-usr; } |
    jq -s --arg version $version '{channels: ["stable"], files: ., origin: "arca-os2/tpm2/required", version: $version}' >"$release/update.json"
head -c 64 /dev/zero | tr '\0' s >"$release/update.json.sig"
size=$(stat -c %s "$release/update.json")
{ cat "$release/update.json.sig"; python3 -c "import sys; sys.stdout.buffer.write(($size).to_bytes(4, 'big'))"
    cat "$release/update.json" "$release/ArcaOS_$version.efi.gz" "$release/ArcaOS_$version.usr-x86-64.raw.gz"; } >"$tmp/stream"
make() { "$here/upgrade-media.sh" "$release" "$@" >"$tmp/log" 2>&1; }

make stable "$tmp/usb" start=auto disk=/dev/disk/by-id/nvme-EXAMPLE || { cat "$tmp/log" >&2; fail 'no ISO was made'; }
iso=$tmp/usb/arca-upgrade.iso
[[ $(ls -A "$tmp/usb") == arca-upgrade.iso ]] || fail 'files were left beside the ISO'
isoinfo -R -x "/arca-upgrade/ArcaOS_$version.release" -i "$iso" | cmp - "$tmp/stream" || fail 'the ISO holds another release'
# What firmware starts from an ISO: the signed boot image as it is, and the settings beside it.
starts() {
    local efi
    efi=$1@@$(($(sfdisk --json "$1" | jq '.partitiontable.partitions[0].start') * 512))
    mtype -i "$efi" ::/EFI/BOOT/BOOTX64.EFI | cmp - "$tmp/boot.efi" || fail 'the signed boot image changed'
    mtype -i "$efi" ::/EFI/BOOT/BOOTX64.EFI.extra.d/arca-upgrade.cred >"$tmp/settings"
}
starts "$iso"
diff - "$tmp/settings" <<SETTINGS || fail 'the settings are wrong'
version=$version
channel=stable
digest=$(sha256sum "$release/update.json" | cut -d' ' -f1)
start=auto
disk=/dev/disk/by-id/nvme-EXAMPLE
SETTINGS

make stable "$tmp/net" release=http://192.0.2.1:8000/arca.release address=192.0.2.4/24 gateway=192.0.2.1 card=02:00:00:00:00:01 ||
    { cat "$tmp/log" >&2; fail 'no network start was made'; }
cmp "$tmp/net/ArcaOS_$version.release" "$tmp/stream" || fail 'the release to serve is wrong'
# A slow virtual CD holds only what the machine starts. The rest comes from the address in the settings.
starts "$tmp/net/arca-upgrade.iso"
grep -qxF 'release=http://192.0.2.1:8000/arca.release' "$tmp/settings" || fail 'the small ISO has no address'
! isoinfo -R -f -i "$tmp/net/arca-upgrade.iso" | grep -q 'release$' || fail 'the small ISO holds the release'
grep -q sbsign "$tmp/log" || fail 'nothing says that the boot image needs its signature again'
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=$here python3 - "$tmp/net/arca-upgrade.efi" "$tmp/initrd" <<'PY'
import sys
from microcode import pe_sections
data = open(sys.argv[1], "rb").read()
sections = pe_sections(data)
assert sections[".osrel"] == b"os" and sections[".linux"] == b"kernel" and b"signed" not in data
assert sections[".ucode"].startswith(b"microcode".ljust(12, b"\0") + b"070701")
open(sys.argv[2], "wb").write(sections[".ucode"][12:])
PY
cpio --quiet -i --to-stdout .extra/credentials/arca-upgrade.cred <"$tmp/initrd" | grep -qxF 'gateway=192.0.2.1' ||
    fail 'the network start has no settings'

refuses() { ! make "$@" || fail "accepted: $*"; [[ ! -e $2 ]] || fail "left files after: $*"; }
for setting in start=yes disk=/dev/sda retry finish=halt release=https://192.0.2.1/a release=http://example.com/a target=all $'start=auto\ndisk=x' address=192.0.2.4/24; do
    refuses stable "$tmp/no" "$setting"
done
refuses testing "$tmp/no" start=auto
printf x >>"$release/ArcaOS_$version.usr-x86-64.raw.gz"
! make stable "$tmp/damaged" || fail 'a damaged release was packed'
