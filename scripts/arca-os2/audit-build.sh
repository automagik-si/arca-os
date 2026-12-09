#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
export LC_ALL=C

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/arca-os2/common.sh
source "$here/common.sh"
[[ $# == 3 ]] || die "usage: $0 BUILD_DIR VERSION MKOSI_PROJECT"
build=$1 prefix=ArcaOS_$2 media=$3
python3 "$here/audit.py" "$build/$prefix.manifest"
for suffix in raw efi initrd kernel-modules-initrd; do
    [[ -s $build/$prefix.$suffix ]] || die "missing split artifact $suffix"
done
sbverify --cert "$media/mkosi.crt" "$build/$prefix.efi"
sections=$(objdump -h "$build/$prefix.efi")
for section in .pcrsig .pcrpkey; do
    grep -Fq "$section" <<<"$sections" || die "UKI lacks signed PCR section $section"
done
for name in usr-x86-64 usr-x86-64-verity usr-x86-64-verity-sig; do
    files=("$build/$prefix.$name".*.raw)
    [[ ${#files[@]} == 1 && -s ${files[0]} ]] || die "missing split partition $name"
    case "$name" in
        usr-x86-64) limit=$((3 * 1024**3)); usr=${files[0]} ;;
        usr-x86-64-verity) limit=$((256 * 1024**2)) ;;
        *) limit=$((16 * 1024**2)) ;;
    esac
    [[ $(stat -c %s "${files[0]}") -eq $limit ]] || die "$name does not fit its slot"
done
dump.erofs -s "$usr" >"$build/erofs.txt"
bytes=$(awk -F: '
    /^Filesystem blocksize:/ {size=$2}
    /^Filesystem blocks:/ {blocks=$2}
    END {if (size>0 && blocks>0) printf "%.0f", size*blocks; else exit 1}
' "$build/erofs.txt")
[[ $bytes -lt $((3 * 1024**3)) ]] || die 'the EROFS filesystem needs headroom in the 3 GiB slot'
lsinitramfs "$build/$prefix.kernel-modules-initrd" |
    sed -nE 's|.*/([^/]+)\.ko(\..*)?$|\1|p' | tr '-' '_' | sort -u >"$build/initrd-modules.txt"
lsinitramfs "$build/$prefix.initrd" >"$build/initrd-contents.txt"
if grep -Eq '(^|/)(bin|sbin)/(apt[^/]*|dpkg[^/]*|python3[^/]*|sshd|incus[^/]*)$' "$build/initrd-contents.txt"; then
    die 'forbidden package tool or executable in the initrd'
fi
grep -E -x 'usr/lib/arca-os2/provision|\./usr/lib/arca-os2/provision' "$build/initrd-contents.txt" >/dev/null ||
    die 'provisioning unit payload is absent from the UKI initrd'
modules=$(sed -n '/^KernelInitrdModules=/,/^RemoveFiles=/{ /^        /p; }' "$media/mkosi.conf")
for driver in $modules; do
    grep -qxF "$driver" "$build/modules.txt" || die "missing installed module $driver"
    grep -qxF "$driver" "$build/initrd-modules.txt" || die "missing initrd module $driver"
done
for driver in rbd amdgpu; do
    grep -qxF "$driver" "$build/modules.txt" || die "missing installed module $driver"
done
grep -qxF 'firecracker_version=v1.18.0' "$build/arcapack.info"
grep -qxF 'firecracker_archive_sha256=1ac8eec866dd5eea14efecf6323e22b23eea24054545338a5b34bc5bca6623cd' "$build/arcapack.info"
engine=$media/repart.d/50-arca-engine.conf
grep -qxF 'Format=xfs' "$engine"
grep -qxF 'MountPoint=/var/lib/arca-engine:exec,dev,nosuid' "$engine"
grep -qxF 'Options=exec,dev,nosuid' "$media/mkosi.extra/usr/lib/systemd/system/var-lib-arca\x2dengine.mount"
grep -q 'SYSTEMD_REPART_MKFS_OPTIONS_xfs=.*reflink=1' "$media/initrd-tree/usr/lib/arca-os2/provision"
