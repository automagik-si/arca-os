#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
export LC_ALL=C

here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -r -- "$tmp"' EXIT
cd "$tmp"

expect_failure() {
    local expected=$1
    shift
    if "$@" >failure 2>&1; then
        printf 'Unexpected success: %s\n' "$expected" >&2
        exit 1
    fi
    grep -Fq -- "$expected" failure || { cat failure >&2; exit 1; }
    printf 'Rejected %s\n' "$expected"
}

mkdir base modules
printf 'base archive\n' >base/base
printf 'module archive\n' >modules/modules
archive() {
    (cd "$1" && find . -print0 | cpio --quiet --null -o -H newc) | zstd -q >"$2"
}
align() {
    cat "$1"
    local size
    size=$(stat -c %s "$1")
    head -c "$(( (4 - size % 4) % 4 ))" /dev/zero
}
archive base base.zst
archive modules modules.zst
{ align base.zst; align modules.zst; } >combined

# Sign an EFI fixture that carries both archives, then extract its .initrd as the audit does.
printf '.text\n.globl efi_main\nefi_main:\nret\n.section .initrd,"a"\n.incbin "combined"\n' | as --64 -o stub.o
ld -mi386pep --subsystem 10 -e efi_main -o unsigned.efi stub.o
# The certificate of the past shows that sbverify, like firmware, does not mind the date.
openssl req -new -x509 -newkey rsa:2048 -nodes -subj /CN=fixture -not_before 20200101000000Z -not_after 20200102000000Z \
    -keyout key.pem -out cert.pem 2>/dev/null
sbsign --key key.pem --cert cert.pem --output signed.efi unsigned.efi >/dev/null
sbverify --cert cert.pem signed.efi
objcopy -O binary --only-section=.initrd signed.efi section
check_initrd() {
    python3 "$here/audit-artifacts.py" initrd "$1" "$2" base.zst modules.zst
}
check_initrd section combined
printf '%s\n' 'Accepted the complete split initrd'
expect_failure 'split initrd differs' check_initrd section base.zst
{ align base.zst; printf '\0\0\0\0'; align modules.zst; } >misplaced
expect_failure 'modules.zst does not match' check_initrd misplaced misplaced

erofs=usr/lib/firmware
initrd=modules/usr/lib/firmware
mkdir -p "$erofs" "$initrd"
check_firmware() (
    stage=$(mktemp -d -p "$tmp")
    mkfs.erofs "$stage/image" usr >/dev/null
    archive modules "$stage/modules.zst"
    mkdir "$stage/root"
    zstd -dc "$stage/modules.zst" | (cd "$stage/root" && cpio --quiet -idm --no-absolute-filenames)
    printf '%s\n' driver.bin |
        python3 "$here/audit-artifacts.py" firmware "$stage/image" "$stage/root" fixture
)

printf 'firmware bytes\000\377' >blob
cp blob "$erofs/driver.bin"
cp blob "$initrd/driver.bin"
check_firmware
printf '%s\n' 'Accepted matching raw firmware'
mkdir "$erofs/vendor" "$initrd/vendor"
mv "$erofs/driver.bin" "$erofs/vendor/blob"
mv "$initrd/driver.bin" "$initrd/vendor/blob"
ln -s vendor/blob "$erofs/driver.bin"
ln -s vendor/blob "$initrd/driver.bin"
check_firmware
ln -sfn /usr/lib/firmware/vendor/blob "$initrd/driver.bin"
check_firmware
printf '%s\n' 'Accepted in-root relative and absolute firmware symlinks'

ln -sfn absent "$erofs/driver.bin"
expect_failure 'EROFS /usr firmware driver.bin for fixture: dangling firmware symlink' check_firmware
ln -sfn driver.bin "$erofs/driver.bin"
expect_failure 'too many firmware symlinks' check_firmware
ln -sfn ../../../blob "$erofs/driver.bin"
expect_failure 'firmware symlink escapes the image root' check_firmware
ln -sfn vendor/blob "$erofs/driver.bin"
ln -sfn "$tmp/blob" "$initrd/driver.bin"
expect_failure 'initrd firmware driver.bin for fixture: dangling firmware symlink' check_firmware
rm "$initrd/driver.bin"
mkdir "$initrd/driver.bin"
expect_failure 'does not resolve to a regular file' check_firmware
rmdir "$initrd/driver.bin"
rm "$erofs/driver.bin"

xz -C crc32 -c blob >"$erofs/driver.bin.xz"
zstd -qc blob >"$initrd/driver.bin.zst"
check_firmware
printf '%s\n' 'Accepted matching firmware with XZ and Zstandard compression'
xz -C crc64 -c blob >"$erofs/driver.bin.xz"
expect_failure 'unsupported XZ integrity check' check_firmware
{ printf 'first' | xz -C crc32 -c; printf 'second' | xz -C crc32 -c; } >"$erofs/driver.bin.xz"
printf 'firstsecond' >"$initrd/driver.bin"
expect_failure 'expected a single XZ stream' check_firmware
rm "$initrd/driver.bin"
xz -C crc32 -c blob >"$erofs/driver.bin.xz"
truncate -s 8 "$erofs/driver.bin.xz"
expect_failure 'cannot decompress lib/firmware/driver.bin.xz' check_firmware
xz -C crc32 -c blob >"$erofs/driver.bin.xz"
truncate -s 8 "$initrd/driver.bin.zst"
expect_failure 'cannot decompress usr/lib/firmware/driver.bin.zst' check_firmware
: >empty
zstd -qc empty >empty.zst
cp empty.zst "$initrd/driver.bin.zst"
expect_failure 'empty firmware usr/lib/firmware/driver.bin.zst' check_firmware

printf 'alternate firmware bytes' >alternate
xz -C crc32 -c alternate >"$erofs/driver.bin.xz"
cp "$erofs/driver.bin.xz" "$initrd/driver.bin.xz"
zstd -qc blob >"$erofs/driver.bin.zst"
cp "$erofs/driver.bin.zst" "$initrd/driver.bin.zst"
selected=$(check_firmware)
if [[ $selected != '  usr/lib/firmware/driver.bin.zst initrd:usr/lib/firmware/driver.bin.zst' ]]; then
    printf 'Unexpected firmware selection: %s\n' "$selected" >&2
    exit 1
fi
printf '%s\n' 'Selected known-size Zstandard firmware ahead of XZ in both images'
zstd -qc alternate >"$initrd/driver.bin.zst"
expect_failure 'EROFS /usr and initrd firmware differ' check_firmware
truncate -s 8 "$initrd/driver.bin.zst"
expect_failure 'cannot decompress usr/lib/firmware/driver.bin.zst' check_firmware

gzip -c blob >"$initrd/driver.bin.zst"
expect_failure 'invalid Zstandard magic' check_firmware
printf 'firmware bytes\000\377' | zstd -q >"$initrd/driver.bin.zst"
expect_failure 'unknown Zstandard frame content size' check_firmware
cat "$erofs/driver.bin.zst" empty.zst >"$initrd/driver.bin.zst"
expect_failure 'expected a single Zstandard frame' check_firmware
cp "$erofs/driver.bin.zst" "$initrd/driver.bin.zst"
printf 'garbage' >>"$initrd/driver.bin.zst"
expect_failure 'expected a single Zstandard frame' check_firmware

rm "$erofs/driver.bin.zst"
xz --format=lzma -c blob >"$erofs/driver.bin.xz"
expect_failure 'invalid XZ magic' check_firmware
