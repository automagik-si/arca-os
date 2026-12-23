#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Wraps a built image in an interactive UEFI installer ISO for optical, virtual and USB media.
# With "net" the ISO stays small enough for UEFI HTTP boot: the image goes to NEW_ISO.image, and the
# installer asks for its web address and accepts only that exact file. NEW_ISO.efi is the same small
# installer as one EFI program, for firmware that does not take an ISO over HTTP (Dell does not).
# ARCA_INSTALLER_SEED names an optional folder with the owner's node.json and tokens/SERVER_NAME/ID.hash, so
# a new server trusts the owner's Arca from its first start. It takes token hashes only, never a token.
# ARCA_INSTALLER_TEST_IMAGE=yes allows an image signed with test keys, which no release can ever update.
set -euo pipefail
umask 022

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/arca-os2/common.sh
source "$here/common.sh"
os2=$here/../../os2

[[ $# == 3 || ( $# == 4 && $4 == net ) ]] || die "usage: $0 IMAGE_DIR KERNEL.deb NEW_ISO [net]"
image=$(realpath -e "$1") kernel=$(realpath -e "$2") iso=$(realpath -m "$3")
net=${4:-}
[[ ! -e $iso && ! -e $iso.image && ! -e $iso.efi ]] || die 'use a new ISO path'
for tool in busybox cpio depmod dpkg-deb efibootmgr genisoimage grub-mkimage grub-mkstandalone isoinfo jq ldd mcopy mformat mmd sfdisk wipefs zstd; do
    command -v "$tool" >/dev/null || die "missing tool $tool"
done
grep -qxF 'profile=bare-metal' "$image/ca.info" || die 'use a bare-metal build'
(cd "$image" && sha256sum -c --quiet SHA256SUMS)
# An installed server must never need another installation, and it must understand the seed the installer writes.
grep -qxE 'update_offline_ed25519_sha256=[0-9a-f]{64}' "$image/ca.info" ||
    die 'this image cannot update itself: it is older than the update client; build a newer one'
grep -qxF 'storage_seed=yes' "$image/ca.info" || die 'this image would refuse the storage settings of the installer; build a newer one'
[[ $(grep -cxE 'encryption_profile=(tpm2|no-tpm2-opt-in)|secure_boot_profile=(required|no-secure-boot-opt-in)|ca_mode=(test|prod)' "$image/ca.info") == 3 ]] ||
    die 'the image does not name its keys, encryption and Secure Boot profile'
grep -qxF 'ca_mode=prod' "$image/ca.info" || [[ ${ARCA_INSTALLER_TEST_IMAGE:-} == yes ]] ||
    die 'no release can ever update an image signed with test keys; set ARCA_INSTALLER_TEST_IMAGE=yes to use it for a test'
version=$(sed -n 's/^image_version=//p' "$image/ca.info")
valid_version "$version" || die 'the image has no version'
raw=$image/ArcaOS_$version.raw

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
root=$work/root payload=$work/payload/payload tree=$work/iso/arca
mkdir -p "$root"/{bin,dev,etc,proc,sys,tmp,lib,payload} "$payload" "$tree" "$work/kernel" "$work/iso/EFI/BOOT"

# The installer opens the ESP by its offset; the first MiB, which it writes last, must hold only the partition table.
sfdisk --json "$raw" | jq -e '.partitiontable | select(.label == "gpt" and .sectorsize == 512) | .partitions[0] |
    select(.type == "C12A7328-F81F-11D2-BA4B-00A0C93EC93B" and .start >= 2048) | .start * 512' >"$payload/esp.offset" ||
    die 'the image does not start with a boot partition'
node=$os2/mkosi.extra/usr/lib/arca-os2/node.json
# The lines that Arca's token reader knows, each at most once; no value can hold a token by mistake.
token_hash='test("\\Ascope=(viewer|doctor|operator|admin)\nsha256=[0-9a-f]{64}\n((tools=[a-z0-9_,]+|services=[a-z0-9,/-]+|" +
    "tenant=[a-z2-7]{8}|expires=[0-9T:-]{19}Z|by=[a-z0-9-]{1,64})\n)*\\z") and
    (split("\n") | map(split("=")[0]) | length == (unique | length))'
if [[ ${ARCA_INSTALLER_SEED:-} ]]; then
    seed=$(realpath -e "$ARCA_INSTALLER_SEED")
    while read -r entry; do
        [[ $entry == node.json || $entry =~ ^tokens/[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?/[a-z0-9][a-z0-9-]{0,63}\.hash$ ]] ||
            die "unexpected file in the seed folder: $entry"
        [[ $entry == node.json ]] ||
            jq -Rse "$token_hash" "$seed/$entry" >/dev/null ||
            die "not a token hash: $entry"
    done < <(cd "$seed" && find . -mindepth 1 ! -type d -printf '%P\n')
    [[ ! -e $seed/node.json ]] || node=$seed/node.json
    [[ ! -d $seed/tokens ]] || cp -R "$seed/tokens" "$payload/tokens"
fi
jq -se 'length == 1 and (.[0] | type == "object")' "$node" >/dev/null || die 'node.json is not one JSON object'
# The installer has no jq and only fills in the names. Without a link a new node shows no pairing code.
link='.link = (.link // {}) + {name: "@ARCA_SERVER@"}'
jq "$link | if .fleet then .fleet.enabled = false else . end" "$node" >"$payload/node.json" &&
    jq "$link | .fleet = (.fleet // {}) + {enabled: true, clusterId: \"@ARCA_CLUSTER@\"}" "$node" >"$payload/node-cluster.json" ||
    die 'link and fleet in node.json must be JSON objects'

dpkg-deb -x "$kernel" "$work/kernel"
vmlinuz=("$work"/kernel/boot/vmlinuz-*)
[[ ${#vmlinuz[@]} == 1 && -f ${vmlinuz[0]} ]] || die 'the kernel package must hold one kernel'
release=${vmlinuz[0]##*/vmlinuz-}
cp "${vmlinuz[0]}" "$tree/vmlinuz"
modules=$work/kernel/lib/modules/$release
[[ -d $modules ]] || modules=$work/kernel/usr/lib/modules/$release
mkdir -p "$root/lib/modules/$release"
cp -a "$modules/." "$root/lib/modules/$release/"
rm -f "$root/lib/modules/$release"/{build,source}
depmod -b "$root" "$release"

install -m0755 "$os2/installer/init" "$root/init"
install -m0755 "$os2/installer/lease" "$root/bin/lease"
printf '%s\n' "$version" >"$root/payload/version"
grep -E '^(ca_mode|encryption_profile|secure_boot_profile)=' "$image/ca.info" >"$root/payload/image.info"
cp "$(command -v busybox)" "$root/bin/busybox"
for applet in $("$root/bin/busybox" --list); do
    [[ $applet == busybox ]] || ln -s busybox "$root/bin/$applet"
done
# Real wipefs, because the busybox tools miss ZFS, DRBD, Ceph and whole-drive LVM.
for tool in zstd efibootmgr wipefs; do
    rm -f "$root/bin/$tool"
    cp "$(command -v "$tool")" "$root/bin/$tool"
done
for binary in busybox zstd efibootmgr wipefs; do
    while read -r library; do
        mkdir -p "$root$(dirname "$library")"
        cp -Lu "$library" "$root$library"
    done < <(ldd "$root/bin/$binary" 2>/dev/null | grep -o '/[^ ]*')
done
for applet in arping blkdiscard blockdev cmp cpio losetup modprobe ping sha256sum udhcpc wget xargs; do
    [[ -L $root/bin/$applet ]] || die "this busybox has no $applet"
done
pack() { (cd "$1" && find . -print0 | LC_ALL=C sort -z | cpio --null -o --quiet -H newc -R 0:0); }
zstd -q -T0 -10 -o "$payload/image.zst" "$raw"
(cd "$payload" && sha256sum image.zst >image.zst.sha256)
sha256sum "$raw" | cut -d' ' -f1 >"$payload/raw.sha256"
stat -c %s "$raw" >"$payload/raw.bytes"
cp "$os2/installer/grub.cfg" "$tree/grub.cfg"
if [[ $net ]]; then
    mkdir -p "$(dirname "$iso")"
    pack "$work/payload" >"$iso.image"
    sha256sum <"$iso.image" | cut -d' ' -f1 >"$root/image.sha256"
    sed -i 's| /arca/payload$||' "$tree/grub.cfg"
else
    pack "$work/payload" >"$tree/payload"
fi
pack "$root" | zstd -q -T0 -10 >"$tree/initrd"

if [[ $net ]]; then
    mkdir -p "$work/efi/arca"
    cp "$tree/vmlinuz" "$tree/initrd" "$work/efi/arca/"
    sed 's| /arca/| (memdisk)/arca/|g' "$tree/grub.cfg" >"$work/efi/arca/grub.cfg"
    tar -C "$work/efi" --format=ustar --owner=0 --group=0 -cf "$work/efi.tar" arca
    # A memory disk alone does not tell GRUB where its menu is after a network start.
    printf 'set root=memdisk\nset prefix=(memdisk)/arca\nnormal (memdisk)/arca/grub.cfg\n' >"$work/efi.cfg"
    grub-mkimage -O x86_64-efi -o "$iso.efi" -p '(memdisk)/arca' -c "$work/efi.cfg" -m "$work/efi.tar" \
        memdisk tar normal linux configfile serial terminal terminfo all_video efi_gop efi_uga gfxterm font test echo minicmd reboot halt
fi

printf '%s\n' "$version" >"$tree/installer-$version"
printf 'search --no-floppy --set=root --file /arca/installer-%s\nconfigfile /arca/grub.cfg\n' "$version" >"$work/early.cfg"
loader=$work/iso/EFI/BOOT/BOOTX64.EFI
grub-mkstandalone -O x86_64-efi -o "$loader" \
    --modules='part_gpt part_msdos fat iso9660 search search_fs_file normal linux configfile serial terminal all_video' \
    "boot/grub/grub.cfg=$work/early.cfg"
efi=$tree/efi.img
sectors=$((($(stat -c %s "$loader") / 1048576 + 4) * 2048))
truncate -s $((sectors * 512)) "$efi"
mformat -i "$efi" -T "$sectors" -h 16 -s 32 ::
mmd -i "$efi" ::/EFI ::/EFI/BOOT
mcopy -i "$efi" "$loader" ::/EFI/BOOT/

mkdir -p "$(dirname "$iso")"
genisoimage -quiet -iso-level 3 -R -J -V ARCA_INSTALL -e arca/efi.img -no-emul-boot -o "$iso" "$work/iso"
# The same file also starts from USB: an MBR in the unused system area points firmware at the EFI image.
start=$(isoinfo -R -l -i "$iso" | sed -n 's/^.*\[ *\([0-9]*\) [0-9]*\] *efi\.img *$/\1/p')
[[ $start =~ ^[1-9][0-9]*$ ]] || die 'cannot find the EFI image in the ISO'
printf 'label: dos\nstart=%s, size=%s, type=ef, bootable\n' $((start * 4)) "$sectors" | sfdisk --quiet --no-reread --wipe never "$iso"
cmp <(tail -c +$((start * 2048 + 1)) "$iso" | head -c $((sectors * 512))) "$efi" || die 'the USB partition misses the EFI image'
for file in "$iso" ${net:+"$iso.efi"}; do
    (cd "$(dirname "$file")" && sha256sum "$(basename "$file")" >"$(basename "$file").sha256")
done
printf '%s: Arca OS %s\n' "$iso" "$version"
