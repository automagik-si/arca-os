#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
export LC_ALL=C

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/arca-os2/common.sh
source "$here/common.sh"
[[ $# == 4 ]] || die "usage: $0 BUILD_DIR VERSION MKOSI_PROJECT BASE_INITRD"
build=$1 prefix=ArcaOS_$2 media=$3 initrd=$4
python3 "$here/audit.py" "$build/$prefix.manifest"
for suffix in raw efi initrd kernel-modules-initrd; do
    [[ -s $build/$prefix.$suffix ]] || die "missing split artifact $suffix"
done
sbverify --cert "$media/mkosi.crt" "$build/$prefix.efi"
python3 "$here/microcode.py" "$build/$prefix.efi"
sections=$(objdump -h "$build/$prefix.efi")
for section in .pcrsig .pcrpkey; do
    grep -Fq "$section" <<<"$sections" || die "UKI lacks signed PCR section $section"
done
# The fstab generator would otherwise mount the EROFS /usr with rootfstype=ext4.
objcopy -O binary --only-section=.cmdline "$build/$prefix.efi" "$build/cmdline.txt"
tr '\0' ' ' <"$build/cmdline.txt" | tr -s ' ' '\n' | grep -qxF mount.usrfstype=erofs ||
    die 'UKI command line lacks mount.usrfstype=erofs'
for name in usr-x86-64 usr-x86-64-verity usr-x86-64-verity-sig; do
    files=("$build/$prefix.$name".*.raw)
    [[ ${#files[@]} == 1 && -s ${files[0]} ]] || die "missing split partition $name"
    case "$name" in
        usr-x86-64) usr=${files[0]}; continue ;;
        usr-x86-64-verity) limit=$((256 * 1024**2)) ;;
        *) limit=$((1024**2)) ;;
    esac
    [[ $(stat -c %s "${files[0]}") -eq $limit ]] || die "$name does not fit its slot"
done
dump.erofs -s "$usr" >"$build/erofs.txt"
bytes=$(awk -F: '
    /^Filesystem blocksize:/ {size=$2}
    /^Filesystem blocks:/ {blocks=$2}
    END {if (size>0 && blocks>0) printf "%.0f", size*blocks; else exit 1}
' "$build/erofs.txt")
# fit-slots.sh cut the partition to what dm-verity covers, which has to be the whole file system.
[[ $bytes -eq $(stat -c %s "$usr") && $bytes -le $((3 * 1024**3)) ]] || die 'the EROFS filesystem does not fit every /usr slot in use'
modules_initrd=$build/$prefix.kernel-modules-initrd
audit_tmp=$(mktemp -d)
trap 'rm -r -- "$audit_tmp"' EXIT
objcopy -O binary --only-section=.initrd "$build/$prefix.efi" "$audit_tmp/uki-initrd"
python3 "$here/audit-artifacts.py" initrd "$audit_tmp/uki-initrd" "$build/$prefix.initrd" "$initrd" "$modules_initrd"
zstd -dc "$modules_initrd" | cpio --quiet -it |
    sed -nE 's|.*/([^/]+)\.ko(\..*)?$|\1|p' | tr '-' '_' | sort -u >"$build/initrd-modules.txt"
mkdir "$audit_tmp/modules"
zstd -dc "$modules_initrd" | (cd "$audit_tmp/modules" && cpio --quiet -idm --no-absolute-filenames)
: >"$build/enterprise-drivers.txt"
for driver in hpsa tg3 bnx2 bnx2x ixgbe mlx4_core mlx4_en mlx4_ib be2net i40e bnxt_en mgag200 gve ena; do
    module=$(find "$audit_tmp/modules/usr/lib/modules" -type f -size +0c \
        \( -name "$driver.ko" -o -name "$driver.ko.gz" -o -name "$driver.ko.xz" -o -name "$driver.ko.zst" \) \
        -printf '%P\n')
    [[ -n $module && $module != *$'\n'* ]] || die "missing or ambiguous initrd module $driver"
    dump.erofs --cat --path="/lib/modules/$module" "$usr" >"$audit_tmp/${module##*/}" &&
        [[ -s $audit_tmp/${module##*/} ]] ||
        die "missing EROFS /usr module $driver"
    cmp -s "$audit_tmp/${module##*/}" "$audit_tmp/modules/usr/lib/modules/$module" ||
        die "EROFS /usr and initrd modules differ for $driver"
    firmware=$(modinfo -F firmware "$audit_tmp/${module##*/}") || die "cannot inspect firmware for $driver"
    printf '%s usr/lib/modules/%s\n' "$driver" "$module" >>"$build/enterprise-drivers.txt"
    if [[ -n $firmware ]]; then
        python3 "$here/audit-artifacts.py" firmware "$usr" "$audit_tmp/modules" "$driver" \
            <<<"$firmware" >>"$build/enterprise-drivers.txt"
    fi
done
zstd -dc "$initrd" | cpio --quiet -it >"$build/initrd-contents.txt"
if grep -Eq '(^|/)(bin|sbin)/(apt[^/]*|dpkg[^/]*|python3[^/]*|sshd|incus[^/]*)$' "$build/initrd-contents.txt"; then
    die 'forbidden package tool or executable in the initrd'
fi
opt_in=usr/lib/arca-os2/repart-no-tpm2.d/30-root.conf.d/10-no-tpm2.conf
diagnostics=usr/lib/systemd/system/arca-os2-emergency-diag.service
emergency_link=usr/lib/systemd/system/emergency.target.wants/${diagnostics##*/}
files=(usr/lib/arca-os2/provision usr/lib/arca-os2/security-mode usr/lib/arca-os2/encryption-profile
       usr/lib/arca-os2/secure-boot-mode usr/lib/arca-os2/secure-boot-profile
       usr/lib/arca-os2/mkfs/mkfs.xfs usr/lib/arca-os2/repart.d/30-root.conf
       usr/lib/arca-os2/drives usr/lib/arca-os2/repart.d/60-arca-pool0.conf
       usr/lib/systemd/system/dev-mapper-root.device.d/arca-os2.conf
       usr/lib/systemd/system/dev-mapper-usr.device.d/arca-os2.conf
       usr/lib/modules-load.d/arca-os2.conf usr/lib/systemd/system/sysusr-usr.mount.d/arca-os2.conf
       usr/lib/arca-os2/boot-message usr/lib/arca-os2/emergency-diag "$diagnostics" "$emergency_link"
       usr/bin/partx usr/lib/arca-os2/os-update usr/lib/systemd/system/arca-os2-upgrade.service
       usr/lib/systemd/system-generators/arca-os2-upgrade usr/lib/systemd/systemd-{sysupdate,import,networkd}
       usr/sbin/{sfdisk,fsck.fat,veritysetup} usr/lib/sysupdate.d/{10-usr,20-usr-verity,30-usr-verity-sig,90-uki}.transfer)
case "$(cat "$media/initrd-tree/usr/lib/arca-os2/encryption-profile")" in
    tpm2) ! grep -qF repart-no-tpm2.d "$build/initrd-contents.txt" || die 'tpm2 image carries unencrypted layouts' ;;
    no-tpm2-opt-in) files+=("$opt_in" "${opt_in/30-root/60-arca-pool0}") ;;
    *) die 'unknown encryption profile' ;;
esac
for file in "${files[@]}"; do
    grep -qxF -e "$file" -e "./$file" "$build/initrd-contents.txt" || die "$file is absent from the UKI initrd"
done
# The provisioning and installer paths need these tools before the switch to /usr.
for tool in blkid blockdev cmp dd dmsetup grep mount numfmt readlink sed systemd-notify umount wipefs xargs; do
    grep -Eq "(^|/)usr/s?bin/$tool\$" "$build/initrd-contents.txt" || die "the UKI initrd lacks $tool"
done
link_info=$(zstd -dc "$initrd" | cpio --quiet -itv "$emergency_link" "./$emergency_link")
[[ $link_info == l*" $emergency_link -> ../${diagnostics##*/}" ||
   $link_info == l*" ./$emergency_link -> ../${diagnostics##*/}" ]] ||
    die 'UKI initrd lacks the emergency diagnostics symlink'
link_info=$(dump.erofs --path="/${emergency_link#usr/}" "$usr")
[[ $link_info == *'symlink file'* ]] || die 'EROFS /usr lacks the emergency diagnostics symlink'
[[ $(dump.erofs --cat --path="/${emergency_link#usr/}" "$usr") == "../${diagnostics##*/}" ]] ||
    die 'EROFS /usr emergency diagnostics symlink has the wrong target'
for file in usr/lib/arca-os2/{boot-message,emergency-diag,security-profile,reboot-unblessed,sudoers,apply-seed,apply-cloud-seed,boot-ok,nvidia-init,drives,storage-pools,lvm.conf} \
    usr/lib/arca-os2/data-drive.d/10-arca-pool1.conf usr/lib/systemd/system/arca-os2-storage-pools.service "$diagnostics"; do
    expected=$(cat "$media/mkosi.extra/$file")
    [[ -n $expected && $(dump.erofs --cat --path="/${file#usr/}" "$usr") == "$expected" ]] ||
        die "EROFS /usr lacks the expected $file"
done
helper=$media/mkosi.extra/usr/lib/arca-os2/os-update
[[ -s $helper ]] || die 'the build has no os-update'
dump.erofs --cat --path=/lib/arca-os2/os-update "$usr" | cmp -s - "$helper" || die 'EROFS /usr lacks the expected os-update'
zstd -dc "$initrd" | cpio --quiet -i --to-stdout usr/lib/arca-os2/os-update ./usr/lib/arca-os2/os-update |
    cmp -s - "$helper" || die 'UKI initrd lacks the expected os-update'
keys=$media/mkosi.extra/usr/lib/arca-os2/update-keys
[[ $(find "$keys" -maxdepth 1 -name '*.pub' -size 32c | wc -l) == 2 ]] || die 'the build needs exactly two update keys'
while read -r key; do
    dump.erofs --cat --path="/lib/arca-os2/update-keys/$key" "$usr" | cmp -s - "$keys/$key" ||
        die "EROFS /usr lacks the update key $key"
    zstd -dc "$initrd" | cpio --quiet -i --to-stdout "usr/lib/arca-os2/update-keys/$key" "./usr/lib/arca-os2/update-keys/$key" |
        cmp -s - "$keys/$key" || die "UKI initrd lacks the update key $key"
done < <(find "$keys" -name '*.pub' -printf '%P\n')
# Older versions have published faults that a hostile image or container can use, the last one CVE-2026-133553.
crun_minimum=1.32
dump.erofs --cat --path=/bin/crun "$usr" >"$audit_tmp/crun" && [[ -s $audit_tmp/crun ]] || die 'missing /usr/bin/crun'
cmp -s "$audit_tmp/crun" "$media/mkosi.extra/usr/bin/crun" || die '/usr/bin/crun is not the one this build made'
# Run it with the loader and the libraries of the image, not with those of the builder.
mkdir "$audit_tmp/libraries"
image_library() {
    local path=/lib/x86_64-linux-gnu/$1 name
    [[ ! -e $audit_tmp/libraries/$1 ]] || return 0
    if [[ $(dump.erofs --path="$path" "$usr" 2>/dev/null) == *'symlink file'* ]]; then
        path=${path%/*}/$(dump.erofs --cat --path="$path" "$usr")
    fi
    dump.erofs --cat --path="$path" "$usr" >"$audit_tmp/libraries/$1" 2>/dev/null &&
        [[ -s $audit_tmp/libraries/$1 ]] || die "the image lacks $1, which crun needs"
    for name in $(needed "$audit_tmp/libraries/$1"); do image_library "$name"; done
}
needed() { readelf -dW "$1" | sed -n 's/.*(NEEDED).*\[\(.*\)\]$/\1/p'; }
loader=ld-linux-x86-64.so.2
for name in "$loader" $(needed "$audit_tmp/crun"); do image_library "$name"; done
chmod 0700 "$audit_tmp/crun" "$audit_tmp/libraries/$loader"
crun_version=$("$audit_tmp/libraries/$loader" --library-path "$audit_tmp/libraries" "$audit_tmp/crun" --version | sed -n 's/^crun version //p') || die 'cannot run /usr/bin/crun'
[[ $crun_version =~ ^[0-9]+(\.[0-9]+)+$ ]] || die 'cannot read the crun version'
printf '%s\n' "$crun_minimum" "$crun_version" | sort -VC || die "crun $crun_version is older than $crun_minimum"
# crun is GPL: the image carries its notices, and its source and build script are published beside the image.
for name in COPYING COPYING.libcrun COPYING.libocispec Apache-2.0 NOTICE; do
    notice=$media/mkosi.extra/usr/share/licenses/crun/$name
    [[ -s $notice ]] && dump.erofs --cat --path="/share/licenses/crun/$name" "$usr" | cmp -s - "$notice" ||
        die "the image lacks the crun notice $name"
done
crun_source=$build/$prefix.crun-source.tar
source_sha=$(sed -n 's/^source_sha=//p' "$here/stage-crun.sh")
[[ -s $crun_source && $(tar -xOf "$crun_source" "crun-source/crun-$crun_version.tar.gz" | sha256sum) == "$source_sha  -" ]] ||
    die "missing the source of crun $crun_version"
tar -xOf "$crun_source" crun-source/stage-crun.sh | cmp -s - "$here/stage-crun.sh" || die 'missing the build script of crun'
# The signed initrd, the emitted EROFS /usr and the emitted ESP must all carry the requested profiles.
initrd_file() {
    zstd -dc "$initrd" | cpio --quiet -i --to-stdout "usr/lib/arca-os2/$1" "./usr/lib/arca-os2/$1"
}
# Fresh roots have no /etc/alternatives/awk. Check the emitted scripts as well as their source copies.
check_no_awk() {
    [[ -n $2 ]] || die "missing boot script $1"
    local pattern='(^|[^[:alnum:]_-])awk([^[:alnum:]_-]|$)'
    if grep -Eq "$pattern" <<<"$2"; then
        die "$1 requires an awk alternative on a fresh root"
    fi
}
for name in security-profile emergency-diag reboot-unblessed apply-seed apply-cloud-seed boot-ok enrollment-console link-standalone nvidia-init drives storage-pools; do
    script=$(dump.erofs --cat --path="/lib/arca-os2/$name" "$usr") || die "cannot read $name from the EROFS /usr"
    check_no_awk "$name (EROFS)" "$script"
done
for name in provision drives emergency-diag; do
    script=$(initrd_file "$name") || die "cannot read $name from the UKI initrd"
    [[ $script == "$(cat "$media/initrd-tree/usr/lib/arca-os2/$name")" ]] || die "UKI initrd carries a different $name"
    check_no_awk "$name (initrd)" "$script"
done
# MicroVMs start only from the files that this unit puts on the engine volume.
for file in usr/lib/arca-os2/{fc-images,firecracker.json} usr/lib/systemd/system/arca-fc-images.service; do
    expected=$(cat "$media/mkosi.extra/$file")
    [[ -n $expected && $(dump.erofs --cat --path="/${file#usr/}" "$usr") == "$expected" ]] ||
        die "EROFS /usr lacks the expected $file"
    check_no_awk "$file (EROFS)" "$expected"
done
[[ $(dump.erofs --cat --path=/lib/systemd/system/multi-user.target.wants/arca-fc-images.service "$usr") == ../arca-fc-images.service ]] ||
    die 'EROFS /usr does not start arca-fc-images.service'
grep -qxF erofs "$build/initrd-modules.txt" || die 'UKI initrd lacks the erofs module for /usr'
[[ $(zstd -dc "$initrd" | cpio --quiet -i --to-stdout usr/lib/modules-load.d/arca-os2.conf \
    ./usr/lib/modules-load.d/arca-os2.conf) == erofs ]] || die 'UKI initrd does not load erofs early'
for name in secure-boot-profile encryption-profile ca-mode; do
    expected=$(cat "$media/initrd-tree/usr/lib/arca-os2/$name") || die "cannot read the requested $name"
    [[ -n $expected ]] || die "empty requested $name"
    actual=$(initrd_file "$name") || die "cannot read $name from the UKI initrd"
    [[ $actual == "$expected" ]] || die "UKI initrd carries a different $name"
    actual=$(dump.erofs --cat --path="/lib/arca-os2/$name" "$usr") || die "cannot read $name from the EROFS /usr"
    [[ $actual == "$expected" ]] || die "EROFS /usr carries a different $name"
done
[[ $(PYTHONDONTWRITEBYTECODE=1 python3 "$here/uki-ca-mode.py" "$build/$prefix.efi") == "$(cat "$media/initrd-tree/usr/lib/arca-os2/ca-mode")" ]] ||
    die 'the boot image does not say which keys it was built with, so nobody could make rescue media from it'
secure=$(cat "$media/initrd-tree/usr/lib/arca-os2/secure-boot-profile")
grep -qxF "secure_boot_profile=$secure" "$build/profiles.info" || die '/usr carries a different Secure Boot profile'
case "$secure" in
    required) enroll=force ;;
    no-secure-boot-opt-in) enroll=manual ;;
    *) die 'unknown Secure Boot profile' ;;
esac
python3 "$here/esp.py" "$build/$prefix.raw" loader/loader.conf >"$build/loader.conf" ||
    die 'cannot read loader.conf from the emitted ESP'
"$here/loader-policy.sh" "$build/loader.conf" "$media/mkosi.extra/boot/loader/loader.conf" "$enroll"
modules=$(sed -n '/^KernelInitrdModules=/,/^RemoveFiles=/{ /^        /p; }' "$media/mkosi.conf")
for driver in $modules; do
    grep -qxF "$driver" "$build/modules.txt" || die "missing installed module $driver"
    grep -qxF "$driver" "$build/initrd-modules.txt" || die "missing initrd module $driver"
done
for driver in rbd amdgpu be2net r8152 cdc_ether cdc_ncm ax88179_178a; do
    grep -qxF "$driver" "$build/modules.txt" || die "missing installed module $driver"
done
# Root's switch for GPU services ships with the NVIDIA driver and nowhere else.
gpu_services=null
[[ ! -d $media/nvidia-overlay/usr ]] || gpu_services=true
[[ $(dump.erofs --cat --path=/lib/arca-os2/firecracker.json "$usr" | jq .gpuServices) == "$gpu_services" ]] ||
    die "gpuServices in the helper settings must be $gpu_services in this image"
if [[ -d $media/nvidia-overlay/usr ]]; then
    for driver in nvidia nvidia_modeset nvidia_drm nvidia_uvm; do
        grep -qxF "$driver" "$build/modules.txt" || die "missing NVIDIA module $driver"
    done
    for path in /bin/nvidia-smi /bin/nvidia-ctk /share/nvidia/version; do
        # dump.erofs exits 0 for a missing path.
        [[ $(dump.erofs --path="$path" "$usr" 2>/dev/null) == *'regular file'* ]] || die "missing NVIDIA file /usr$path"
    done
fi
grep -qxF 'firecracker_version=v1.18.0' "$build/arcapack.info"
grep -qxF 'firecracker_archive_sha256=1ac8eec866dd5eea14efecf6323e22b23eea24054545338a5b34bc5bca6623cd' "$build/arcapack.info"
engine=$media/repart.d/50-arca-engine.conf
grep -qxF 'Format=xfs' "$engine"
grep -qxF 'MountPoint=/var/lib/arca-engine:exec,dev,nosuid' "$engine"
grep -qxF 'SizeMaxBytes=1536G' "$engine"
grep -qxF 'CopyBlocks=/run/arca-os2/blank' "$media/repart.d/60-arca-pool0.conf"
grep -qxF 'Options=exec,dev,nosuid' "$media/mkosi.extra/usr/lib/systemd/system/var-lib-arca\x2dengine.mount"
