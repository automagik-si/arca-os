#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
umask 077

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
# shellcheck source=scripts/arca-os2/common.sh
source "$here/common.sh"

usage() {
    cat <<'USAGE'
Usage: build.sh [--ca test|prod] [--prod-fingerprints FILE] --check
       build.sh --version YYYYMMDDHHMM --artifacts DIR --out DIR --update-ed25519-pub PEM --offline-ed25519-pub PEM
                [--ca test|prod] [--prod-fingerprints FILE] [--kernel-dir DIR] [--nvidia-dir DIR]
                [--rehearsal | --rehearsal-fail] [--encryption-profile tpm2|no-tpm2-opt-in]
                [--secure-boot-profile required|no-secure-boot-opt-in]
The default tpm2 profile refuses hosts without TPM 2.0. Only no-tpm2-opt-in may leave volumes
unencrypted, and only on a host without a TPM 2.0 device.
The default required profile refuses to provision or boot unless Secure Boot is enforcing.
Only no-secure-boot-opt-in boots with Secure Boot off; it still signs the UKI and verity /usr.
Run image builds as root in the Debian Trixie arcaos-builder. See os2/README.md.
USAGE
}

ca=test pin='' version='' artifacts='' out='' kernel='' nvidia='' pub='' offline='' retired=() profile=bare-metal check=false encryption=tpm2
secure=required
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --check) check=true; shift ;;
        --rehearsal) profile=rehearsal; shift ;;
        --rehearsal-fail) profile=rehearsal-fail; shift ;;
        --ca|--prod-fingerprints|--version|--artifacts|--out|--kernel-dir|--nvidia-dir|--update-ed25519-pub|--offline-ed25519-pub|--retire-ed25519-pub|\
        --encryption-profile|--secure-boot-profile)
            [[ $# -ge 2 && -n $2 && $2 != --* ]] || die "$1 needs a value"
            case "$1" in
                --ca) ca=$2 ;;
                --prod-fingerprints) pin=$2 ;;
                --version) version=$2 ;;
                --artifacts) artifacts=$2 ;;
                --out) out=$2 ;;
                --kernel-dir) kernel=$2 ;;
                --nvidia-dir) nvidia=$2 ;;
                --update-ed25519-pub) pub=$2 ;;
                --offline-ed25519-pub) offline=$2 ;;
                --retire-ed25519-pub) retired+=("$2") ;;
                --encryption-profile) encryption=$2 ;;
                --secure-boot-profile) secure=$2 ;;
            esac
            shift 2 ;;
        *) die "unknown argument: $1" ;;
    esac
done
case "$ca" in
    test) [[ -z $pin ]] || die 'fingerprints require --ca prod' ;;
    prod) [[ -n $pin ]] || die '--ca prod requires --prod-fingerprints'
          [[ $profile == bare-metal ]] || die 'rehearsals require the test CA' ;;
    *) die "unknown CA mode: $ca" ;;
esac
case "$encryption" in
    tpm2 | no-tpm2-opt-in) ;;
    *) die "unknown encryption profile: $encryption" ;;
esac
case "$secure" in
    required | no-secure-boot-opt-in) ;;
    *) die "unknown secure boot profile: $secure" ;;
esac

if $check; then
    ca_check "$repo" "$ca" "$pin"
    exit
fi

valid_version "$version" || die '--version must be YYYYMMDDHHMM'
[[ -n $artifacts && -n $out && -n $pub && -n $offline ]] ||
    die '--artifacts, --out, --update-ed25519-pub and --offline-ed25519-pub are required'
artifacts=$(realpath -e "$artifacts")
for input in arca arca-fc-helper arca-fc-agent vmlinux workload.ext4 empty.ext4 ARCA_COMMIT SHA256SUMS; do
    [[ -s $artifacts/$input && ! -L $artifacts/$input ]] || die "missing pinned artifact $input"
done
pub=$(realpath -e "$pub")
offline=$(realpath -e "$offline")
for i in "${!retired[@]}"; do retired[i]=$(realpath -e "${retired[i]}"); done
out=$(realpath -m "$out")
[[ $out != "$repo" && $out != "$repo/"* && ! -e $out ]] || die 'use a new output directory outside the checkout'
[[ $(id -u) == 0 && $(uname -m) == x86_64 ]] || die 'run as root in the amd64 builder'
[[ $(mkosi --version) == 'mkosi 27.1' ]] || die 'mkosi 27.1 is required'

work=$(make_workdir build)
trap 'remove_workdir "$work"' EXIT
make_keydir
trap 'rm -rf -- "$keydir"; remove_workdir "$work"' EXIT
export TMPDIR=$work/tmp
mkdir -p "$TMPDIR" "$work/media" "$work/stage"
cp -a "$repo/os2/." "$work/media/"
# Git keeps only the exec bit; the checkout umask must not make image files group-writable.
chmod -R go-w "$work/media"
media=$work/media
checkout=$keydir/ca-checkout
mkdir -p "$checkout/scripts/arca"
cp "$repo"/scripts/arca/{inject-prod-ca.sh,inject-test-ca.sh,prod-ca.py} "$checkout/scripts/arca/"
cp "$repo"/{Makefile,mkosi.conf} "$checkout/"
if [[ $ca == prod ]]; then
    TMPDIR=$keydir bash "$checkout/scripts/arca/inject-prod-ca.sh" --expect-fingerprints "$pin" >"$work/ca-pins"
    certs=$checkout/incus-osd/certs/files
    install -m0600 "$checkout/mkosi.key" "$keydir/mkosi.key"
else
    ca_check "$repo" test ''
    bundle=${ARCA_TEST_CA_DIR:-/srv/arca-test-ca}
    certs=$bundle/files
    install -m0600 "$bundle/certs/secureboot-DB-1-R1.key" "$keydir/mkosi.key"
fi
ln -s "$keydir/mkosi.key" "$media/mkosi.key"
install -m0644 "$certs/secureboot-DB-1-R1.crt" "$media/mkosi.crt"
install -D -m0644 "$certs/update-E1.crt" "$media/mkosi.extra/usr/lib/arca-os2/update-ca.crt"
efi=$media/mkosi.extra/boot/loader/keys/auto
install -d -m0755 "$efi"
for var in PK KEK DB DBX; do
    install -m0644 "$certs/$var.auth" "$efi/$var.auth"
done
# Required images force key enrollment; opt-in images keep it manual, even on a setup-mode VM.
enroll=manual
if [[ $secure == required ]]; then
    enroll=force
fi
printf '\nsecure-boot-enroll %s\n' "$enroll" >>"$media/mkosi.extra/boot/loader/loader.conf"
"$here/update-keys.sh" "$media/mkosi.extra/usr/lib/arca-os2/update-keys" "$pub" "$offline" "${retired[@]}"

# Everything in /usr is signed, so the root step of an update is built from this checkout.
(cd "$repo/incus-osd" && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
    go build -trimpath -buildvcs=false -ldflags='-s -w -buildid=' \
    -o "$media/mkosi.extra/usr/lib/arca-os2/os-update" ./cmd/os2-update)
chmod 0755 "$media/mkosi.extra/usr/lib/arca-os2/os-update"

"$here/stage-arca.sh" "$artifacts" "$media/mkosi.extra" "$work"
"$here/stage-crun.sh" "$media/mkosi.extra" "$work" "$work/crun-source.tar"
if [[ -z $kernel ]]; then
    kernel=$work/kernel-package
    "$repo/kernel/build-os2-kernel.sh" "$work/kernel-build" "$kernel" "$media/mkosi.crt"
fi
kernel=$(realpath -e "$kernel")
debs=("$kernel"/linux-image-6.18.65-arca-os2_*.deb)
[[ ${#debs[@]} == 1 && -s ${debs[0]} ]] || die 'expected a single Arca OS 2 kernel package'
(cd "$kernel" && sha256sum --check --quiet SHA256SUMS)
[[ $(sed -n 's/^verity_ca_sha256=//p' "$kernel/kernel.info") == "$(cert_hash "$media/mkosi.crt")" ]] ||
    die 'kernel was prepared for a different verity signing certificate'
for file in "$repo/kernel/os2.config" "$repo/kernel/arca.config"; do
    while IFS= read -r line; do
        [[ $line != CONFIG_LOCALVERSION=* ]] || continue
        grep -qxF "$line" "$kernel/kernel.config" || die "kernel config lacks $line"
    done < <(grep '^CONFIG_' "$file")
done
kernel_package=$(dpkg-deb -f "${debs[0]}" Package)
[[ $kernel_package == linux-image-6.18.65-arca-os2 ]] || die 'unexpected kernel package name'
install -D -m0644 "${debs[0]}" "$media/kernel-package/${debs[0]##*/}"
nvidia_version=''
if [[ -n $nvidia ]]; then
    nvidia=$(realpath -e "$nvidia")
    (cd "$nvidia" && sha256sum --check --quiet SHA256SUMS)
    nvidia_release=$(sed -n 's/^kernel=//p' "$nvidia/nvidia.info")
    kernel_release=$(sed -n 's/^release=//p' "$kernel/kernel.info")
    [[ $nvidia_release == "$kernel_release" ]] || die 'NVIDIA overlay was built for a different kernel release'
    nvidia_cfg=$(sed -n 's/^kernel_config_sha256=//p' "$nvidia/nvidia.info")
    kernel_cfg=$(sha256sum "$kernel/kernel.config" | awk '{print $1}')
    [[ $nvidia_cfg == "$kernel_cfg" ]] || die 'NVIDIA overlay was built for a different kernel config'
    nvidia_version=$(sed -n 's/^version=//p' "$nvidia/nvidia.info")
    [[ -n $nvidia_version ]] || die 'missing NVIDIA driver version'
    cdi_spec=$(sed -n 's/^cdi_out=.*:-\(.*\)}$/\1/p' "$media/mkosi.extra/usr/lib/arca-os2/nvidia-init")
    [[ $cdi_spec == /run/cdi/?* ]] || die 'cannot read the CDI spec path from nvidia-init'
    # A helper without GPU services refuses settings that have gpuServices, and then no microVM starts.
    for text in "$cdi_spec" '"gpuServices": true'; do
        grep -aqF -- "$text" "$artifacts/arca-fc-helper" ||
            die "an NVIDIA image needs an Arca with GPU services: arca-fc-helper does not know $text"
    done
    # NVIDIA's refresh unit writes a second spec, in YAML, for the same GPUs.
    [[ -z $(find "$nvidia/overlay" -name 'nvidia-cdi-refresh*') ]] || die 'the NVIDIA overlay carries nvidia-cdi-refresh'
    cp -a "$nvidia/overlay" "$media/nvidia-overlay"
    chmod -R go-w "$media/nvidia-overlay"
    settings=$(jq '.gpuServices = true' "$media/mkosi.extra/usr/lib/arca-os2/firecracker.json")
    printf '%s\n' "$settings" >"$media/mkosi.extra/usr/lib/arca-os2/firecracker.json"
fi
definitions=(repart.d)
[[ $encryption == tpm2 ]] || definitions+=(repart-no-tpm2.d)
for set in "${definitions[@]}"; do
    install -d "$media/initrd-tree/usr/lib/arca-os2/$set"
    cp -a "$media/repart.d/." "$media/initrd-tree/usr/lib/arca-os2/$set/"
    [[ $set == repart.d ]] || cp -a "$media/no-tpm2.d/." "$media/initrd-tree/usr/lib/arca-os2/$set/"
    [[ $profile != rehearsal* ]] || cp -a "$media/rehearsal.d/." "$media/initrd-tree/usr/lib/arca-os2/$set/"
done
for tree in initrd-tree mkosi.extra; do
    printf '%s\n' "$encryption" >"$media/$tree/usr/lib/arca-os2/encryption-profile"
    printf '%s\n' "$secure" >"$media/$tree/usr/lib/arca-os2/secure-boot-profile"
    printf '%s\n' "$ca" >"$media/$tree/usr/lib/arca-os2/ca-mode"
    chmod 0644 "$media/$tree/usr/lib/arca-os2/"{encryption-profile,secure-boot-profile,ca-mode}
done
if [[ $profile == rehearsal* ]]; then
    cp -a "$media/rehearsal-tree/." "$media/mkosi.extra/"
fi
if [[ $profile == rehearsal-fail ]]; then
    touch "$media/mkosi.extra/usr/lib/arca-os2/force-unhealthy"
fi

# Every boot image can be the rescue media of its release, so its initrd holds what checks and writes one.
for file in os-update update-keys; do
    cp -a "$media/mkosi.extra/usr/lib/arca-os2/$file" "$media/initrd-tree/usr/lib/arca-os2/$file"
done
cp -a "$media/mkosi.extra/usr/lib/sysupdate.d" "$media/initrd-tree/usr/lib/sysupdate.d"

epoch=$(date -u -d "${version:0:4}-${version:4:2}-${version:6:2} ${version:8:2}:${version:10:2}" +%s)
mkdir -p "$work/initrd-artifacts"
mkosi -C "$media/initrd" --output-dir "$work/initrd-artifacts" --workspace-dir "$work" \
    --source-date-epoch "$epoch" build
mkosi -C "$media" --image-version "$version" --output-dir "$work/stage" \
    --tools-tree "$media/initrd/mkosi.tools" --initrd "$work/initrd-artifacts/initrd.cpio.zst" \
    --workspace-dir "$work" --seed 31f81751-c23e-4f83-9450-3fb0f9dbd23a --source-date-epoch "$epoch" build
# systemd 257 creates a 16 KiB signed partition; provisioning grows its GPT slot.
signature=("$work/stage/ArcaOS_$version.usr-x86-64-verity-sig".*.raw)
[[ ${#signature[@]} == 1 && -s ${signature[0]} && $(stat -c %s "${signature[0]}") -le $((1024**2)) ]] ||
    die 'unexpected verity signature partition'
truncate -s 1M "${signature[0]}"
"$here/fit-slots.sh" "$work/stage" "$version"
install -m0644 "$work/crun-source.tar" "$work/stage/ArcaOS_$version.crun-source.tar"
"$here/audit-build.sh" "$work/stage" "$version" "$media" "$work/initrd-artifacts/initrd.cpio.zst"
cp -- "$kernel/kernel.info" "$work/stage/kernel.info"
{
    printf 'ca_mode=%s\nprofile=%s\nimage_version=%s\n' "$ca" "$profile" "$version"
    # The installer writes a storage.conf with these settings, and an image that does not know them refuses the whole seed.
    ! grep -qsF 'system-pool=yes' "$repo/os2/mkosi.extra/usr/lib/arca-os2/drives" || printf 'storage_seed=yes\n'
    printf 'encryption_profile=%s\nsecure_boot_profile=%s\n' "$encryption" "$secure"
    printf 'update_ca_sha256=%s\n' "$(cert_hash "$certs/update-E1.crt")"
    printf 'update_ed25519_sha256=%s\n' "$(openssl pkey -pubin -in "$pub" -outform DER | sha256sum | cut -d' ' -f1)"
    printf 'update_offline_ed25519_sha256=%s\n' "$(openssl pkey -pubin -in "$offline" -outform DER | sha256sum | cut -d' ' -f1)"
    if [[ -n $nvidia_version ]]; then
        printf 'nvidia_version=%s\n' "$nvidia_version"
    fi
} >"$work/stage/ca.info"
(cd "$work/stage" && find . -maxdepth 1 -type f -printf '%P\0' | sort -z | xargs -0 sha256sum -- >"$work/SHA256SUMS")
install -m0644 "$work/SHA256SUMS" "$work/stage/SHA256SUMS"
mkdir -p "$(dirname "$out")"
mv -T "$work/stage" "$out"
printf 'Arca OS 2 %s: %s\n' "$version" "$out"
