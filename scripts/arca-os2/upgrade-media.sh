#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Makes rescue media that bring an installed Arca OS 2 to a release and keep its data.
# RELEASE_DIR is what release-assets.sh wrote for one version, or the same files downloaded from its release page.
# It writes arca-upgrade.iso, for a USB stick or a virtual CD, with the whole release on it. With a release= setting that
# file stays small, for a slow virtual CD: the machine fetches the release from that address. Then it also writes the
# release to serve there, and arca-upgrade.efi for firmware that starts from an address itself.
set -euo pipefail
umask 022

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/arca-os2/common.sh
source "$here/common.sh"
[[ $# -ge 3 ]] || die "usage: $0 RELEASE_DIR testing|stable NEW_DIR [SETTING=VALUE ...]"
release=$(realpath -e "$1") channel=$2 out=$(realpath -m "$3")
export PYTHONDONTWRITEBYTECODE=1
shift 3
[[ ! -e $out ]] || die 'use a new output directory'
for tool in cpio genisoimage isoinfo jq mcopy mformat mmd python3 sfdisk xxd zstd; do
    command -v "$tool" >/dev/null || die "missing tool $tool"
done

meta=$release/update.json
[[ -s $meta && $(stat -c %s "$meta.sig") == 64 ]] || die 'the release has no signed update.json'
jq -e --arg channel "$channel" '.channels | index($channel) != null' "$meta" >/dev/null || die "the release is not in $channel"
version=$(jq -er .version "$meta")
valid_version "$version" || die 'the release has no valid version'

net='' settings="version=$version
channel=$channel
digest=$(sha256sum "$meta" | cut -d' ' -f1)"
ip='[0-9]{1,3}(\.[0-9]{1,3}){3}|[0-9a-f:]+'
for setting in "$@"; do
    case ${setting%%=*} in
        start) pattern='ask|auto|check' ;;
        disk) pattern='/dev/disk/by-(id|path)/[A-Za-z0-9][A-Za-z0-9:._+-]*' ;;
        retry | network | testkeys) pattern='yes|no' ;;
        finish) pattern='reboot|poweroff' ;;
        release) pattern="http://([0-9.]+|\[[0-9a-f:]+\])(:[0-9]+)?/[A-Za-z0-9._/+-]+" net=yes ;;
        address) pattern="($ip)/[0-9]{1,3}" ;;
        gateway) pattern=$ip ;;
        card) pattern='[0-9a-f]{2}(:[0-9a-f]{2}){5}' ;;
        *) die "unknown setting ${setting%%=*}" ;;
    esac
    [[ $setting == *=* && ${setting#*=} =~ ^($pattern)$ ]] || die "not a valid setting: $setting"
    settings+=$'\n'$setting
done
for name in address gateway; do
    [[ $settings != *$'\n'"$name="* || ( $settings == *$'\n'address=* && $settings == *$'\n'gateway=* && $settings == *$'\n'card=* ) ]] ||
        die 'address, gateway and card belong together'
done

mkdir -p "$out"
work=$(mktemp -d "$out/.work.XXXXXX")
# Media that were not finished must not lie around.
trap 'rm -rf -- "$work"; [[ $done ]] || rm -rf -- "$out"' EXIT
done=''
stream=$out/ArcaOS_$version.release
{
    cat "$meta.sig"
    printf '%08x' "$(stat -c %s "$meta")" | xxd -r -p
    cat "$meta"
} >"$stream"
boot=''
while read -r sha type file; do
    printf '%s  %s\n' "$sha" "$release/${file##*/}" | sha256sum -c --quiet - || die "${file##*/} is damaged"
    cat "$release/${file##*/}" >>"$stream"
    [[ $type != update-efi ]] || boot=$release/${file##*/}
done < <(jq -r '.files[] | select(.component == "os" and (.type | startswith("update-"))) | "\(.sha256) \(.type) \(.filename)"' "$meta")
[[ -n $boot ]] || die 'the release has no boot image'

gzip -dc "$boot" >"$work/boot.efi"
if [[ $(python3 "$here/uki-ca-mode.py" "$work/boot.efi") != prod ]]; then
    [[ $settings == *$'\n'testkeys=yes* ]] ||
        die 'this release is signed with test keys, which anybody may have: add testkeys=yes only for a test machine'
    printf '%s\n' 'THIS RELEASE IS SIGNED WITH TEST KEYS. These media do not belong on a machine that matters.'
fi
printf '%s\n' "$settings" >"$work/arca-upgrade.cred"

iso=$out/arca-upgrade.iso tree=$work/tree/arca-upgrade efi=$work/tree/arca-upgrade/efi.img
mkdir -p "$tree"
[[ $net ]] || mv "$stream" "$tree/"
sectors=$((($(stat -c %s "$work/boot.efi") / 1048576 + 8) * 2048))
truncate -s $((sectors * 512)) "$efi"
mformat -i "$efi" -F -T "$sectors" -h 16 -s 32 ::
mmd -i "$efi" ::/EFI ::/EFI/BOOT ::/EFI/BOOT/BOOTX64.EFI.extra.d
mcopy -i "$efi" "$work/boot.efi" ::/EFI/BOOT/BOOTX64.EFI
mcopy -i "$efi" "$work/arca-upgrade.cred" ::/EFI/BOOT/BOOTX64.EFI.extra.d/
# The catalog cannot hold the size of a large EFI image. A size of one sector makes firmware read as far as it needs.
genisoimage -quiet -iso-level 3 -R -J -V ARCA_UPGRADE -e arca-upgrade/efi.img -no-emul-boot -boot-load-size 1 -o "$iso" "$work/tree"
# The same file also starts from USB: an MBR in the unused system area points firmware at the EFI image.
start=$(isoinfo -R -l -i "$iso" | sed -n 's/^.*\[ *\([0-9]*\) [0-9]*\] *efi\.img *$/\1/p')
[[ $start =~ ^[1-9][0-9]*$ ]] || die 'cannot find the EFI image in the ISO'
printf 'label: dos\nstart=%s, size=%s, type=ef, bootable\n' $((start * 4)) "$sectors" | sfdisk --quiet --no-reread --wipe never "$iso"
cmp <(tail -c +$((start * 2048 + 1)) "$iso" | head -c $((sectors * 512))) "$efi" || die 'the USB partition misses the EFI image'
[[ $net ]] || done=yes
printf '%s\n' "$iso: write it to a USB stick, or give it to the server as a virtual CD."
[[ $net ]] || exit 0

# An address has no folder beside the boot image, so the settings go into it.
mkdir -p "$work/initrd/.extra/credentials"
cp "$work/arca-upgrade.cred" "$work/initrd/.extra/credentials/"
(cd "$work/initrd" && find .extra | LC_ALL=C sort | cpio --quiet -o -H newc -R 0:0) >"$work/settings.cpio"
python3 "$here/uki-settings.py" "$work/boot.efi" "$work/settings.cpio" "$out/arca-upgrade.efi"
done=yes
printf '%s\n' "$stream: serve it at the address in release=." "$out/arca-upgrade.efi: for a start by UEFI HTTP from its own address."
if jq -e '.origin | endswith("/required")' "$meta" >/dev/null; then
    printf '%s\n' 'This release is for Secure Boot, and the settings broke the signature of arca-upgrade.efi. Sign it again:' \
        "  sbsign --key KEY --cert CERT --output $out/arca-upgrade.efi $out/arca-upgrade.efi" \
        'Without the key, use the ISO: it keeps the signed boot image as it is.'
fi
