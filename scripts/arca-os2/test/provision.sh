#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Only a provisioning run that verifiably created the data volumes may open the first-boot seed window.
set -euo pipefail

repo=$(cd "$(dirname "$0")/../../.." && pwd)
lib=$repo/os2/initrd-tree/usr/lib/arca-os2
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
stub=$tmp/stub
mkdir -p "$stub" "$tmp/lib" "$tmp/sys/firmware/efi/efivars" "$tmp/dev/disk/by-partuuid"
uuid=0f0e0d0c-0b0a-4908-8706-050403020100
usr_uuid=11111111-2222-3333-4444-555555555555
hash=${usr_uuid//-/}0123456789abcdef0123456789abcdef
parttype=8484680c-9521-48c6-9c11-b0720656f69e
esp_type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B
loader=$tmp/sys/firmware/efi/efivars/LoaderDevicePartUUID-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f
printf 'esp\n' >"$tmp/esp-label"
printf '%s\n' "$esp_type" >"$tmp/esp-type"
loader_fixture() {
    python3 - "$loader" "$uuid" "$1" <<'PY'
from pathlib import Path
import sys

uuid = sys.argv[2].upper().encode("utf-16-le")
payload = {
    "terminated": uuid + b"\0\0",
    "unterminated": uuid,
    "embedded-nul": uuid[:8] + b"\0\0" + uuid[8:],
    "trailing-garbage": uuid + b"x\0",
    "odd-length": uuid + b"\0",
    "non-ascii": uuid[:1] + b"\x01" + uuid[2:],
}[sys.argv[3]]
Path(sys.argv[1]).write_bytes(b"\x06\0\0\0" + payload)
PY
}
loader_fixture terminated
# Device nodes are plain files here, so block-device tests become existence tests.
sed -e "s|/sys/firmware|$tmp/sys/firmware|g; s|/run/|$tmp/run/|g; s|/usr/lib/arca-os2/|$tmp/lib/|g" \
    -e "s|/dev/disk/by-partuuid|$tmp/dev/disk/by-partuuid|g; s|/proc/cmdline|$tmp/cmdline|" \
    -e 's/\[ -b /[ -e /g' "$lib/provision" >"$tmp/provision"
sed -e "s|/dev/|$tmp/dev/|g" -e 's/\[ -c /[ -f /g; s/>"\$terminal"/>>"$terminal"/' "$lib/boot-message" >"$tmp/boot-message"
touch "$tmp/cmdline" "$tmp/dev/tty0" "$tmp/dev/console"
ln -s "$tmp/part1" "$tmp/dev/disk/by-partuuid/$uuid"
ln -s "$tmp/part2" "$tmp/dev/disk/by-partuuid/$usr_uuid"
printf '%s\n' '#!/bin/sh' 'echo "required true"' >"$tmp/lib/secure-boot-mode"
printf '%s\n' '#!/bin/sh' 'echo "tpm2 true"' >"$tmp/lib/security-mode"
cat >"$stub/lsblk" <<EOF
#!/bin/sh
case "\$*" in
    '-dnpo PKNAME $tmp/dev/disk/by-partuuid/$uuid' | '-dnpo PKNAME $tmp/part2' | '-dnpo PKNAME $tmp/part5') echo "$tmp/disk" ;;
    '-ndro PARTN $tmp/dev/disk/by-partuuid/$uuid' | '-ndro PARTN $tmp/part1') echo 1 ;;
    '-ndro PARTLABEL $tmp/dev/disk/by-partuuid/$uuid' | '-ndro PARTLABEL $tmp/part1') cat "$tmp/esp-label" ;;
    '-ndro PARTTYPE $tmp/dev/disk/by-partuuid/$uuid' | '-ndro PARTTYPE $tmp/part1') cat "$tmp/esp-type" ;;
    '-lnpo NAME,TYPE,PARTUUID') cat "$tmp/inventory" ;;
    '-dnro PARTN,PARTLABEL,PARTTYPE $tmp/part2' | '-dnro PARTN,PARTLABEL,PARTTYPE $tmp/part5') cat "$tmp/slot" ;;
    '-dnro PARTUUID $tmp/part1') echo '$uuid' ;;
    '-ndo PARTLABEL $tmp/part8') echo root ;;
    -nrpo*) [ ! -e "$tmp/lsblk-fails" ] || exit 32; cat "$tmp/layout" ;;
    *) exit 1 ;;
esac
EOF
# systemd-repart creates partitions 5 to 10 unless told to fail.
cat >"$stub/systemd-repart" <<EOF
#!/bin/sh
echo repart >>"$tmp/calls"
umask >"$tmp/repart-umask"
[ "\$SYSTEMD_REPART_MKFS_OPTIONS_XFS" = '-K -m reflink=1,crc=1' ] || exit 1
if [ -e "$tmp/repart-fails" ]; then echo 'SENSITIVE_MARKER_9999' >&2; exit 13; fi
for n in 5 6 7 8 9 10; do echo "$tmp/part\$n \$n" >>"$tmp/layout"; : >"$tmp/part\$n"; done
EOF
# Model a failed read even when the fixture runs with privileged filesystem access.
cat >"$stub/od" <<EOF
#!/bin/sh
[ ! -e "$tmp/loader-read-fails" ] || exit 1
exec "$(command -v od)" "\$@"
EOF
printf '%s\n' '#!/bin/sh' 'exit 0' >"$stub/udevadm"
printf '%s\n' '#!/bin/sh' "test ! -e \"$tmp/unmounted-efivars\"" >"$stub/findmnt"
cat >"$stub/mount" <<EOF
#!/bin/sh
echo "mount \$*" >>"$tmp/mounts"
[ ! -e "$tmp/efivars-mount-fails" ] || exit 1
rm -f "$tmp/unmounted-efivars"
EOF
printf '%s\n' '#!/bin/sh' "echo \"modprobe \$*\" >>\"$tmp/mounts\"" >"$stub/modprobe"
printf '%s\n' '#!/bin/sh' 'exit 1' >"$stub/cryptsetup"
chmod +x "$stub"/* "$tmp/lib"/*
: >"$tmp/disk"

# Layout lines, then whether the window opened and repart ran.
run() {
    local n
    rm -rf "$tmp/run" "$tmp/calls" "$tmp"/part* "$tmp/lsblk-fails" "$tmp/repart-fails" "$tmp/mounts"
    mkdir -p "$tmp/run/systemd"
    : >"$tmp/dev/tty0"
    : >"$tmp/dev/console"
    : >"$tmp/part1"
    echo key >"$tmp/run/systemd/tpm2-pcr-public-key.pem"
    printf '%s \n' "$tmp/disk" >"$tmp/layout"
    for n in "$@"; do
        echo "$tmp/part$n $n" >>"$tmp/layout"
        : >"$tmp/part$n"
    done
}
# Every case here ends in a failure: the stubs cannot unlock a volume.
provision() {
    if PATH="$stub:$PATH" bash "$tmp/provision" >"$tmp/stdout" 2>"$tmp/log"; then
        printf '%s\n' 'provision unexpectedly succeeded' >&2
        exit 1
    fi
}
closed() {
    [[ ! -e $tmp/run/arca-os2/first-boot ]] || { printf 'first-boot window opened: %s\n' "$1" >&2; exit 1; }
}

# A fresh seed disk is provisioned and opens the window; unlocking then fails on the stub.
printf 'no-tpm2-opt-in\n' >"$tmp/lib/encryption-profile"
run 1 2 3 4
provision
[[ -e $tmp/run/arca-os2/first-boot && $(cat "$tmp/calls") == repart ]]
[[ $(cat "$tmp/repart-umask") == 0022 ]]
grep -Fxq 'profile=no-tpm2-opt-in' "$tmp/run/arca-os2/posture"
grep -Fxq 'tpm2_present=true' "$tmp/run/arca-os2/posture"
rm "$tmp/lib/encryption-profile"
# A failed listing, an unexpected layout or a failed provisioning keeps the window closed.
run 1 2 3 4
touch "$tmp/lsblk-fails"
provision
grep -Fq 'cannot list the boot disk partitions' "$tmp/log"
closed 'failed lsblk'
[[ ! -e $tmp/calls ]]
for layout in '' '1' '1 2 3' '1 2 3 4 5 6 7' '1 2 3 4 10' '1 2 3 4 5 6 7 8 9'; do
    # shellcheck disable=SC2086
    run $layout
    provision
    grep -Fq 'unexpected boot disk layout' "$tmp/log"
    closed "layout '$layout'"
    [[ ! -e $tmp/calls ]]
done
run 1 2 3 4
touch "$tmp/repart-fails"
provision
closed 'failed repart'
grep -Fxq 'SENSITIVE_MARKER_9999' "$tmp/log"
for output in "$tmp/dev/tty0" "$tmp/dev/console"; do
    grep -Fxq 'arca-os2-provision: systemd-repart failed (exit 13); check boot journal' "$output"
    if grep -Fq 'SENSITIVE_MARKER_9999' "$output"; then exit 1; fi
done
# An existing disk is never repartitioned and never reopens the window.
for layout in '1 2 3 4 5 6 7 8 9 10' '1 2 3 4 5 6 7 8 9 10 11'; do
    # shellcheck disable=SC2086
    run $layout
    provision
    grep -Fq 'not encrypted' "$tmp/log"
    closed "layout '$layout'"
    [[ ! -e $tmp/calls ]]
done

mv "$loader" "$loader.fixture"
run 1 2 3 4
provision
for output in "$tmp/log" "$tmp/dev/tty0" "$tmp/dev/console"; do
    grep -Fxq 'arca-os2-provision: no UEFI boot disk' "$output"
done
closed 'missing loader UUID and usrhash'
[[ ! -e $tmp/calls ]]
printf 'usrhash=%s\n' "$hash" >"$tmp/cmdline"
printf '%s part %s\n' "$tmp/part2" "$usr_uuid" >"$tmp/inventory"
printf '2 usr-a %s\n' "$parttype" >"$tmp/slot"

# An unavailable EFI variable store must prevent fallback even with a valid usrhash.
run 1 2 3 4
touch "$tmp/unmounted-efivars" "$tmp/efivars-mount-fails"
provision
grep -Fxq 'modprobe efivarfs' "$tmp/mounts"
grep -Fxq "mount -t efivarfs efivarfs $tmp/sys/firmware/efi/efivars" "$tmp/mounts"
for output in "$tmp/log" "$tmp/dev/tty0" "$tmp/dev/console"; do
    grep -Fx 'arca-os2-provision: EFI variable store unavailable' "$output" >/dev/null || {
        printf 'missing EFI variable store error in %s\n' "${output##*/}" >&2
        exit 1
    }
done
closed 'unavailable EFI variable store'
[[ ! -e $tmp/calls && ! -e $tmp/run/udev/rules.d/99-arca-os2-esp.rules ]]
rm "$tmp/unmounted-efivars" "$tmp/efivars-mount-fails"

# The loader UUID is authoritative when readable, even when usrhash is present.
cp "$loader.fixture" "$loader"
run 1 2 3 4
touch "$tmp/unmounted-efivars"
provision
grep -Fxq 'modprobe efivarfs' "$tmp/mounts"
grep -Fxq "mount -t efivarfs efivarfs $tmp/sys/firmware/efi/efivars" "$tmp/mounts"
[[ -e $tmp/run/arca-os2/first-boot ]]
if grep -Fq 'resolved boot disk from signed UKI usrhash' "$tmp/log"; then exit 1; fi
loader_fixture unterminated
run 1 2 3 4
provision
[[ -e $tmp/run/arca-os2/first-boot ]]
if grep -Fq 'resolved boot disk from signed UKI usrhash' "$tmp/log"; then exit 1; fi

refuses() {
    run 1 2 3 4
    provision
    grep -Fxq "arca-os2-provision: $1" "$tmp/log"
    closed "$1"
    [[ ! -e $tmp/calls && ! -e $tmp/run/udev/rules.d/99-arca-os2-esp.rules ]]
}
for bad_loader in embedded-nul trailing-garbage odd-length non-ascii; do
    loader_fixture "$bad_loader"
    refuses 'invalid ESP identity'
    if grep -Fq 'resolved boot disk from signed UKI usrhash' "$tmp/log"; then exit 1; fi
done
loader_fixture terminated
chmod 000 "$loader"
touch "$tmp/loader-read-fails"
refuses 'invalid ESP identity'
if grep -Fq 'resolved boot disk from signed UKI usrhash' "$tmp/log"; then exit 1; fi
chmod 644 "$loader"
rm "$tmp/loader-read-fails"

# Both discovery paths reject the wrong GPT type and any variation of the label.
for identity in loader fallback; do
    if [[ $identity == fallback ]]; then rm "$loader"; fi
    printf '0fc63daf-8483-4772-8e79-3d69d8477de4\n' >"$tmp/esp-type"
    refuses 'unexpected ESP partition'
    printf '%s\n' "$esp_type" >"$tmp/esp-type"
    for label in 'esp extra' ' esp' 'esp '; do
        printf '%s\n' "$label" >"$tmp/esp-label"
        refuses 'unexpected ESP partition'
    done
    printf 'esp\n' >"$tmp/esp-label"
done

warn='Arca OS 2: LoaderDevicePartUUID absent; resolved boot disk from signed UKI usrhash'
for slot in '2 usr-a' '2 ArcaOS_202601010001' '5 usr-b' '5 ArcaOS_202601010002'; do
    n=${slot%% *}
    run 1 2 3 4 5 6 7 8 9 10
    printf '%s %s\n' "$slot" "$parttype" >"$tmp/slot"
    printf '%s part %s\n' "$tmp/part$n" "$usr_uuid" >"$tmp/inventory"
    ln -sfn "$tmp/part$n" "$tmp/dev/disk/by-partuuid/$usr_uuid"
    provision
    for output in "$tmp/log" "$tmp/dev/tty0" "$tmp/dev/console"; do
        grep -Fxq "$warn" "$output"
    done
    grep -Fq "ID_PART_ENTRY_UUID}==\"$uuid\"" "$tmp/run/udev/rules.d/99-arca-os2-esp.rules"
    grep -Fxq "$tmp/disk" "$tmp/run/arca-os2/disk"
    closed 'fallback on a provisioned disk'
    [[ ! -e $tmp/calls ]]
done

run 1 2 3 4
printf '2 usr-a %s\n' "$parttype" >"$tmp/slot"
printf '%s part %s\n' "$tmp/part2" "$usr_uuid" >"$tmp/inventory"
ln -sfn "$tmp/part2" "$tmp/dev/disk/by-partuuid/$usr_uuid"
provision
[[ -e $tmp/run/arca-os2/first-boot && $(cat "$tmp/calls") == repart ]]

printf '%s part %s\n' "$tmp/other/part2" "$usr_uuid" >>"$tmp/inventory"
refuses 'multiple block partitions match UKI usrhash'
: >"$tmp/inventory"
refuses 'no block partition matches UKI usrhash'
printf '%s part %s\n' "$tmp/part2" "$usr_uuid" >"$tmp/inventory"
printf '2 usr-a %s\n' "$uuid" >"$tmp/slot"
refuses 'unexpected /usr partition for UKI usrhash'
printf '2 usr-b %s\n' "$parttype" >"$tmp/slot"
refuses 'unexpected /usr partition for UKI usrhash'
printf '2 usr-a %s\n' "$parttype" >"$tmp/slot"
printf 'wrong-label\n' >"$tmp/esp-label"
refuses 'unexpected ESP partition'
printf 'esp\n' >"$tmp/esp-label"
printf 'usrhash=%s usrhash=%s\n' "$hash" "$hash" >"$tmp/cmdline"
refuses 'no UEFI boot disk'
printf 'usrhash=%s usrhash=\n' "$hash" >"$tmp/cmdline"
refuses 'no UEFI boot disk'

printf '%s\n' 'Provisioning gate tests passed'
