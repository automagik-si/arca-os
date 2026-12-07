#!/usr/bin/env bash
# Build the OS image in the builder (as root, from the top of a checkout).
#
#   build.sh [--ca <test|prod>] [--prod-fingerprints <file>]
#            [--local-kernel <dir>] [--iso] [--no-latest]
#
# ARCA_CA_MODE defaults to test. Production requires a trusted pin file via
# --prod-fingerprints or ARCA_PROD_CA_FINGERPRINTS.
#
# It removes mkosi.output/arca* first, because upstream's build target cleans
# only base*, debug* and incus*, so a stale arca sysext would otherwise ship.
# It then runs scripts/arca/build-arca.sh, which puts the arca binary into the
# arca sysext's tree. With --local-kernel, <dir> is a kernel build directory
# (debs/ and BUILDINFO, as kernel/build-kernel.sh writes it): its debs are
# copied into mkosi.packages/, mkosi's local repository, for the build only,
# and removed again on exit. It then runs `make build` (or `make build-iso`);
# the selected CA is injected before make can generate certificates.
# The outputs (the image .raw, the .efi, the usr images, every
# sysext .raw, the manifests and the .iso if built) are copied to
# /srv/artifacts/os/<version>/, with this tree's test/metadata.tar.xz for
# vm-test.sh, the kernel's BUILDINFO as kernel.BUILDINFO with --local-kernel,
# and /srv/artifacts/os/latest points there, unless --no-latest (unattended
# builds leave the image vm-test.sh boots by default alone). The release folder
# ends with SHA256SUMS of its files and is made read-only (release-sums.sh
# write); publish-build.sh refuses a file that no longer matches.
# It also copies the base image's Wi-Fi firmware list (usr/share/arca-wifi/
# firmware.txt in the base tree) there as wifi-firmware.txt and the GPU
# firmware list (usr/share/arca-gpu/firmware.txt) as gpu-firmware.txt, and
# prints the first line of each ("wifi-firmware: ..." and "gpu-firmware: ...").
# It reads the
# usr erofs filesystem's block count and block size from its superblock (the
# usr image file is always the partition's full size), prints
# "usr: <MiB> MiB used of <MiB> MiB" and the usr image and UKI file sizes, and
# exits 1 before copying anything when usr uses more than 900 MiB.
# The last line printed is "version: <version>".
set -euo pipefail

ARTIFACTS=/srv/artifacts/os
USR_MAX_MIB=900
target=build
kdir=''
set_latest=1
ca_mode=${ARCA_CA_MODE:-test}
prod_fingerprints=${ARCA_PROD_CA_FINGERPRINTS:-}

usage() { sed -n '2,/^set -euo/ { /^set -euo/d; s/^# \{0,1\}//; p; }' "$0" >&2; exit 2; }
log() { printf 'build: %s\n' "$*" >&2; }
die() { printf 'build: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
	case "$1" in
	--iso) target=build-iso; shift ;;
	--no-latest) set_latest=0; shift ;;
	--ca)
		[ $# -ge 2 ] || usage
		ca_mode=$2
		shift 2 ;;
	--prod-fingerprints)
		[ "$#" -ge 2 ] && [ -n "$2" ] && [[ $2 != --* ]] || die "$1 requires a file"
		prod_fingerprints=$2
		shift 2 ;;
	--local-kernel)
		[ $# -ge 2 ] || usage
		kdir=$(readlink -f -- "$2") || die "no kernel directory $2"
		shift 2 ;;
	-h | --help) usage ;;
	*) printf 'build: unknown argument: %s\n' "$1" >&2; exit 2 ;;
	esac
done

case "$ca_mode" in
test) ;;
prod)
	[ -n "$prod_fingerprints" ] || die "production builds require a trusted pin file (--prod-fingerprints or ARCA_PROD_CA_FINGERPRINTS)"
	[[ $prod_fingerprints = /* ]] || prod_fingerprints=$PWD/$prod_fingerprints
	;;
*) die "invalid CA mode '$ca_mode' (expected test or prod)" ;;
esac

[ "$(id -u)" -eq 0 ] || die "run as root (inside the builder)"
cd "$(dirname "$0")/../.."
if [ ! -f mkosi.conf ] || [ ! -f Makefile ]; then die "not at the top of an Arca OS checkout"; fi
command -v mkosi >/dev/null || die "mkosi is not on PATH"
osname=$(sed -n 's/^ImageId=//p' mkosi.conf)
[ -n "$osname" ] || die "no ImageId in mkosi.conf"

shopt -s nullglob
kdebs=()
if [ -n "$kdir" ]; then
	[ -f "$kdir/BUILDINFO" ] || die "no BUILDINFO in $kdir"
	kdebs=("$kdir"/debs/*.deb)
	[ ${#kdebs[@]} -gt 0 ] || die "no debs in $kdir/debs"
	for d in "${kdebs[@]}"; do
		[ ! -e "mkosi.packages/$(basename "$d")" ] || die "mkosi.packages/$(basename "$d") already exists"
	done
fi
# shellcheck disable=SC2317,SC2329  # called from the EXIT trap
cleanup() {
	local d
	if [ "$ca_mode" = prod ]; then
		rm -rf -- certs
		rm -f -- mkosi.key mkosi.crt mkosi.images/base/mkosi.extra/boot/EFI/mkosi.der
	fi
	for d in "${kdebs[@]}"; do
		rm -f -- "mkosi.packages/$(basename "$d")"
	done
}
trap cleanup EXIT

# Inject the selected CA before make can generate throwaway certificates.
log "injecting the persistent $ca_mode CA"
if [ "$ca_mode" = prod ]; then
	scripts/arca/inject-prod-ca.sh --expect-fingerprints "$prod_fingerprints"
else
	scripts/arca/inject-test-ca.sh
fi
update_ca_sha256=$(sha256sum < incus-osd/certs/files/update-E1.crt)
update_ca_sha256=${update_ca_sha256%% *}

start=$(date +%s)
log "removing stale arca outputs"
rm -rf mkosi.output/arca*

log "building the arca binary"
scripts/arca/build-arca.sh

if [ -n "$kdir" ]; then
	log "local kernel: $(sed -n 's/^krel: //p' "$kdir/BUILDINFO") $(sed -n 's/^version: //p' "$kdir/BUILDINFO") (${#kdebs[@]} debs)"
	cp -- "${kdebs[@]}" mkosi.packages/
fi

log "make $target (ImageId $osname)"
make "$target"

efis=(mkosi.output/"${osname}"_*.efi)
[ ${#efis[@]} -gt 0 ] || die "no ${osname}_*.efi in mkosi.output"
version=$(printf '%s\n' "${efis[@]}" | sed -e 's/.*_//' -e 's/\.efi$//' | sort -n | tail -1)
printf '%s' "$version" | grep -Eqx '[0-9]{12}' || die "unexpected version '$version'"

raw="mkosi.output/${osname}_${version}.raw"
[ -f "$raw" ] || die "no $raw"
files=("$raw" "mkosi.output/${osname}_${version}.efi")
usr=(mkosi.output/"${osname}_${version}".usr-*)
[ ${#usr[@]} -gt 0 ] || die "no usr images for $version"
files+=("${usr[@]}")
for f in mkosi.output/*.raw; do
	case "$(basename "$f")" in "${osname}"_*) continue ;; esac
	files+=("$f")
done
files+=(mkosi.output/*.manifest*)
files+=(test/metadata.tar.xz)

fwlist=mkosi.output/base/usr/share/arca-wifi/firmware.txt
[ -s "$fwlist" ] || die "no $fwlist (the base image's Wi-Fi firmware list)"
head -n 1 "$fwlist"
gpulist=mkosi.output/base/usr/share/arca-gpu/firmware.txt
[ -s "$gpulist" ] || die "no $gpulist (the base image's GPU firmware list)"
head -n 1 "$gpulist"
# The usr partition is a fixed size, so its image file says nothing about use.
# erofs keeps its superblock at byte 1024: blkszbits (u8) at +12, blocks
# (le32) at +36.
usrfs=''
for f in "${usr[@]}"; do case "$f" in *-verity*) ;; *) usrfs=$f ;; esac; done
[ -n "$usrfs" ] || die "no usr filesystem image for $version"
sb() { od -An --endian=little -t "$1" -j "$2" -N "$3" "$usrfs" 2>/dev/null | tr -d ' \n' || true; }
# The superblock is 128 bytes; a block is 512 bytes to 64 KiB.
[ "$(stat -c %s "$usrfs")" -ge 1152 ] || die "$usrfs is too short for an erofs superblock"
[ "$(sb x4 1024 4)" = e0f5e1e2 ] || die "$usrfs has no erofs superblock"
usr_blocks=$(sb u4 1060 4) usr_blkszbits=$(sb u1 1036 1)
if ! [[ "$usr_blocks" =~ ^[0-9]+$ && "$usr_blkszbits" =~ ^[0-9]+$ ]] || [ "$usr_blkszbits" -lt 9 ] || [ "$usr_blkszbits" -gt 16 ]; then
	die "$usrfs: short or bad erofs superblock (blocks '$usr_blocks', blkszbits '$usr_blkszbits')"
fi
usr_bytes=$(( usr_blocks << usr_blkszbits ))
usr_size=$(stat -c %s "$usrfs")
awk -v u="$usr_bytes" -v s="$usr_size" 'BEGIN { printf "usr: %.1f MiB used of %d MiB\n", u / 1048576, s / 1048576 }'
uki="mkosi.output/${osname}_${version}.efi"
echo "usr-image: $(basename "$usrfs") $usr_size bytes, $usr_bytes bytes used"
echo "uki: $(basename "$uki") $(stat -c %s "$uki") bytes"
[ "$usr_bytes" -le $((USR_MAX_MIB * 1048576)) ] || die "usr uses more than $USR_MAX_MIB MiB"
if [ "$target" = build-iso ]; then
	iso="mkosi.output/${osname}_${version}.iso"
	[ -f "$iso" ] || die "no $iso"
	files+=("$iso")
fi

dest="$ARTIFACTS/$version"
log "copying ${#files[@]} files to $dest"
rm -rf "$dest.tmp"
install -d -m 0755 "$dest.tmp"
cp --sparse=always -- "${files[@]}" "$dest.tmp/"
cp -- "$fwlist" "$dest.tmp/wifi-firmware.txt"
cp -- "$gpulist" "$dest.tmp/gpu-firmware.txt"
printf 'ca_mode=%s\nupdate_ca_sha256=%s\n' "$ca_mode" "$update_ca_sha256" > "$dest.tmp/ca.info"
if [ -n "$kdir" ]; then
	cp -- "$kdir/BUILDINFO" "$dest.tmp/kernel.BUILDINFO"
fi
scripts/arca/release-sums.sh write "$dest.tmp"
rm -rf "$dest"
mv "$dest.tmp" "$dest"
if [ "$set_latest" -eq 1 ]; then
	ln -sfn "$version" "$ARTIFACTS/latest"
fi

end=$(date +%s)
echo "build-seconds: $((end - start))"
echo "image: $(du -h --apparent-size "$raw" | cut -f1) apparent, $(du -h "$raw" | cut -f1) allocated ($(basename "$raw"))"
echo "artifacts: $dest ($(du -sh "$dest" | cut -f1))"
echo "version: $version"
