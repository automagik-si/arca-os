#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
umask 077

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/arca-os2/common.sh
source "$here/common.sh"

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    echo "Usage: $0 GOOD_A GOOD_B UNHEALTHY_C OVMF_CODE.secboot.fd OVMF_VARS.fd UPDATE_KEY.pem [DISK_GIB]"
    exit 0
fi
[[ $# == 6 || $# == 7 ]] || die "usage: $0 GOOD_A GOOD_B UNHEALTHY_C OVMF_CODE.secboot.fd OVMF_VARS.fd UPDATE_KEY.pem [DISK_GIB]"
size=${7:-40}
[[ $size =~ ^[1-9][0-9]$ && $size -ge 30 && $size -le 50 ]] || die 'VM disk must be 30–50 GiB'
require_vm_budget
[[ -r /dev/kvm && -w /dev/kvm ]] || die 'the QEMU host needs /dev/kvm and nested virtualization for Firecracker'
for tool in qemu-img qemu-system-x86_64 mke2fs mcopy mmd sfdisk swtpm timeout jq openssl gzip; do
    command -v "$tool" >/dev/null || die "missing QEMU host tool $tool"
done
[[ -s $4 && -s $5 ]] || die 'supply matching OVMF Secure Boot code and blank VARS images'
key=$(realpath -e "$6")
work=$(make_workdir qemu)
tpm_pid=''
cleanup() {
    if [[ -n $tpm_pid ]]; then kill "$tpm_pid" 2>/dev/null || :; wait "$tpm_pid" 2>/dev/null || :; fi
    remove_workdir "$work"
}
trap cleanup EXIT
mkdir "$work/fixture" "$work/tpm"
openssl pkey -in "$key" -pubout -out "$work/update.pub"
key_hash=$(openssl pkey -in "$key" -pubout -outform DER | sha256sum | cut -d' ' -f1)
# metadata DIR VERSION ORIGIN: signs the release in DIR the way publish-build.sh does.
metadata() {
    local dir=$1 file type
    for file in "$dir"/*.gz; do
        [[ -s $file ]] || continue
        case "$file" in
            *.efi.gz) type=update-efi ;;
            *.usr-x86-64-verity-sig.*) type=update-usr-verity-signature ;;
            *.usr-x86-64-verity.*) type=update-usr-verity ;;
            *) type=update-usr ;;
        esac
        jq -n --arg name "x86_64/${file##*/}" --arg type "$type" --arg sha256 "$(sha256sum "$file" | cut -d' ' -f1)" \
            --argjson size "$(stat -c %s "$file")" \
            '{architecture: "x86_64", component: "os", filename: $name, sha256: $sha256, size: $size, type: $type}'
    done | jq -s --arg version "$2" --arg origin "$3" \
        '{format: "1.0", channels: ["testing"], files: ., origin: $origin, version: $version}' >"$dir/update.json"
    "$here/sign-metadata.sh" "$key" "$work/update.pub" "$dir/update.json"
}
versions=()
fingerprints=''
encryption=''
for slot in A B C; do
    src=$(realpath -e "$1")
    shift
    profile=rehearsal
    [[ $slot != C ]] || profile=rehearsal-fail
    grep -qxF 'ca_mode=test' "$src/ca.info" || die "$slot requires a test CA build"
    grep -qxF "profile=$profile" "$src/ca.info" || die "$slot requires profile=$profile"
    version=$(sed -n 's/^image_version=//p' "$src/ca.info")
    valid_version "$version" || die "$slot is missing a version"
    pins=$(sed -n '/^update_.*sha256=/p' "$src/ca.info")
    grep -qxE "update_(offline_)?ed25519_sha256=$key_hash" <<<"$pins" || die "$slot does not trust the given update key"
    [[ -z $fingerprints || $pins == "$fingerprints" ]] || die 'the three builds must have the same signing keys'
    fingerprints=$pins
    current=$(sed -n 's/^encryption_profile=//p' "$src/ca.info")
    [[ -n $current && ${encryption:-$current} == "$current" ]] || die 'the three builds must have the same encryption profile'
    encryption=$current
    versions+=("$version")
    printf '%s\n' "$version" >"$work/fixture/$slot"
    (cd "$src" && sha256sum -c --quiet SHA256SUMS)
    if [[ $slot == A ]]; then
        [[ -s $src/ArcaOS_$version.raw ]] || die 'A is missing the seed disk'
        cp --reflink=auto --sparse=always "$src/ArcaOS_$version.raw" "$work/seed.raw"
        printf 'data=ARCADATA01\nsystem-pool=yes\n' >"$work/storage.conf"
        esp=$work/seed.raw@@$(($(esp_start "$work/seed.raw") * 512))
        mmd -i "$esp" ::/arca-seed
        mcopy -i "$esp" "$work/storage.conf" ::/arca-seed/
        qemu-img convert -f raw -O qcow2 "$work/seed.raw" "$work/system.qcow2"
        rm -- "$work/seed.raw"
        qemu-img resize "$work/system.qcow2" "${size}G"
        origin=arca-os2/$(sed -n 's/^encryption_profile=//p' "$src/ca.info")/$(sed -n 's/^secure_boot_profile=//p' "$src/ca.info")
        mkdir "$work/fixture/old"
        printf '200001010000\n' >"$work/fixture/old/version"
        metadata "$work/fixture/old" 200001010000 "$origin"
        continue
    fi
    dest=$work/fixture/$version
    mkdir "$dest"
    gzip -1 -c "$src/ArcaOS_$version.efi" >"$dest/ArcaOS_$version.efi.gz"
    for type in usr-x86-64 usr-x86-64-verity usr-x86-64-verity-sig; do
        file=("$src/ArcaOS_$version.$type".*.raw)
        [[ ${#file[@]} == 1 && -s ${file[0]} ]] || die "$slot lacks $type"
        gzip -1 -c "${file[0]}" >"$dest/${file[0]##*/}.gz"
    done
    metadata "$dest" "$version" "$origin"
done
read -r a b c <<<"${versions[*]}"
[[ $a < $b && $b < $c ]] || die 'versions must increase in A, B, C order'
mke2fs -q -t ext4 -d "$work/fixture" "$work/fixture.ext4" 8G
qemu-img create -q -f qcow2 "$work/data.qcow2" 16G
cp -- "$2" "$work/vars.fd"
# An opt-in image runs without a TPM, the hardware its unencrypted volumes are meant for.
tpm=()
unlock=PLAIN_VOLUMES
if [[ $encryption == tpm2 ]]; then
    unlock=TPM_UNLOCK
    swtpm socket --tpm2 --tpmstate "dir=$work/tpm" --ctrl "type=unixio,path=$work/tpm.sock" \
        --flags not-need-init >"$work/swtpm.log" 2>&1 &
    tpm_pid=$!
    for _ in {1..40}; do
        [[ ! -S $work/tpm.sock ]] || break
        sleep 0.25
    done
    [[ -S $work/tpm.sock ]] || die 'swtpm did not start'
    tpm=(-chardev "socket,id=chrtpm,path=$work/tpm.sock" -tpmdev "emulator,id=tpm0,chardev=chrtpm" -device "tpm-tis,tpmdev=tpm0")
fi
require_vm_budget
if ! timeout 90m qemu-system-x86_64 -machine q35,smm=on,accel=kvm -cpu host -smp 4 -m 8G \
    -display none -monitor none -serial "file:$work/serial.log" -nic user,model=virtio-net-pci,restrict=on \
    -global driver=cfi.pflash01,property=secure,value=on \
    -drive "if=pflash,unit=0,format=raw,readonly=on,file=$1" \
    -drive "if=pflash,unit=1,format=raw,file=$work/vars.fd" \
    -drive "if=virtio,format=qcow2,file=$work/system.qcow2,discard=unmap,detect-zeroes=unmap" \
    -drive "if=none,id=test,format=raw,readonly=on,file=$work/fixture.ext4" \
    -device virtio-blk-pci,drive=test,serial=arca-os2-fixtures \
    -drive "if=none,id=data,format=qcow2,file=$work/data.qcow2" -device nvme,drive=data,serial=ARCADATA01 \
    "${tpm[@]}"; then
    die 'QEMU rehearsal timed out or failed'
fi
tr -d '\r' <"$work/serial.log" | sed -n \
    -e 's/^ARCA_OS2_TEST //p' \
    -e 's/^.*\(Kernel panic - not syncing\).*$/SAW \1/p' \
    -e 's/^.*Arca OS 2 restarts in 10 seconds: this version is on trial$/SAW emergency mode/p' \
    -e 's/^.*Arca boot health check failed for \([0-9]\{12\}\); rebooting unblessed boot$/FAILED_BOOT \1/p' >"$work/proof"
cat "$work/proof"
for version in "$a" "$b"; do
    grep -qxF "$unlock $version" "$work/proof"
    grep -qxF "POOLS $version vg_nvme0 vg_nvme1" "$work/proof"
done
grep -qxF "JAILER_BOOT $a" "$work/proof"
grep -qxF "REFUSED $a" "$work/proof"
grep -qxF "WAITS $b" "$work/proof"
grep -qxF "BLESS $b" "$work/proof"
grep -qxF "OWNER_ROLLBACK $b $a" "$work/proof"
grep -qxF "KNOWN_FAULT $b" "$work/proof"
grep -qxF 'DATA_KEPT 7' "$work/proof"
# C fails in six ways, three tries at a time. The machine must come back from each of them on its own.
diff - <(grep -E '^(BREAK|SAW|FAILED_BOOT|ROLLBACK) ' "$work/proof") <<PROOF || die 'C did not fail in the expected ways'
BREAK kernel
SAW Kernel panic - not syncing
BREAK mount
SAW emergency mode
BREAK network
FAILED_BOOT $c
ROLLBACK $c $b: the network gateway does not answer
BREAK arca
FAILED_BOOT $c
BREAK start
FAILED_BOOT $c
BREAK link
FAILED_BOOT $c
ROLLBACK $c $b: no paired machine has connected over Arca Link
PROOF
grep -qxF PASS "$work/proof"
