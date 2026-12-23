#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
umask 077

here=$(cd "$(dirname "$0")" && pwd)
ca_dir=${ARCA_PROD_CA_DIR:-/srv/arca-prod-ca}
fingerprints=${ARCA_PROD_CA_FINGERPRINTS:-}
sb_key=secureboot-DB-1-R1
check_only=false

usage() {
	cat <<'EOF'
Usage: inject-prod-ca.sh [--check] [--ca-dir DIR] --expect-fingerprints FILE

Verify and inject the production CA build material. The default directory
is ARCA_PROD_CA_DIR or /srv/arca-prod-ca. --check leaves the checkout untouched.
The trusted pin file may also be set with ARCA_PROD_CA_FINGERPRINTS.
EOF
}
die() { printf 'inject-prod-ca: %s\n' "$*" >&2; exit 1; }

while [ "$#" -gt 0 ]; do
	case "$1" in
	--check) check_only=true; shift ;;
	--ca-dir)
		[ "$#" -ge 2 ] && [ -n "$2" ] && [[ $2 != --* ]] || die "$1 requires a directory"
		ca_dir=$2
		shift 2 ;;
	--expect-fingerprints)
		[ "$#" -ge 2 ] && [ -n "$2" ] && [[ $2 != --* ]] || die "$1 requires a file"
		fingerprints=$2
		shift 2 ;;
	-h | --help) usage; exit 0 ;;
	*) die "unknown argument: $1" ;;
	esac
done

[ -n "$fingerprints" ] || die "a trusted pin file is required (--expect-fingerprints or ARCA_PROD_CA_FINGERPRINTS)"
for tool in openssl python3; do
	command -v "$tool" >/dev/null || die "$tool is not on PATH"
done
[ -d "$ca_dir" ] || die "no production CA at $ca_dir (run provision-prod-ca.sh offline)"
[ -f "$fingerprints" ] && [ ! -L "$fingerprints" ] || die "trusted pin must be a regular file without a symlink"
bundle_path=$(realpath -e -- "$ca_dir")
pin_path=$(realpath -e -- "$fingerprints")
if [[ $pin_path == "$bundle_path"/* ]] || [ "$fingerprints" -ef "$ca_dir/FINGERPRINTS" ]; then
	die "trusted pin must be a separate file outside the CA directory"
fi
[ -d "$ca_dir/certs" ] && [ -d "$ca_dir/files" ] || die "$ca_dir is missing certs/ or files/"
for file in "$ca_dir/FINGERPRINTS" "$ca_dir/certs/$sb_key.key" "$ca_dir"/files/*; do
	[ -f "$file" ] && [ ! -L "$file" ] || die "missing or non-regular file: $file"
done

# The stage holds a plain copy of the key, so it stays in memory.
memory=${TMPDIR:-/tmp}
[ "$(stat -f -c %T -- "$memory")" = tmpfs ] || memory=/dev/shm
[ "$(stat -f -c %T -- "$memory")" = tmpfs ] || die "$memory is not in memory, and the key must not be copied to a disk"
stage=$(mktemp -d -- "$memory/arca-ca.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
mkdir "$stage/files" "$stage/certs"
cp -- "$ca_dir"/files/* "$stage/files/"
cp -- "$ca_dir/FINGERPRINTS" "$stage/"
install -m 0600 -- "$ca_dir/certs/$sb_key.key" "$stage/certs/"
rotation_cert=certs/efi/updates/secureboot-DB-3-R1.crt
if [ -e "$ca_dir/$rotation_cert" ] || [ -L "$ca_dir/$rotation_cert" ]; then
	[ -f "$ca_dir/$rotation_cert" ] && [ ! -L "$ca_dir/$rotation_cert" ] || die "non-regular file: $rotation_cert"
	install -D -- "$ca_dir/$rotation_cert" "$stage/$rotation_cert"
fi
python3 "$here/prod-ca.py" check "$stage" --expect-fingerprints "$pin_path"

if ! $check_only; then
	cd "$here/../.."
	[ -f mkosi.conf ] && [ -f Makefile ] || die "not at the top of an Arca OS checkout"
	efi=mkosi.images/base/mkosi.extra/boot/EFI
	rm -rf -- certs incus-osd/certs/files
	rm -f -- mkosi.crt mkosi.key "$efi/mkosi.der"
	install -d -m 0700 certs incus-osd/certs/files
	install -m 0600 "$stage/certs/$sb_key.key" "certs/$sb_key.key"
	cp -- "$stage"/files/* incus-osd/certs/files/
	ln -s "./incus-osd/certs/files/$sb_key.crt" mkosi.crt
	ln -s "./certs/$sb_key.key" mkosi.key
	mkdir -p "$efi"
	install -m 0644 "$stage/files/$sb_key.der" "$efi/mkosi.der"
fi

cat "$stage/FINGERPRINTS"
printf 'inject-prod-ca: verified production CA at %s\n' "$ca_dir" >&2
