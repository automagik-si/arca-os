#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
umask 077

here=$(cd "$(dirname "$0")" && pwd)
ca_dir=${ARCA_PROD_CA_DIR:-/srv/arca-prod-ca}
org='Arca OS'
ms_2011=$here/../test/dbx/MicCorUEFCA2011_2011-06-27.crt
ms_2023=''
dbx=''
allow_empty_dbx=false
extra_db=()
force=false
owner=433f8160-9ab6-4407-8e38-12d70e1d54e5
# The last year that X.509 writes with two digits, which every firmware reads.
end=20491231235959Z

usage() {
	cat <<'EOF'
Usage: provision-prod-ca.sh [--ca-dir DIR] [--org NAME] [--force]
                            [--ms-uefi-2011-cert PEM] [--ms-uefi-2023-cert PEM]
                            [--extra-db-cert PEM]... (--dbx-esl FILE | --allow-empty-dbx)

Generate an offline production CA. The default directory is ARCA_PROD_CA_DIR
or /srv/arca-prod-ca. --force atomically replaces an existing CA, preserving
the old bundle in a private backup. Use it only when no enrolled system
depends on that CA. --allow-empty-dbx can clear firmware revocations.
EOF
}
die() { printf 'provision-prod-ca: %s\n' "$*" >&2; exit 1; }

while [ "$#" -gt 0 ]; do
	case "$1" in
	--force) force=true; shift; continue ;;
	--allow-empty-dbx) allow_empty_dbx=true; shift; continue ;;
	-h | --help) usage; exit 0 ;;
	--ca-dir | --org | --ms-uefi-2011-cert | --ms-uefi-2023-cert | --extra-db-cert | --dbx-esl)
		[ "$#" -ge 2 ] && [ -n "$2" ] && [[ $2 != --* ]] || die "$1 requires a value"
		;;
	*) die "unknown argument: $1" ;;
	esac
	case "$1" in
	--ca-dir) ca_dir=$2 ;;
	--org) org=$2 ;;
	--ms-uefi-2011-cert) ms_2011=$2 ;;
	--ms-uefi-2023-cert) ms_2023=$2 ;;
	--extra-db-cert) extra_db+=("$2") ;;
	--dbx-esl) dbx=$2 ;;
	esac
	shift 2
done

if [ -n "$dbx" ]; then
	! $allow_empty_dbx || die "choose one of --dbx-esl or --allow-empty-dbx"
	dbx_arg=(--dbx "$dbx")
else
	$allow_empty_dbx || die "--dbx-esl is required (or explicitly pass --allow-empty-dbx)"
	printf 'provision-prod-ca: WARNING: enrolling an empty DBX can clear firmware revocations\n' >&2
	dbx_arg=(--allow-empty-dbx)
fi

for tool in openssl python3 cert-to-efi-sig-list sign-efi-sig-list; do
	command -v "$tool" >/dev/null || die "$tool is not on PATH (EFI tools are provided by efitools)"
done

[[ $(openssl req -help 2>&1) == *-not_after* ]] || die "OpenSSL 3.4 or newer is required (Debian 13 has it)"

[[ $org != *[[:cntrl:]]* ]] || die "organization contains a control character"
subject_org=${org//\\/\\\\}
subject_org=${subject_org//\//\\/}
subject_org=${subject_org//+/\\+}

parent=$(cd "$(dirname -- "$ca_dir")" && pwd -P) || die "CA directory parent must already exist"
name=$(basename -- "$ca_dir")
case "$name" in / | . | ..) die "invalid CA directory" ;; esac
ca_dir=$parent/$name
if [ -e "$ca_dir" ] || [ -L "$ca_dir" ]; then
	$force || die "$ca_dir already exists (use --force only if no node depends on it)"
	[ ! -L "$ca_dir" ] && [ -d "$ca_dir" ] && [ -f "$ca_dir/FINGERPRINTS" ] \
		|| die "refusing to replace a directory without a production CA bundle"
fi

scratch=$(mktemp -d -- "$parent/.$name.XXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
stage=$scratch/bundle
files=$stage/files
keys=$stage/certs
updates=$keys/efi/updates
mkdir -p "$files" "$keys/cas" "$updates"
config=$stage/openssl.conf
cat > "$config" <<'EOF'
[req]
distinguished_name = dn
utf8 = yes
[dn]
[v3_ca]
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
basicConstraints = critical, CA:true
keyUsage = critical, digitalSignature, cRLSign, keyCertSign
[v3_uefi]
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
[v3_plain]
EOF

issue() {
	local name=$1 label=$2 key=$3 issuer=$4 extensions=$5 digest=$6 out=$7 serial issuer_key
	serial=$(openssl rand -hex 16)
	local subject="/CN=$subject_org - $label/O=$subject_org"
	if [ "$name" = "$issuer" ]; then
		openssl req -new -x509 -config "$config" -extensions "$extensions" -subj "$subject" \
			"$digest" -key "$key" -not_after "$end" -set_serial "0x$serial" -out "$out"
	else
		openssl req -new -config "$config" "$digest" -key "$key" -subj "$subject" -out "$stage/request.csr"
		issuer_key=$keys/cas/$issuer.key
		openssl x509 -req -in "$stage/request.csr" -extfile "$config" -extensions "$extensions" \
			"$digest" -CA "$files/$issuer.crt" -CAkey "$issuer_key" \
			-not_after "$end" -set_serial "0x$serial" -out "$out"
	fi
}

make_ca() {
	local name=$1 label=$2
	openssl ecparam -name secp384r1 -genkey -noout -out "$keys/cas/$name.key"
	issue "$name" "$label" "$keys/cas/$name.key" root-E1 v3_ca -sha384 "$files/$name.crt"
}

make_uefi_cert() {
	local name=secureboot-$1 label=$2 output=$3
	openssl genrsa -out "$keys/$name.key" 2048
	issue "$name" "Secure Boot $label" "$keys/$name.key" secureboot-E1 v3_uefi -sha256 "$output/$name.crt"
}

add_to_esl() {
	cert-to-efi-sig-list -g "$owner" "$1" "$stage/entry.esl"
	cat "$stage/entry.esl" >> "$2"
}

sign_var() {
	local var=$1 signer=secureboot-$2 esl=$3 auth=$4
	shift 4
	sign-efi-sig-list "$@" -c "$files/$signer.crt" -k "$keys/$signer.key" "$var" "$esl" "$auth" >/dev/null
}

make_ca root-E1 'Root E1'
make_ca secureboot-E1 'Secure Boot E1'
make_ca update-E1 'Update E1'
make_ca hotfix-E1 'Hotfix E1'
make_ca support-E1 'Support E1'
# publish-build.sh signs the update index with this one.
openssl ecparam -name secp384r1 -genkey -noout -out "$keys/update-E1.key"
issue update-signing 'Update Signing E1' "$keys/update-E1.key" update-E1 v3_plain -sha384 "$keys/update-E1.crt"
make_uefi_cert PK-R1 'PK R1' "$files"
make_uefi_cert KEK-R1 'KEK R1' "$files"
make_uefi_cert KEK-R2 'KEK R2' "$files"
make_uefi_cert DB-1-R1 'DB-1 R1' "$files"
make_uefi_cert DB-2-R1 'DB-2 R1' "$files"
make_uefi_cert DB-3-R1 'DB-3 R1' "$updates"

for cert in "$files"/secureboot-*-R[12].crt; do
	openssl x509 -in "$cert" -outform DER -out "${cert%.crt}.der"
done

add_to_esl "$files/secureboot-PK-R1.crt" "$stage/PK.esl"
for cert in "$files"/secureboot-KEK-*.crt; do add_to_esl "$cert" "$stage/KEK.esl"; done
for cert in "$files"/secureboot-DB-*.crt; do add_to_esl "$cert" "$stage/DB.esl"; done
cp -- "$ms_2011" "$files/ms-uefi-2011.crt"
add_to_esl "$files/ms-uefi-2011.crt" "$stage/DB.esl"
if [ -n "$ms_2023" ]; then
	cp -- "$ms_2023" "$files/ms-uefi-2023.crt"
	add_to_esl "$files/ms-uefi-2023.crt" "$stage/DB.esl"
fi
for index in "${!extra_db[@]}"; do
	cert=$files/extra-db-$((index + 1)).crt
	cp -- "${extra_db[index]}" "$cert"
	add_to_esl "$cert" "$stage/DB.esl"
done

python3 "$here/prod-ca.py" prepare "$stage" "${dbx_arg[@]}"
sign_var PK PK-R1 "$stage/PK.esl" "$files/PK.auth"
sign_var KEK PK-R1 "$stage/KEK.esl" "$files/KEK.auth"
sign_var db KEK-R1 "$stage/DB.esl" "$files/DB.auth"
sign_var dbx KEK-R1 "$stage/DBX.esl" "$files/DBX.auth"

openssl x509 -in "$updates/secureboot-DB-3-R1.crt" -outform DER -out "$updates/secureboot-DB-3-R1.der"
fingerprint=$(sha256sum < "$updates/secureboot-DB-3-R1.der")
fingerprint=${fingerprint%% *}
add_to_esl "$updates/secureboot-DB-3-R1.crt" "$updates/db_${fingerprint^^}.esl"
sign_var db KEK-R1 "$updates/db_${fingerprint^^}.esl" "$updates/db_${fingerprint^^}.auth" -a

rm -- "$stage/"*.esl "$stage/request.csr" "$config"
python3 "$here/prod-ca.py" check "$stage"
chmod 0700 "$stage"
chmod -R go-rwx "$stage"

if [ -d "$ca_dir" ]; then
	$force && [ ! -L "$ca_dir" ] && [ -f "$ca_dir/FINGERPRINTS" ] || die "$ca_dir appeared during provisioning"
	backup=$parent/.$name.replaced-$(date -u +%Y%m%dT%H%M%SZ)-$$
	chmod 0700 "$ca_dir"
	chmod -R go-rwx "$ca_dir"
	mv -T --update=none-fail --no-copy -- "$stage" "$backup"
	mv -T --exchange --no-copy -- "$backup" "$ca_dir"
	printf 'provision-prod-ca: preserved replaced CA at %s\n' "$backup" >&2
else
	mv -T --update=none-fail --no-copy -- "$stage" "$ca_dir"
fi
printf 'provision-prod-ca: created %s\n' "$ca_dir" >&2
cat "$ca_dir/FINGERPRINTS"
