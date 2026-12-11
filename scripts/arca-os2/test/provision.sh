#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Only a provisioning run that verifiably created the data volumes may open the first-boot seed window.
set -euo pipefail

repo=$(cd "$(dirname "$0")/../../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
stub=$tmp/stub
mkdir -p "$stub" "$tmp/lib" "$tmp/sys/firmware/efi/efivars"
uuid=0f0e0d0c-0b0a-4908-8706-050403020100
python3 - "$tmp/sys/firmware/efi/efivars/LoaderDevicePartUUID-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f" "$uuid" <<'PY'
import sys
open(sys.argv[1], "wb").write(b"\x06\0\0\0" + sys.argv[2].upper().encode("utf-16-le") + b"\0\0")
PY
# Device nodes are plain files here, so block-device tests become existence tests.
sed -e "s|/sys/firmware|$tmp/sys/firmware|; s|/run/|$tmp/run/|g; s|/usr/lib/arca-os2/|$tmp/lib/|g" \
    -e 's/\[ -b /[ -e /g' "$repo/os2/initrd-tree/usr/lib/arca-os2/provision" >"$tmp/provision"
printf '%s\n' '#!/bin/sh' 'echo "required true"' >"$tmp/lib/secure-boot-mode"
printf '%s\n' '#!/bin/sh' 'echo "tpm2 true"' >"$tmp/lib/security-mode"
cat >"$stub/lsblk" <<EOF
#!/bin/sh
case "\$*" in
    '-ndo PKNAME /dev/disk/by-partuuid/$uuid') echo ../$tmp/disk ;;
    '-ndo PARTN,PARTLABEL /dev/disk/by-partuuid/$uuid') echo '1 esp' ;;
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
[ ! -e "$tmp/repart-fails" ] || exit 1
for n in 5 6 7 8 9 10; do echo "$tmp/part\$n \$n" >>"$tmp/layout"; : >"$tmp/part\$n"; done
EOF
printf '%s\n' '#!/bin/sh' 'exit 0' >"$stub/udevadm"
printf '%s\n' '#!/bin/sh' 'exit 1' >"$stub/cryptsetup"
chmod +x "$stub"/* "$tmp/lib"/*
: >"$tmp/disk"

# Layout lines, then whether the window opened and repart ran.
run() {
    rm -rf "$tmp/run" "$tmp/calls" "$tmp"/part* "$tmp/lsblk-fails" "$tmp/repart-fails"
    mkdir -p "$tmp/run/systemd"
    echo key >"$tmp/run/systemd/tpm2-pcr-public-key.pem"
    printf '%s \n' "$tmp/disk" >"$tmp/layout"
    for n in "$@"; do
        echo "$tmp/part$n $n" >>"$tmp/layout"
        : >"$tmp/part$n"
    done
}
# Every case here ends in a failure: the stubs cannot unlock a volume.
provision() {
    if PATH="$stub:$PATH" sh "$tmp/provision" >"$tmp/log" 2>&1; then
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
# An existing disk is never repartitioned and never reopens the window.
for layout in '1 2 3 4 5 6 7 8 9 10' '1 2 3 4 5 6 7 8 9 10 11'; do
    # shellcheck disable=SC2086
    run $layout
    provision
    grep -Fq 'not encrypted' "$tmp/log"
    closed "layout '$layout'"
    [[ ! -e $tmp/calls ]]
done
printf '%s\n' 'Provisioning gate tests passed'
