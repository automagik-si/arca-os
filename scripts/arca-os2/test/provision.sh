#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Only a provisioning run that verifiably created the data volumes may open the first-boot seed window.
set -euo pipefail

repo=$(cd "$(dirname "$0")/../../.." && pwd)
lib=$repo/os2/initrd-tree/usr/lib/arca-os2
tmp=$(readlink -f "$(mktemp -d)")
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
    -e "s|/dev/disk/by-|$tmp/dev/disk/by-|g; s|/dev/mapper/arca-install|$tmp/dev/mapper/arca-install|g; s|/proc/cmdline|$tmp/cmdline|" \
    -e 's/\[ -b /[ -e /g; s|/usr/lib/systemd/systemd-cryptsetup|systemd-cryptsetup|' "$lib/provision" >"$tmp/provision"
sed -e "s|/dev/|$tmp/dev/|g" -e 's/\[ -c /[ -f /g; s/>"\$terminal"/>>"$terminal"/' "$lib/boot-message" >"$tmp/boot-message"
sed "s|/dev/disk/by-|$tmp/dev/disk/by-|g" "$lib/drives" >"$tmp/drives"
touch "$tmp/dev/tty0" "$tmp/dev/console"
printf 'usrhash=%s\n' "$hash" >"$tmp/cmdline"
ln -s "$tmp/part1" "$tmp/dev/disk/by-partuuid/$uuid"
ln -s "$tmp/part2" "$tmp/dev/disk/by-partuuid/$usr_uuid"
printf '%s\n' '#!/bin/sh' 'echo "required true"' >"$tmp/lib/secure-boot-mode"
printf '%s\n' '#!/bin/sh' 'echo "tpm2 true"' >"$tmp/lib/security-mode"
cat >"$stub/lsblk" <<EOF
#!/bin/sh
if [ -e "$tmp/lsblk-refuses" ] && [ "\$*" = "\$(cat "$tmp/lsblk-refuses")" ]; then exit 32; fi
# The loader can name partition 1 of the disk of another loader.
if [ "\$(readlink "$tmp/dev/disk/by-partuuid/$uuid")" = "$tmp/front1" ]; then
    case "\$*" in
        "-dnpo PKNAME "*/$uuid) echo "$tmp/front"; exit ;;
        "-ndro PARTN "*/$uuid) cut -d' ' -f1 "$tmp/front"; exit ;;
        "-ndro PARTLABEL "*/$uuid) cut -d' ' -f2 "$tmp/front"; exit ;;
    esac
fi
case "\$*" in
    '-dnpo PKNAME $tmp/dev/disk/by-partuuid/$uuid')
        echo "$tmp/disk"
        # A disk that appears now takes over the shared link.
        [ ! -e "$tmp/link-moves" ] || ln -sfn "$tmp/target1" "$tmp/dev/disk/by-partuuid/$uuid" ;;
    '-dnpo PKNAME $tmp/part2' | '-dnpo PKNAME $tmp/part5') echo "$tmp/disk" ;;
    '-ndro PARTN $tmp/dev/disk/by-partuuid/$uuid' | '-ndro PARTN $tmp/part1') echo 1 ;;
    '-ndro PARTLABEL $tmp/dev/disk/by-partuuid/$uuid' | '-ndro PARTLABEL $tmp/part1') cat "$tmp/esp-label" ;;
    '-ndro PARTTYPE $tmp/dev/disk/by-partuuid/$uuid' | '-ndro PARTTYPE $tmp/part1') cat "$tmp/esp-type" ;;
    '-lnpo NAME,TYPE,PARTUUID') cat "$tmp/inventory" ;;
    '-dnro PARTN,PARTLABEL,PARTTYPE $tmp/part2' | '-dnro PARTN,PARTLABEL,PARTTYPE $tmp/part5') cat "$tmp/slot" ;;
    '-dnro PARTUUID $tmp/part1') echo '$uuid' ;;
    '-nro PARTUUID $tmp/disk') printf '\n%s\n' '$uuid' '$usr_uuid' ;;
    '-nro PARTUUID $tmp/front') printf '\n%s\n' '$uuid' ;;
    '-ndo PARTLABEL $tmp/part8') echo root ;;
    '-dnro TRAN $tmp/disk') cat "$tmp/transport" ;;
    '-lnpo NAME,PARTUUID') cat "$tmp/uuids" ;;
    '-dnpo NAME,TYPE,RM,TRAN') cat "$tmp/disks" ;;
    '-dnro TYPE $tmp/target') cat "$tmp/target-type" ;;
    '-dnro LOG-SEC $tmp/disk') echo 512 ;;
    '-dnro LOG-SEC $tmp/target') cat "$tmp/target-sector" ;;
    '-bnro TYPE,START,SIZE $tmp/disk')
        printf '%s\n' 'disk  8388608' "part \$(cat "$tmp/first-start") 1048576" 'part 6144 1048576' 'part 4096 1048576' ;;
    '-bdnro SIZE $tmp/target') cat "$tmp/target-size" ;;
    '-bdnro SIZE $tmp/disk') cat "$tmp/disk-size" ;;
    '-ndo PARTLABEL $tmp/part9') [ ! -e "$tmp/older" ] || echo arca-state ;;
    '-ndo PARTLABEL $tmp/part10') [ ! -e "$tmp/older" ] || echo arca-engine ;;
    '-dno SIZE,MODEL $tmp/target') echo '1T Fixture' ;;
    '-bdnro START,SIZE $tmp/part1') echo '2048 1048576' ;;
    '-dnrpo NAME,TYPE,SERIAL') cat "$tmp/serials" ;;
    '-nrpo NAME,TYPE,MOUNTPOINTS $tmp/target') cat "$tmp/target-users" ;;
    '-nrpo NAME $tmp/target') echo "$tmp/target" ;;
    -nrpo*) [ ! -e "$tmp/lsblk-fails" ] || exit 32; cat "$tmp/layout" ;;
    *) exit 1 ;;
esac
EOF
cp -r "$repo/os2/repart.d" "$tmp/lib/repart.d"
cp -r "$repo/os2/repart.d" "$tmp/lib/repart-no-tpm2.d"
cp -r "$repo/os2/no-tpm2.d/." "$tmp/lib/repart-no-tpm2.d/"
# systemd-repart creates the partitions from 5 on that its definitions hold, unless told to fail or to change the last one.
cat >"$stub/systemd-repart" <<EOF
#!/bin/sh
echo repart >>"$tmp/calls"
umask >"$tmp/repart-umask"
[ "\$SYSTEMD_REPART_MKFS_OPTIONS_XFS" = '-K -m reflink=1,crc=1' ] || exit 1
[ "\$(stat -c %s "$tmp/run/arca-os2/blank")" = 1048576 ] || exit 1
case " \$* " in *' --root=/ --seed=random '*) ;; *) exit 1 ;; esac
if [ -e "$tmp/repart-fails" ]; then echo 'SENSITIVE_MARKER_9999' >&2; exit 13; fi
definitions=\$(printf '%s\n' "\$@" | sed -n 's/^--definitions=//p')
cp -r "\$definitions" "$tmp/definitions"
last=\$(ls -d "\$definitions"/*.conf | wc -l)
[ ! -e "$tmp/repart-last" ] || last=\$(cat "$tmp/repart-last")
for n in \$(seq 5 "\$last"); do echo "$tmp/part\$n \$n" >>"$tmp/layout"; : >"$tmp/part\$n"; done
# The pool partition keeps the old bytes of a drive without TRIM.
if [ "\$last" -ge 11 ]; then
    truncate -s 24M "$tmp/part11"
    for mib in 2 6 16 20 23; do printf old | dd of="$tmp/part11" bs=1M seek=\$mib conv=notrunc status=none; done
fi
EOF
# Model a failed read even when the fixture runs with privileged filesystem access.
cat >"$stub/od" <<EOF
#!/bin/sh
[ ! -e "$tmp/loader-read-fails" ] || exit 1
exec "$(command -v od)" "\$@"
EOF
# A slow target appears while it is waited for; only settling publishes its partitions.
cat >"$stub/udevadm" <<EOF
#!/bin/sh
case "\$*" in
    'wait '*fixture-target)
        [ ! -e "$tmp/late-target" ] || ln -sfn "$tmp/target" "$tmp/dev/disk/by-id/fixture-target"
        [ -e "$tmp/dev/disk/by-id/fixture-target" ] || exit 1
        touch "$tmp/waited" ;;
    'settle '*)
        if [ -e "$tmp/late-partuuids" ] && [ -e "$tmp/waited" ]; then cat "$tmp/late-partuuids" >>"$tmp/uuids"; fi
        if [ -e "$tmp/late-disks" ]; then cat "$tmp/late-disks" >>"$tmp/disks"; fi ;;
esac
EOF
printf '%s\n' '#!/bin/sh' "test ! -e \"$tmp/unmounted-efivars\"" >"$stub/findmnt"
cat >"$stub/mount" <<EOF
#!/bin/sh
echo "mount \$*" >>"$tmp/mounts"
case "\$*" in
    *esp-probe)
        [ ! -e "$tmp/esp-mount-fails" ] || exit 1
        # Only the USB ESP and its copy hold the marker, whatever the shared link points to.
        for source; do case "\$source" in "$tmp"/*esp-probe) ;; "$tmp"/*) source=\$(readlink -f "\$source"); break ;; esac; done
        case "\$source" in
            "$tmp/part1" | "$tmp/dev/mapper/arca-install-esp")
                [ ! -e "$tmp/marker" ] || cp "$tmp/marker" "$tmp/run/arca-os2/esp-probe/arca-installer"
                [ ! -e "$tmp/storage.conf" ] ||
                    { mkdir "$tmp/run/arca-os2/esp-probe/arca-seed" && cp "$tmp/storage.conf" "$tmp/run/arca-os2/esp-probe/arca-seed/"; } ;;
        esac
        exit 0
        ;;
esac
[ ! -e "$tmp/efivars-mount-fails" ] || exit 1
rm -f "$tmp/unmounted-efivars"
EOF
# Record whether the marker survived on the filesystem being released.
cat >"$stub/umount" <<EOF
#!/bin/sh
if [ -e "\$1/arca-installer" ]; then echo marked; else echo clean; fi >>"$tmp/umounts"
rm -rf "\$1/arca-installer" "\$1/arca-seed"
EOF
# The operator unplugs the USB disk once told to, or during the countdown.
cat >"$stub/sleep" <<EOF
#!/bin/sh
if [ -e "$tmp/unplug-early" ] || grep -q 'Unplug the USB disk to restart' "$tmp/dev/console"; then rm -f "$tmp/disk"; fi
EOF
# notify-limit holds how many extensions succeed before a busy manager stops answering.
cat >"$stub/systemd-notify" <<EOF
#!/bin/sh
echo "\$*" >>"$tmp/notify"
[ ! -e "$tmp/notify-limit" ] || [ "\$(wc -l <"$tmp/notify")" -le "\$(cat "$tmp/notify-limit")" ]
EOF
printf '%s\n' '#!/bin/sh' "echo \"\$*\" >>\"$tmp/systemctl\"" >"$stub/systemctl"
cat >"$stub/blockdev" <<EOF
#!/bin/sh
case "\$1 \$2" in "--getsize64 $tmp/target") cat "$tmp/target-size" ;; "--getsize64 $tmp/part11") stat -c %s "$tmp/part11" ;; "--getsz $tmp/part"*) echo 2048 ;; esac
EOF
printf '%s\n' '#!/bin/sh' "cat \"$tmp/target-signature\"" >"$stub/wipefs"
printf '%s\n' '#!/bin/sh' "echo \"modprobe \$*\" >>\"$tmp/mounts\"" >"$stub/modprobe"
# Only a disk with sealed volumes, which already have their recovery keys, is LUKS, or a pool partition with a data offset.
cat >"$stub/cryptsetup" <<EOF
#!/bin/sh
case "\$*" in
    "isLuks $tmp/part11") [ -e "$tmp/pool-offset" ] ;;
    "luksDump $tmp/part11") printf 'Data segments:\\n  0: crypt\\n\\toffset: %s\\n' "\$(cat "$tmp/pool-offset")" ;;
    *) [ -e "$tmp/sealed" ] || exit 1; echo '{"type": "systemd-recovery"}' ;;
esac
EOF
printf '%s\n' '#!/bin/sh' "[ \"\$1\" = attach ] && echo \"\$2 \$3\" >>\"$tmp/opened\"" >"$stub/systemd-cryptsetup"
cat >"$stub/dmsetup" <<EOF
#!/bin/sh
echo "\$*" >>"$tmp/dmsetup"
mkdir -p "$tmp/dev/mapper"
case "\$1" in create) : >"$tmp/dev/mapper/\$2" ;; remove) rm "$tmp/dev/mapper/arca-install-esp" ;; esac
EOF
# Reads of the target can fail, and any one of the writes can fail, lose power or end early without an error.
cat >"$stub/dd" <<EOF
#!/bin/sh
case " \$* " in
    *" if=$tmp/target "*)
        if [ -e "$tmp/unreadable" ]; then case " \$* " in *" \$(cat "$tmp/unreadable") "*) echo 'dd: Input/output error' >&2; exit 1 ;; esac; fi ;;
    *" of=$tmp/target "*)
        echo write >>"$tmp/writes"
        if [ -e "$tmp/stop-at" ] && [ "\$(wc -l <"$tmp/writes")" = "\$(cut -d' ' -f1 "$tmp/stop-at")" ]; then
            if grep -q short "$tmp/stop-at"; then exec $(command -v dd) "\$@" if=/dev/null; fi
            if grep -q power "$tmp/stop-at"; then
                python3 -IS "$repo/scripts/arca-os2/test/signal-own.py" KILL "$tmp/provision" "\$(cat "$tmp/run/pid")"
            fi
            exit 1
        fi ;;
esac
exec $(command -v dd) "\$@"
EOF
chmod +x "$stub"/* "$tmp/lib"/*
: >"$tmp/disk"

# Layout lines, then whether the window opened and repart ran.
run() {
    local n
    rm -rf "$tmp/run" "$tmp/calls" "$tmp"/part* "$tmp/lsblk-fails" "$tmp/repart-fails" "$tmp/mounts" "$tmp/definitions"
    mkdir -p "$tmp/run/systemd"
    : >"$tmp/dev/tty0"
    : >"$tmp/dev/console"
    : >"$tmp/part1"
    echo key >"$tmp/run/systemd/tpm2-pcr-public-key.pem"
    echo 2000000000000 >"$tmp/disk-size"
    printf '%s \n' "$tmp/disk" >"$tmp/layout"
    for n in "$@"; do
        echo "$tmp/part$n $n" >>"$tmp/layout"
        : >"$tmp/part$n"
    done
}
# Every case ends in a failure, because the stubs cannot unlock a volume; only a disk of an older image boots here.
provision() {
    # shellcheck disable=SC2016
    if PATH="$stub:$PATH" bash -c 'echo $$ >"$1/run/pid"; exec bash "$1/provision"' _ "$tmp" >"$tmp/stdout" 2>"$tmp/log"; then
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
# What the drive held before must not look like data in the new pool partition.
[[ $(tr -d '\0' <"$tmp/part11" | wc -c) == 0 ]]
grep -Fxq 'profile=no-tpm2-opt-in' "$tmp/run/arca-os2/posture"
grep -Fxq 'tpm2_present=true' "$tmp/run/arca-os2/posture"
# With encryption the LUKS header and the first MiB of the data, which marks an unused pool, must stay. Here the data
# starts at 5.5 MiB.
run 1 2 3 4
echo '5767168 [bytes]' >"$tmp/pool-offset"
provision
[[ -e $tmp/run/arca-os2/first-boot && $(head -c 7M "$tmp/part11" | tr -d '\0') == oldold ]]
[[ $(tail -c 17M "$tmp/part11" | tr -d '\0' | wc -c) == 0 ]]
run 1 2 3 4
echo 'unknown' >"$tmp/pool-offset"
provision
grep -Fq 'could not clear the storage pool partition' "$tmp/log"
closed 'unknown data offset'
rm "$tmp/pool-offset" "$tmp/lib/encryption-profile"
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

# A disk made by an older image has partitions 1 to 10, with VMs on the last, and no pool. The new image opens its volumes
# and leaves every partition as it is, whatever the size of the disk and even if a storage.conf asks for a pool.
older_disk() {
    run 1 2 3 4 5 6 7 8 9 10
    echo "$1" >"$tmp/disk-size"
    for n in 1 2 3 4 5 6 7 8 9 10; do echo "content of $n" >"$tmp/part$n"; done
    before=$(sha256sum "$tmp"/{disk,layout,part*})
    PATH="$stub:$PATH" bash "$tmp/provision" >"$tmp/stdout" 2>"$tmp/log" || { cat "$tmp/log" >&2; exit 1; }
    [[ $(sha256sum "$tmp"/{disk,layout,part*}) == "$before" && ! -e $tmp/calls ]] ||
        { printf 'a disk of %s bytes from an older image was changed\n' "$1" >&2; exit 1; }
    closed 'a disk made by an older image'
    [[ $(grep '^volume_' "$tmp/run/arca-os2/posture" | xargs) == "volume_root=$2 volume_arca-state=$2 volume_arca-engine=$2" ]]
}
touch "$tmp/older"
for conf in '' system-pool=yes; do
    [[ -z $conf ]] || echo "$conf" >"$tmp/storage.conf"
    for bytes in 960197124096 3840755982336; do
        touch "$tmp/sealed"
        older_disk "$bytes" luks2-tpm2
        [[ $(cat "$tmp/opened") == "root $tmp/part8"$'\n'"arca-state $tmp/part9"$'\n'"arca-engine $tmp/part10" ]]
        rm "$tmp/sealed" "$tmp/opened"
        printf 'no-tpm2-opt-in\n' >"$tmp/lib/encryption-profile"
        printf '%s\n' '#!/bin/sh' 'echo "no-tpm2-opt-in false"' >"$tmp/lib/security-mode"
        older_disk "$bytes" none-opt-in
        rm "$tmp/lib/encryption-profile" "$tmp/dmsetup"
        printf '%s\n' '#!/bin/sh' 'echo "tpm2 true"' >"$tmp/lib/security-mode"
    done
done
rm "$tmp/older" "$tmp/storage.conf" "$tmp/dev/mapper"/*

# Below 2 TB only system-pool=yes brings a pool; otherwise the engine takes its space and nothing else changes.
layout_for() {
    run 1 2 3 4
    echo "$1" >"$tmp/disk-size"
    if [[ $# -gt 1 ]]; then printf '%b' "$2" >"$tmp/storage.conf"; fi
    provision
    rm -f "$tmp/storage.conf"
}
for variant in repart.d repart-no-tpm2.d; do
    if [[ $variant == repart-no-tpm2.d ]]; then
        printf 'no-tpm2-opt-in\n' >"$tmp/lib/encryption-profile"
        printf '%s\n' '#!/bin/sh' 'echo "no-tpm2-opt-in false"' >"$tmp/lib/security-mode"
    fi
    while read -r bytes conf; do
        layout_for "$bytes" ${conf:+"$conf"}
        [[ -e $tmp/run/arca-os2/first-boot ]]
        diff -r "$tmp/lib/$variant" "$tmp/definitions"
    done <<'CASES'
2000000000000
3840755982336 data=SERIAL0001\nerase=SERIAL0001\n
1920383410176 system-pool=yes\n
960197124096 # small\ndata=SERIAL0001\nsystem-pool=yes\nerase=SERIAL0001\n
CASES
    while read -r bytes conf; do
        layout_for "$bytes" ${conf:+"$conf"}
        [[ -e $tmp/run/arca-os2/first-boot ]]
        [[ $(cat "$tmp/definitions/50-arca-engine.conf.d/90-no-pool.conf") == $'[Partition]\nSizeMaxBytes=2T' ]]
        rm "$tmp/definitions/50-arca-engine.conf.d/90-no-pool.conf"
        rmdir --ignore-fail-on-non-empty "$tmp/definitions/50-arca-engine.conf.d"
        [[ $(diff -r "$tmp/lib/$variant" "$tmp/definitions" | sed 's/^Only in [^ ]*: //' | xargs) == \
            "60-arca-pool0.conf$([[ $variant == repart.d ]] || echo ' 60-arca-pool0.conf.d')" ]]
    done <<'CASES'
1999999999999
1920383410176 data=SERIAL0001\nerase=SERIAL0001\n
CASES
done
rm "$tmp/lib/encryption-profile"
printf '%s\n' '#!/bin/sh' 'echo "tpm2 true"' >"$tmp/lib/security-mode"
# The layout is permanent, so a file that the seed would reject later stops the boot before anything is written.
while IFS='|' read -r conf reason; do
    layout_for 3840755982336 "$conf"
    grep -Fq "arca-os2-provision: invalid storage.conf: $reason" "$tmp/log"
    closed "storage.conf '$conf'"
    [[ ! -e $tmp/calls ]]
done <<CASES
|data= must name a drive
system-pool=no\n|unknown key or malformed line
system-pool=yes\r\n|unknown key or malformed line
system-pool=yes\nsystem-pool=yes\n|repeated key
system-pool=yes\nerase=SERIAL0001\n|data= must name a drive
system-pool=yes\ndata=nvme1n1\n|data= must name a drive
system-pool=yes\n#$(printf '%1100s' '' | tr ' ' x)\n|not a KEY=VALUE file
CASES
run 1 2 3 4
echo "-bdnro SIZE $tmp/disk" >"$tmp/lsblk-refuses"
provision
rm "$tmp/lsblk-refuses"
grep -Fxq 'arca-os2-provision: cannot read the boot disk size' "$tmp/log"
closed 'unknown disk size'
[[ ! -e $tmp/calls ]]
# The window opens only for the layout that was asked for.
while read -r bytes last; do
    echo "$last" >"$tmp/repart-last"
    layout_for "$bytes"
    grep -Fxq 'arca-os2-provision: provisioning did not create the data volumes' "$tmp/log"
    closed "$last partitions on $bytes bytes"
done <<'CASES'
1920383410176 11
1920383410176 9
3840755982336 10
CASES
rm "$tmp/repart-last"

mv "$loader" "$loader.fixture"
: >"$tmp/cmdline"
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

other='Arca OS 2: LoaderDevicePartUUID names another disk; resolved boot disk from signed UKI usrhash'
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

# A loader before systemd-boot can leave the name of its own disk there, which may be gone by now or an Arca OS 2 disk too.
for front in '1 EFI' '2 esp' '1 esp' gone; do
    ln -sfn "$tmp/front1" "$tmp/dev/disk/by-partuuid/$uuid"
    printf '%s\n' "$front" >"$tmp/front"
    : >"$tmp/front1"
    if [[ $front == gone ]]; then rm "$tmp/front1"; fi
    run 1 2 3 4 5 6 7 8 9 10
    provision
    grep -Fxq "$other" "$tmp/log"
    grep -Fxq "$tmp/disk" "$tmp/run/arca-os2/disk"
    [[ ! -e $tmp/calls ]]
done
ln -sfn "$tmp/part1" "$tmp/dev/disk/by-partuuid/$uuid"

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

# The USB installer writes only to a target that passes every check, and never touches it otherwise.
printf 'usrhash=%s\n' "$hash" >"$tmp/cmdline"
cp "$loader.fixture" "$loader"
rm -r "$tmp/lib/repart.d"
mkdir -p "$tmp/lib/repart.d/50-engine.conf.d" "$tmp/dev/disk/by-id" "$tmp/pristine"
printf '[Partition]\nSizeMinBytes=1M\n' >"$tmp/lib/repart.d/00-esp.conf"
printf '[Partition]\nSizeMinBytes=200G\n' >"$tmp/lib/repart.d/50-engine.conf"
printf '[Partition]\nSizeMinBytes=4M\n' >"$tmp/lib/repart.d/50-engine.conf.d/10-size.conf"
echo 11 >"$tmp/repart-last"
truncate -s 8M "$tmp/pristine/disk"
printf 'label: gpt\n2048,2048\n4096,2048\n6144,2048\n' | sfdisk -q "$tmp/pristine/disk"
printf 'payload' | dd of="$tmp/pristine/disk" bs=1 seek=$((8192 * 512 - 7)) conv=notrunc status=none
by_id=$tmp/dev/disk/by-id/fixture-target
by_path=$tmp/dev/disk/by-path/pci-0000:3b:00.0-nvme-1
mkdir -p "${by_path%/*}"
size=67108864
installer() {
    run 1 2 3 4
    rm -f "$tmp"/{umounts,notify,notify-limit,systemctl,unplug-early,esp-mount-fails,target,dmsetup,writes,stop-at,unreadable} \
        "$tmp"/{lsblk-refuses,link-moves,late-target,late-partuuids,late-disks,waited}
    cp "$tmp/pristine/disk" "$tmp/disk"
    truncate -s "$size" "$tmp/target"
    : >"$tmp/target1"
    ln -sfn "$tmp/target" "$by_id"
    ln -sfn "$tmp/target" "$by_path"
    ln -sfn "$tmp/part1" "$tmp/dev/disk/by-partuuid/$uuid"
    : >"$tmp/marker"
    echo usb >"$tmp/transport"
    echo disk >"$tmp/target-type"
    echo 512 >"$tmp/target-sector"
    echo "$size" >"$tmp/target-size"
    echo 2048 >"$tmp/first-start"
    printf '%s\n' "$tmp/disk " "$tmp/part1 $uuid" "$tmp/target " >"$tmp/uuids"
    printf '%s\n' "$tmp/disk disk 0 usb" "$tmp/target disk 0 nvme" "$tmp/stick disk 0 usb" "$tmp/card disk 1 " "$tmp/loop loop 0 " >"$tmp/disks"
    printf '%s\n' "$tmp/disk disk SEED0001" "$tmp/target disk TARGET.01" "$tmp/other disk OTHER0001" >"$tmp/serials"
    printf '%s disk \n' "$tmp/target" >"$tmp/target-users"
    : >"$tmp/target-signature"
}
set_marker() { tr ' ' '\n' <<<"$1" >"$tmp/marker"; }
put() { printf 'data' | dd of="$tmp/target" bs=1 seek="$1" conv=notrunc status=none; }
mark() { printf 'arca-os2 copy in progress' | dd of="$tmp/target" conv=notrunc status=none; }
target_holds_data() { printf 'label: gpt\n2048,2048\n' | sfdisk -q "$tmp/target"; }
installs() {
    provision
    cmp -n $((8192 * 512)) "$tmp/pristine/disk" "$tmp/target" || { cat "$tmp/log" >&2; exit 1; }
    [[ $(stat -c %s "$tmp/target") == "$size" ]]
    # The marker is read from the USB ESP, then removed from the installed one.
    [[ $(xargs <"$tmp/umounts") == 'marked clean' ]]
    grep -Fxq "create arca-install-esp --table 0 2048 linear $tmp/target 2048" "$tmp/dmsetup"
    [[ ! -e $tmp/dev/mapper/arca-install-esp ]]
    grep -Fxq -- '--no-block reboot' "$tmp/systemctl"
    grep -Fq EXTEND_TIMEOUT_USEC= "$tmp/notify"
    closed 'installer'
    [[ ! -e $tmp/calls ]]
}
leaves_target() {
    local before
    before=$(sha256sum <"$tmp/target")
    provision
    grep -Fq -- "arca-os2-provision: $1" "$tmp/log" || { printf 'expected: %s\n' "$1" >&2; cat "$tmp/log" >&2; exit 1; }
    [[ $(sha256sum <"$tmp/target") == "$before" ]] || { printf 'installer wrote the target: %s\n' "$1" >&2; exit 1; }
    closed "$1"
    [[ ! -e $tmp/calls ]]
}
installer
installs
# Only zeros that were really read count as blank: no signature, or no answer, is not proof.
for offset in 1048576 $((size - 4)); do
    installer
    put "$offset"
    leaves_target "internal disk $tmp/target is not blank"
done
for offset in 0 $((size - 16777216)); do
    installer
    echo "skip=$offset" >"$tmp/unreadable"
    leaves_target "internal disk $tmp/target is not blank"
done
installer
target_holds_data
leaves_target "internal disk $tmp/target is not blank"
# A leftover mark does not cover data that was written around it.
installer
mkswap -q "$tmp/target"
mark
leaves_target "internal disk $tmp/target is not blank"
# Nor does it help when either end of the disk cannot be read.
for offset in 0 $((size - 16777216)); do
    installer
    mark
    echo "skip=$offset" >"$tmp/unreadable"
    leaves_target "internal disk $tmp/target is not blank"
done
installer
echo "target=$by_id" >"$tmp/marker"
echo count=1 >"$tmp/unreadable"
leaves_target "cannot read installer target $tmp/target"
installer
target_holds_data
printf '# chosen by hand\r\ntarget=%s\r\nerase=TARGET.01\r\n' "$by_id" >"$tmp/marker"
installs
for bad_marker in "target=$tmp/target" 'target=' "Target=$by_id" /dev/sda; do
    installer
    printf '%s\n' "$bad_marker" >"$tmp/marker"
    leaves_target 'installer marker needs target='
done
for bad_marker in "target=$by_id/../fixture-target" "target=$by_id"$'\n'"target=$by_id"; do
    installer
    printf '%s\n' "$bad_marker" >"$tmp/marker"
    leaves_target 'invalid installer marker'
done
installer
echo nvme >"$tmp/transport"
leaves_target 'installer marker found on a disk that is not USB'
installer
printf '%s\n' "$tmp/target1 ${uuid^^}" >>"$tmp/uuids"
leaves_target 'another disk already holds Arca OS 2'
# An installed disk may turn up only while the named target is waited for.
installer
echo "target=$by_id" >"$tmp/marker"
rm "$by_id"
touch "$tmp/late-target"
echo "$tmp/target1 $uuid" >"$tmp/late-partuuids"
leaves_target 'another disk already holds Arca OS 2'
installer
echo "target=$by_id" >"$tmp/marker"
rm "$by_id"
touch "$tmp/late-target"
installs
installer
echo "target=$by_id" >"$tmp/marker"
rm "$by_id"
leaves_target "installer target $by_id not found"
# The target's own table counts even when udev has not reported it.
installer
printf 'label: gpt\nstart=2048, size=2048, uuid=%s\n' "$uuid" | sfdisk -q "$tmp/target"
echo "target=$by_id" >"$tmp/marker"
leaves_target "installer target $tmp/target already holds Arca OS 2"
# The marker is read from the USB disk itself, even if another disk takes over the shared link.
installer
touch "$tmp/link-moves"
printf '%s\n' "$tmp/target1 $uuid" >>"$tmp/uuids"
leaves_target 'another disk already holds Arca OS 2'
# A second internal disk counts even when its controller reports no transport, or when it is slow.
installer
printf '%s\n' "$tmp/raid disk 0 " >>"$tmp/disks"
leaves_target 'installer found several internal disks'
installer
printf '%s\n' "$tmp/raid disk 0 " >"$tmp/late-disks"
leaves_target 'installer found several internal disks'
installer
printf '%s\n' "$tmp/disk disk 0 usb" "$tmp/stick disk 0 usb" >"$tmp/disks"
leaves_target 'installer found no internal target disk'
installer
ln -sfn "$tmp/disk" "$by_id"
echo "target=$by_id" >"$tmp/marker"
leaves_target 'invalid installer target'
installer
echo part >"$tmp/target-type"
leaves_target "installer target $tmp/target is not a whole disk"
installer
echo 2047 >"$tmp/first-start"
leaves_target 'unexpected installer partitions'
installer
echo 4096 >"$tmp/target-sector"
leaves_target "installer target $tmp/target has a different sector size"
# 1 MiB, the 4 MiB drop-in that replaces 200 GiB, and 2 MiB for the partition tables.
installer
echo 7340031 >"$tmp/target-size"
leaves_target "installer target $tmp/target is smaller than the 7340032 bytes"
# Every query that fails stops the installer before its first write.
while IFS='|' read -r query message; do
    installer
    echo "$query" >"$tmp/lsblk-refuses"
    leaves_target "$message"
done <<EOF
-dnro TRAN $tmp/disk|cannot read the installer disk transport
-lnpo NAME,PARTUUID|cannot enumerate installer disks
-dnpo NAME,TYPE,RM,TRAN|cannot enumerate installer disks
-dnro TYPE $tmp/target|cannot inspect installer target
-dnro LOG-SEC $tmp/disk|cannot read the installer sector size
-dnro LOG-SEC $tmp/target|cannot read the target sector size
-bnro TYPE,START,SIZE $tmp/disk|cannot read the installer partitions
-bdnro START,SIZE $tmp/part1|cannot read the installer partitions
-bdnro SIZE $tmp/target|cannot read the target size
EOF
installer
touch "$tmp/unplug-early"
leaves_target 'installation cancelled; nothing was written'
installer
echo 0 >"$tmp/notify-limit"
leaves_target 'could not extend the installer time limit; nothing was written'
installer
echo 1 >"$tmp/notify-limit"
installs
installer
touch "$tmp/esp-mount-fails"
leaves_target 'cannot read the ESP to look for an installer marker'
# After a failed write or a power loss the target shows no partitions, and the next boot starts over.
for stop in {2..4}' error' {2..4}' short' {2..4}' power'; do
    installer
    echo "$stop" >"$tmp/stop-at"
    # Bash reports the simulated power loss on its own stderr.
    provision 2>/dev/null
    if [[ $stop == *power ]]; then
        if grep -Fq 'failed to write' "$tmp/log"; then exit 1; fi
    else
        grep -Fq "failed to write Arca OS 2 to $tmp/target; boot the USB disk again to retry" "$tmp/log"
    fi
    [[ $(dd if="$tmp/target" bs=512 count=1 status=none | tr -d '\0') == 'arca-os2 copy in progress' ]]
    if blkid -p -s PTTYPE "$tmp/target"; then exit 1; fi
    rm -f "$tmp"/{stop-at,writes,umounts,dmsetup} "$tmp/dev/mapper/arca-install-esp"
    run 1 2 3 4
    installs
done
[[ $(wc -l <"$tmp/writes") == 4 ]]
installer
echo '1 short' >"$tmp/stop-at"
leaves_target "failed to write Arca OS 2 to $tmp/target"
# A disk that was erased by consent is never picked up without it.
installer
target_holds_data
set_marker "target=$by_id erase=TARGET.01"
echo '2 error' >"$tmp/stop-at"
provision
rm "$tmp"/{stop-at,umounts}
run 1 2 3 4
: >"$tmp/marker"
leaves_target "internal disk $tmp/target is not blank"
rm "$tmp/umounts"
run 1 2 3 4
set_marker "target=$by_id erase=TARGET.01"
installs

# A serial names the target too. It never overwrites anything without erase=, and every check above still applies.
installer
printf '# spare drive\ntarget=TARGET.01\n' >"$tmp/marker"
installs
for named in TARGET.01 "$by_id" "$by_path"; do
    installer
    set_marker "target=$named"
    installs
    installer
    target_holds_data
    set_marker "target=$named erase=TARGET.01"
    installs
    installer
    target_holds_data
    set_marker "target=$named"
    leaves_target "installer target $named: $tmp/target is not blank; add erase="
done
while IFS='|' read -r body reason; do
    installer
    set_marker "$body"
    leaves_target "$reason"
done <<CASES
erase=TARGET.01|installer marker needs target=
target=/dev/nvme0n1|installer marker needs target=
target=nvme0n1|invalid installer marker: target= must name a drive
target=$by_id-part1 erase=TARGET.01|invalid installer marker: target= must name a drive
target=TARGET.01 target=OTHER0001|invalid installer marker: repeated key
target=TARGET.01 force=yes|invalid installer marker: unknown key
target=TARGET.01 system-pool=yes|invalid installer marker: unknown key
target=TARGET.01 erase=TARGET.01 run=2|invalid installer marker: unknown key
target=TARGET.01 erase=OTHER0001|invalid installer marker: erase= must repeat
target=$by_path-part1 erase=TARGET.01|invalid installer marker: target= must name a drive
target=$by_path erase=OTHER0001|erase= names OTHER0001 but the installer target is TARGET.01
target=$by_id erase=OTHER0001|erase= names OTHER0001 but the installer target is TARGET.01
target=TARGETX01|installer target: no drive matches TARGETX01
target=MISSING01|installer target: no drive matches MISSING01
target=SEED0001|invalid installer target $tmp/disk
CASES
installer
echo part >"$tmp/target-type"
echo "target=$by_id" >"$tmp/marker"
leaves_target "installer target $tmp/target is not a whole disk"
installer
set_marker 'target=TARGET.01'
printf '%s disk TARGET.01\n' "$tmp/clone" >>"$tmp/serials"
leaves_target 'installer target: several drives report the serial TARGET.01'
# Consent never covers a disk in use, of another sector size or too small.
for body in 'target=TARGET.01 erase=TARGET.01' "target=$by_path erase=TARGET.01"; do
    installer
    set_marker "$body"
    printf '%s disk \n%s part /mnt\n' "$tmp/target" "$tmp/target1" >"$tmp/target-users"
    leaves_target 'installer target '
    grep -Fq "$tmp/target is in use" "$tmp/log"
    installer
    set_marker "$body"
    echo 4096 >"$tmp/target-sector"
    leaves_target "installer target $tmp/target has a different sector size"
    installer
    set_marker "$body"
    echo 7340031 >"$tmp/target-size"
    leaves_target "installer target $tmp/target is smaller than"
done
installer
set_marker 'target=TARGET.01'
printf 'LVM2_member\n' >"$tmp/target-signature"
leaves_target "installer target TARGET.01: $tmp/target already carries LVM2_member; add erase=TARGET.01"
# DRBD keeps its metadata at the end of the drive, where wipefs reports nothing.
installer
set_marker 'target=TARGET.01'
put $((size - 4096))
leaves_target "installer target TARGET.01: $tmp/target is not blank; add erase=TARGET.01"
# A medium left in place never installs over its own finished work, even with a consent.
for body in 'target=TARGET.01' 'target=TARGET.01 erase=TARGET.01'; do
    installer
    set_marker "$body"
    installs
    run 1 2 3 4
    cp "$tmp/pristine/disk" "$tmp/disk"
    printf '%s\n' "$tmp/target1 $uuid" >>"$tmp/uuids"
    leaves_target 'another disk already holds Arca OS 2'
    installer
    set_marker "$body"
    printf 'label: gpt\nstart=2048, size=2048, uuid=%s\n' "$uuid" | sfdisk -q "$tmp/target"
    leaves_target "installer target $tmp/target already holds Arca OS 2"
done
# An interrupted copy starts over with the same marker; without the consent it was given, it does not.
for body in 'target=TARGET.01' 'target=TARGET.01 erase=TARGET.01'; do
    installer
    set_marker "$body"
    echo '2 error' >"$tmp/stop-at"
    provision
    if blkid -p -s PTTYPE "$tmp/target"; then exit 1; fi
    rm "$tmp"/{stop-at,umounts}
    if [[ $body == *erase=* ]]; then
        run 1 2 3 4
        set_marker 'target=TARGET.01'
        leaves_target "installer target TARGET.01: $tmp/target is not blank; add erase=TARGET.01"
        rm "$tmp/umounts"
        set_marker "$body"
    fi
    run 1 2 3 4
    installs
done
# The installed drive carries no marker, so it provisions itself; one that does carry it is refused.
installer
echo nvme >"$tmp/transport"
rm "$tmp/marker"
provision
[[ $(cat "$tmp/calls") == repart && -e $tmp/run/arca-os2/first-boot ]]
installer
echo nvme >"$tmp/transport"
set_marker 'target=SEED0001'
leaves_target 'installer marker found on a disk that is not USB'

printf '%s\n' 'Provisioning gate tests passed'
