#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Builds the installer around a tiny image, then runs its real initrd in a box where every drive is a plain file.
set -euo pipefail

[[ $(id -u) == 0 ]] || command -v bwrap >/dev/null || { echo 'the installer tests need root or bwrap' >&2; exit 1; }
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
version=202601010001
mib=1048576
box=

fail() { printf 'Installer test: %s\n' "$*" >&2; cat "$tmp/out" "$box/log" >&2 2>/dev/null || true; exit 1; }
script() { cat >"$1"; chmod +x "$1"; }

# Build side: the real build script, with stand-ins for the kernel package and the boot loader tools.
mkdir -p "$tmp/bin" "$tmp/image" "$tmp/seed/tokens/node-a"
script "$tmp/bin/dpkg-deb" <<'SH'
#!/bin/sh
mkdir -p "$3/boot" "$3/lib/modules/1.0"
echo kernel >"$3/boot/vmlinuz-1.0"
SH
script "$tmp/bin/grub-mkimage" <<'SH'
#!/bin/sh
while [ "$1" != -o ]; do shift; done
echo loader >"$2"
SH
cp "$tmp/bin/grub-mkimage" "$tmp/bin/grub-mkstandalone"
for tool in depmod efibootmgr mformat mmd mcopy; do printf '#!/bin/sh\n' | script "$tmp/bin/$tool"; done
script "$tmp/bin/genisoimage" <<'SH'
#!/bin/sh
while [ "$1" != -o ]; do shift; done
cp -R "$3" "$2.tree"
{ head -c 65536 /dev/zero; cat "$3/arca/efi.img"; } >"$2"
SH
printf '#!/bin/sh\necho "[ 32 00] efi.img"\n' | script "$tmp/bin/isoinfo"
# image TABLE: a disk image with that partition table; its size is no whole number of MiB.
image() {
    head -c $((5 * mib + 512)) /dev/urandom >"$tmp/image/ArcaOS_$version.raw"
    printf '%s\n' "$1" | sfdisk --quiet --wipe always "$tmp/image/ArcaOS_$version.raw"
    printf 'profile=bare-metal\nimage_version=%s\n' "$version" >"$tmp/image/ca.info"
    (cd "$tmp/image" && sha256sum ca.info ./*.raw >SHA256SUMS)
}
build() {
    rm -rf "$tmp/iso"
    PATH="$tmp/bin:$PATH" ARCA_INSTALLER_SEED=$tmp/seed "$here/installer-iso.sh" "$tmp/image" "$tmp/image/ca.info" "$tmp/iso/new.iso" "$@" \
        >"$tmp/out" 2>&1
}
refused() {
    if build; then fail "the build accepted: $2"; fi
    grep -Fq -- "$1" "$tmp/out" || fail "the build did not say \"$1\" for: $2"
    [[ ! -e $tmp/iso/new.iso ]] || fail "a refused build left an ISO for: $2"
}

table=$'label: gpt\nstart=2048, size=4096, type=uefi'
hash=$tmp/seed/tokens/node-a/ops.hash
good=$'scope=operator\nsha256='$(printf '%064d' 0)$'\n'
secret=arca_ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopq
printf '%s' "$good" >"$hash"
image $'label: gpt\nfirst-lba: 64\nstart=1024, size=4096, type=uefi'
refused 'the image does not start with a boot partition' 'a boot partition inside the first MiB'
image $'label: gpt\nstart=2048, size=4096, type=linux'
refused 'the image does not start with a boot partition' 'an image without a boot partition'
image "$table"

for bad in "$secret"$'\n' "${good%$'\n'}" "${good}token=$secret"$'\n' "${good}tools=$secret"$'\n' "${good}note=x"$'\n' "${good}by=a"$'\nby=b\n' \
    "${good}"$'\n' "scope=root${good#scope=operator}"; do
    printf '%s' "$bad" >"$hash"
    refused 'not a token hash: tokens/node-a/ops.hash' "$bad"
done
printf '%s' "$good" >"$hash"
for name in token.txt .hidden tokens/ops.hash tokens/node-a/ops.secret tokens/node-a/deep/ops.hash tokens/Node/ops.hash; do
    mkdir -p "$(dirname "$tmp/seed/$name")"
    printf '%s' "$good" >"$tmp/seed/$name"
    refused "unexpected file in the seed folder: $name" "$name"
    rm "$tmp/seed/$name"
done
for bad in '[]' '{} {}' ''; do
    printf '%s' "$bad" >"$tmp/seed/node.json"
    refused 'node.json is not one JSON object' "$bad"
done
for bad in '{"link":"x"}' '{"fleet":["x"]}'; do
    printf '%s' "$bad" >"$tmp/seed/node.json"
    refused 'link and fleet in node.json must be JSON objects' "$bad"
done

printf '%stools=service_list,arca_status\nservices=web,abcdefgh/api\ntenant=abcdefgh\nexpires=2027-01-01T00:00:00Z\nby=parent-1\n' "$good" >"$hash"
echo '{"stateDir":"/s","link":{"name":"old","port":7000},"fleet":{"enabled":true,"clusterId":"old","tags":{"room":"a"}}}' >"$tmp/seed/node.json"
# Stand-ins for everything that reaches hardware. Functions, because the busybox shell prefers its own applets to files.
cat >"$tmp/stand-ins" <<'SH'
ip() { :; }
ping() { :; }
arping() { :; }
udhcpc() { :; }
sync() { :; }
# The report never ends by itself.
sleep() { [ "$1" != 3600 ] || exit 0; }
blkdiscard() { echo "blkdiscard $*" >>/log; }
blockdev() { echo "blockdev $*" >>/log; }
reboot() { echo "reboot $*" >>/log; }
wget() { echo "wget $6" >>/log; cp /served "$5"; }
efibootmgr() { if [ $# -gt 0 ]; then echo "efibootmgr $*" >>/log; else echo 'Boot0003* Arca OS'; fi; }
losetup() { if [ "$*" = -f ]; then echo /dev/loop0; else echo "losetup $*" >>/log; fi; }
table() { echo "partition table bytes $(command dd if=/dev/nvme0n1 bs=1M count=1 2>/dev/null | tr -d '\000' | wc -c)"; }
mount() {
    echo "mount $*, $(table)" >>/log
    [ ! -e /broken-esp ] || return 1
    mkdir -p /esp/EFI/BOOT
    echo loader >/esp/EFI/BOOT/BOOTX64.EFI
}
umount() {
    [ -d /esp/arca-seed ] || return 1
    echo "umount $*, $(table)" >>/log
    mv /esp/arca-seed /seed
}
# Writes that match /lost disappear, with the exit status in /lost.status.
dd() {
    case "$*" in *"$(cat /lost)"*) return "$(cat /lost.status)" ;; esac
    command dd "$@"
}
SH
# unpack KIND: the initrd of the last build, ready to run.
unpack() {
    local root=$tmp/$1
    mkdir "$root"
    zstd -dcq "$tmp/iso/new.iso.tree/arca/initrd" | (cd "$root" && cpio -id --quiet)
    [[ ! -e $tmp/iso/new.iso.tree/arca/payload ]] || (cd "$root" && cpio -id --quiet) <"$tmp/iso/new.iso.tree/arca/payload"
    mv "$root/init" "$root/installer"
    printf '#!/bin/sh\necho RESTARTED\n' | script "$root/init"
    cp "$tmp/stand-ins" "$root/stand-ins"
    echo none >"$root/lost"
    mkdir -p "$root/proc/sys/vm" "$root/sys/block" "$root/sys/firmware/efi/efivars" "$root/sys/class/dmi/id" "$root/sys/class/net/eth0/device"
    echo quiet >"$root/proc/cmdline"
    echo test >"$root/sys/class/dmi/id/sys_vendor"
    cp "$root/sys/class/dmi/id/sys_vendor" "$root/sys/class/dmi/id/product_name"
    cp "$root/sys/class/dmi/id/sys_vendor" "$root/sys/class/dmi/id/product_serial"
    echo 1 | tee "$root/sys/class/net/eth0/type" >"$root/sys/class/net/eth0/carrier"
    echo 02:00:00:00:00:01 >"$root/sys/class/net/eth0/address"
    truncate -s 16M "$root/dev/zero"
}
build || fail 'the build refused a good seed'
unpack usb
build net || fail 'the network build failed'
unpack net
cp "$tmp/iso/new.iso.image" "$tmp/net/served"

# Installer side. server KIND: a new machine without drives.
server() {
    box=$tmp/box
    rm -rf "$box"
    cp -a "$tmp/$1" "$box"
    : >"$box/log"
}
# drive NAME GIB SERIAL [BUS]: a blank drive.
drive() {
    local dir=$box/sys/devices/${4:-pci0}/$1
    mkdir -p "$dir/device" "$dir/queue"
    ln -s "../devices/${4:-pci0}/$1" "$box/sys/block/$1"
    echo $(($2 * 2097152)) >"$dir/size"
    echo 0 | tee "$dir/removable" >"$dir/ro"
    echo 512 >"$dir/queue/logical_block_size"
    echo "$3" >"$dir/device/serial"
    truncate -s "$2G" "$box/dev/$1"
}
# part DRIVE NODE NUMBER NAME
part() {
    mkdir "$box/sys/block/$1/$2"
    echo "$3" >"$box/sys/block/$1/$2/partition"
    printf 'DEVTYPE=partition\nPARTNAME=%s\n' "$4" >"$box/sys/block/$1/$2/uevent"
    truncate -s 1M "$box/dev/$2"
}
# put DRIVE OFFSET: bytes that no tool knows; a negative offset counts from the end.
put() {
    local at=$2
    [[ $at != -* ]] || at=$(($(stat -c %s "$box/dev/$1") + at))
    printf 'old data' | dd of="$box/dev/$1" bs=1 seek="$at" conv=notrunc status=none
}
# A volume on the whole drive, without partitions.
lvm() {
    python3 - "$box/dev/$1" <<'PY'
import struct, sys, zlib
body = struct.pack("<I8s32s", 32, b"LVM2 001", b"a" * 32).ljust(492, b"\0")
label = struct.pack("<8sQI", b"LABELONE", 1, ~zlib.crc32(body, ~0xF597A6CF & 0xFFFFFFFF) & 0xFFFFFFFF) + body
with open(sys.argv[1], "r+b") as drive:
    drive.seek(512)
    drive.write(label)
PY
}
# run ANSWER...: one pass of the installer; any write to a drive moves its date.
run() {
    touch -d @0 "$box"/dev/*
    local jail=(bwrap --unshare-all --die-with-parent --bind "$box" /)
    [[ $(id -u) != 0 ]] || jail=(unshare --pid --fork --net chroot "$box")
    printf '%s\n' "$@" | timeout 600 "${jail[@]}" /bin/sh -c '. /stand-ins; . /installer' sh again >"$tmp/out" 2>&1 || true
}
says() { grep -Fq -- "$1" "$tmp/out" || fail "missing \"$1\""; }
silent() { if grep -Fq -- "$1" "$tmp/out"; then fail "unexpected \"$1\""; fi; }
logged() { grep -Fxq -- "$1" "$box/log" || fail "missing step \"$1\""; }
untouched() { for name; do [[ $(stat -c %Y "$box/dev/$name") == 0 ]] || fail "$name was written"; done; }
stopped() { says "STOPPED: $1"; says RESTARTED; silent INSTALLED; }
seed_is() { [[ $(cat "$box/seed/$1") == "$2" ]] || fail "wrong $1: $(cat "$box/seed/$1")"; }
used_bytes() { dd if="$box/dev/$1" iflag=skip_bytes,count_bytes skip="$2" count="$3" bs=1M status=none | tr -d '\000' | wc -c; }
cleared() {
    [[ $(used_bytes "$1" 0 $((16 * mib))) == 0 && $(used_bytes "$1" $(($(stat -c %s "$box/dev/$1") - 16 * mib)) $((16 * mib))) == 0 ]] ||
        fail "$1 still has data at its ends"
}
installed() {
    says "INSTALLED: Arca OS $version on $1."
    logged 'reboot -f'
    cmp -n "$(stat -c %s "$tmp/image/ArcaOS_$version.raw")" "$box/dev/$1" "$tmp/image/ArcaOS_$version.raw" || fail "$1 does not hold the image"
}
answers=(node-a '' dhcp 1)

# The report names what is on each fixed drive and never offers a USB, removable, read-only or empty one.
server usb
echo arca.report=1 >"$box/proc/cmdline"
drive nvme0n1 1 BLANK1
drive nvme1n1 1 LVM1
lvm nvme1n1
drive nvme2n1 1 TAIL1
put nvme2n1 -4096
drive nvme3n1 1 HEAD1
put nvme3n1 9000
drive nvme4n1 1 GONE1
rm "$box/dev/nvme4n1"
drive nvme5n1 1 PART1
part nvme5n1 nvme5n1p1 1 data
drive nvme6n1 1 ARCA1
part nvme6n1 nvme6n1p2 2 "ArcaOS_$version"
drive nvme7n1 1 POOL1
part nvme7n1 nvme7n1p1 1 arca-pool1
drive sda 1 SATA1
drive sdb 1 USB1 pci0/usb1/1-1
drive sdc 1 REMOVABLE1
echo 1 >"$box/sys/block/sdc/removable"
drive sdd 1 READONLY1
echo 1 >"$box/sys/block/sdd/ro"
drive sde 1 EMPTY1
echo 0 >"$box/sys/block/sde/size"
drive nvme0c0n1 1 PATH1
drive loop0 1 LOOP1
run
says 'REPORT DONE. No drive was written.'
expected='serial BLANK1  blank
serial LVM1  HAS DATA: 0 partition(s), LVM2_member
serial TAIL1  HAS DATA: 0 partition(s), unknown content
serial HEAD1  HAS DATA: 0 partition(s), unknown content
serial GONE1  HAS DATA: 0 partition(s), unreadable
serial PART1  HAS DATA: 1 partition(s), unknown content
serial ARCA1  HOLDS ARCA OS
serial POOL1  HOLDS AN ARCA STORAGE POOL
serial SATA1  blank'
[[ $(sed -n 's/^ *\(serial .*\)$/\1/p' "$tmp/out") == "$expected" ]] || fail 'wrong drive list'
untouched nvme{0,1,2,3,5,6,7}n1 sd{a,b,c,d,e}

# Two ERASE answers install Arca OS and clear the data drive, which held an old Arca OS.
two_drives() {
    server "$1"
    drive nvme0n1 300 SYSTEM1
    put nvme0n1 0
    put nvme0n1 -512
    drive nvme1n1 1 DATA1
    put nvme1n1 0
    put nvme1n1 -512
    drive sda 1 OTHER1
}
two_drives usb
part nvme1n1 nvme1n1p2 2 usr-a
run 1 2 "${answers[@]}" ERASE ERASE ''
installed nvme0n1
[[ $(grep -c 'start this server from Arca OS upgrade media' "$tmp/out") == 1 ]] || fail 'only the drive with Arca OS needs the advice to upgrade'
silent 'NETWORK INSTALLER'
silent WARNING
cleared nvme1n1
untouched sda
[[ $(used_bytes nvme0n1 $((300 * 1073741824 - 16 * mib)) $((16 * mib))) == 0 ]] || fail 'the old end of the system drive is still there'
seed_is storage.conf $'data=DATA1\nerase=DATA1'
seed_is hostname node-a
cmp "$box/seed/tokens/ops.hash" "$hash"
[[ ! -e $box/seed/network/10-uplink.network ]] || fail 'DHCP needs no network file'
jq -e '. == {stateDir: "/s", link: {name: "node-a", port: 7000}, fleet: {enabled: false, clusterId: "old", tags: {room: "a"}}}' \
    "$box/seed/node.json" >/dev/null || fail 'wrong node.json'
logged "losetup -o $mib /dev/loop0 /dev/nvme0n1"
logged 'mount -t vfat /dev/loop0 /esp, partition table bytes 0'
logged 'umount /esp, partition table bytes 0'
logged 'losetup -d /dev/loop0'
logged 'efibootmgr -q -c -d /dev/nvme0n1 -p 1 -L Arca OS -l \EFI\BOOT\BOOTX64.EFI'

# Any other word leaves every drive as it was.
for words in 'erase' 'ERASE no' ' ' 'ERASE erase'; do
    read -r first second <<<"$words"
    two_drives usb
    run 1 2 "${answers[@]}" "$first" "$second" ''
    stopped 'not confirmed; no drive was written'
    untouched nvme0n1 nvme1n1 sda
done

# A found pool is kept unless the owner says otherwise, with a warning if the drive also keeps an old Arca OS.
two_drives usb
part nvme1n1 nvme1n1p1 1 arca-pool1
part nvme1n1 nvme1n1p2 2 usr-a
drive sdb 1 USB1 pci0/usb1/1-1
part sdb sdb2 2 "ArcaOS_$version"
run 1 2 maybe '' node-b lab static 1 192.0.2.10/24 192.0.2.1 '' ERASE ''
installed nvme0n1
says 'Type keep or erase.'
says 'nvme1n1, its storage pool is kept'
says 'WARNING: nvme1n1 (serial DATA1) also holds Arca OS'
says 'WARNING: sdb (serial USB1) also holds Arca OS'
untouched nvme1n1 sda sdb
seed_is storage.conf data=DATA1
seed_is network/10-uplink.network $'[Match]\nMACAddress=02:00:00:00:00:01\n\n[Network]\nAddress=192.0.2.10/24\nGateway=192.0.2.1\nDNS=1.1.1.1'
[[ ! -e $box/seed/tokens ]] || fail 'another server got the tokens'
jq -e '.link == {name: "node-b", port: 7000} and .fleet == {enabled: true, clusterId: "lab", tags: {room: "a"}}' \
    "$box/seed/node.json" >/dev/null || fail 'wrong node.json for a cluster'
two_drives usb
part nvme1n1 nvme1n1p1 1 arca-pool1
run 1 2 erase "${answers[@]}" ERASE ERASE ''
installed nvme0n1
cleared nvme1n1
seed_is storage.conf $'data=DATA1\nerase=DATA1'

# Without a data drive no storage setting is written.
two_drives usb
run 1 '' "${answers[@]}" ERASE ''
installed nvme0n1
untouched nvme1n1 sda
[[ ! -e $box/seed/storage.conf ]] || fail 'unexpected storage.conf'

two_drives usb
echo 4096 >"$box/sys/block/nvme0n1/queue/logical_block_size"
run 1 ''
stopped 'nvme0n1 does not use 512-byte sectors'

# A damaged image is found before the first write.
two_drives usb
echo damaged >>"$box/payload/image.zst"
run 1 2 "${answers[@]}" ERASE ERASE ''
stopped 'the image on this medium is damaged; no drive was written'
untouched nvme0n1 nvme1n1

# lose PATTERN STATUS: writes that match are lost, with or without an error.
lose() { echo "$1" >"$box/lost"; echo "$2" >"$box/lost.status"; }
for status in 0 1; do
    two_drives usb
    # A write error counts even if the drive was blank before.
    [[ $status == 0 ]] || truncate -s 0 "$box/dev/nvme1n1"
    truncate -s 1G "$box/dev/nvme1n1"
    lose of=/dev/nvme1n1 "$status"
    run 1 2 "${answers[@]}" ERASE ERASE ''
    stopped 'nvme1n1 could not be erased; Arca OS was not installed'
    untouched nvme0n1
    two_drives usb
    lose 'of=/dev/nvme0n1 bs=1M count=16' "$status"
    run 1 '' "${answers[@]}" ERASE ''
    stopped 'nvme0n1 could not be erased; Arca OS was not installed'
done

# Until the last write the system drive has no partition table, so no failure or power cut leaves one that boots.
two_drives usb
lose 'of=/dev/nvme0n1 bs=1M seek=1' 0
run 1 '' "${answers[@]}" ERASE ''
stopped 'nvme0n1 does not hold the image; it is not bootable'
cleared nvme0n1
two_drives usb
touch "$box/broken-esp"
run 1 '' "${answers[@]}" ERASE ''
stopped 'cannot open the new boot partition'
logged 'losetup -d /dev/loop0'
[[ $(used_bytes nvme0n1 0 "$mib") == 0 ]] || fail 'the partition table was written too early'
for write in 'bs=4k skip=1' 'bs=4k count=1'; do
    two_drives usb
    lose "of=/dev/nvme0n1 $write" 1
    run 1 '' "${answers[@]}" ERASE ''
    stopped 'cannot complete nvme0n1; install again'
    [[ $(used_bytes nvme0n1 0 512) == 0 ]] || fail 'an incomplete drive has a boot sector'
done
two_drives usb
lose 'of=/dev/nvme0n1 bs=4k count=1' 0
run 1 '' "${answers[@]}" ERASE ''
stopped 'nvme0n1 did not keep its partition table; install again'

# The network build asks for a trusted network first and takes only its own image.
two_drives net
run yes
stopped 'the network was not confirmed; no drive was written'
silent 'Number of the drive'
two_drives net
run TRUSTED 1 2 "${answers[@]}" http://192.0.2.1/image ERASE ERASE ''
installed nvme0n1
logged 'wget http://192.0.2.1/image'
two_drives net
echo changed >>"$box/served"
run TRUSTED 1 2 "${answers[@]}" http://192.0.2.1/image
stopped 'the console was closed'
says 'DOWNLOAD FAILED'
untouched nvme0n1 nvme1n1
printf '%s\n' 'Installer tests passed'
