#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

repo=$(cd "$(dirname "$0")/../../.." && pwd)
for tool in openssl python3 cert-to-efi-sig-list cert-to-efi-hash-list sign-efi-sig-list; do
	command -v "$tool" >/dev/null || { printf 'Required tool missing: %s\n' "$tool" >&2; exit 1; }
done

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
scratch=$tmp/checkout
mkdir -p "$scratch/scripts/arca" "$scratch/incus-osd/certs"
touch "$scratch/Makefile"
printf '%s\n' '[Output]' 'ImageId=arca-os' > "$scratch/mkosi.conf"
cp "$repo"/scripts/arca/{provision-prod-ca.sh,inject-prod-ca.sh,prod-ca.py,build.sh} "$scratch/scripts/arca/"
cp -a "$repo/scripts/test" "$scratch/scripts/"
cd "$tmp"

ca="$tmp/production CA"
provision=$scratch/scripts/arca/provision-prod-ca.sh
inject=$scratch/scripts/arca/inject-prod-ca.sh
build=$scratch/scripts/arca/build.sh
ms_2011=$scratch/scripts/test/dbx/MicCorUEFCA2011_2011-06-27.crt
ms_2023=$tmp/ms-2023.crt
extra=$tmp/extra.crt
export ARCA_PROD_CA_DIR=$ca
export ARCA_CA_MODE=test

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'PASS: %s\n' "$*"; }
runs() { "$@" > "$tmp/output" 2>&1 || { cat "$tmp/output" >&2; fail "$*"; }; }
refused() {
	local why=$1 status=0
	shift
	"$@" > "$tmp/output" 2>&1 || status=$?
	if [ "$status" != 1 ] || ! grep -Fq -- "$why" "$tmp/output"; then
		cat "$tmp/output" >&2
		fail "expected exit 1 and '$why', got exit $status: $*"
	fi
}

test_certificate() {
	openssl req -x509 -newkey rsa:2048 -noenc -days 2 -subj "/CN=$1" -keyout "$tmp/fixture.key" -out "$2" 2>/dev/null
}

extract_esl() {
	python3 - "$1" "$2" <<'PY'
from pathlib import Path
from struct import unpack_from
import sys

auth = Path(sys.argv[1]).read_bytes()
length, revision, kind = unpack_from("<IHH", auth, 16)
assert revision == 0x0200 and kind == 0x0EF1
assert 40 < 16 + length <= len(auth)
Path(sys.argv[2]).write_bytes(auth[16 + length:])
PY
}

test_certificate 'Microsoft Corporation UEFI CA 2023' "$ms_2023"
test_certificate 'Additional EFI signer' "$extra"
runs "$provision" --org 'Arca + São / Lab' --ms-uefi-2023-cert "$ms_2023" --extra-db-cert "$extra"
openssl x509 -in "$ca/files/root-E1.crt" -subject -noout -nameopt utf8 | grep -Fq 'CN=Arca + São / Lab - Root E1'
[ "$(stat -c %a "$ca")" = 700 ] || fail "production directory permissions"
[ -z "$(find "$ca" -type f -name '*.key' -perm /077 -print)" ] || fail "private key permissions"
for cert in root-E1 secureboot-E1 update-E1 hotfix-E1 support-E1 secureboot-PK-R1 \
	secureboot-KEK-R1 secureboot-KEK-R2 secureboot-DB-1-R1 secureboot-DB-2-R1; do
	ski=$(openssl x509 -in "$ca/files/$cert.crt" -noout -ext subjectKeyIdentifier | tail -1 | tr -d ' :\r' | tr 'A-F' 'a-f')
	[[ $ski =~ ^[0-9a-f]{40}$ ]] || fail "invalid SKI for $cert"
	grep -Fxq -- "$ski" "$ca/files/production-cert-subject-key-ids.txt" || fail "missing SKI for $cert"
done
[ "$(wc -l < "$ca/files/production-cert-subject-key-ids.txt")" = 10 ] || fail "unexpected number of SKIs"
[ -s "$ca/FINGERPRINTS" ] || fail "missing fingerprints"
test -s "$ca/certs/efi/updates/secureboot-DB-3-R1.crt"
rotation=("$ca"/certs/efi/updates/db_*.auth)
[ "${#rotation[@]}" = 1 ] && [ -s "${rotation[0]}" ] || fail "missing DB-3 rotation update"
for var in PK KEK DB DBX; do extract_esl "$ca/files/$var.auth" "$tmp/$var.esl"; done
[ -s PK.esl ] && [ -s KEK.esl ] && [ -s DB.esl ] && [ ! -s DBX.esl ] || fail "unexpected EFI variable payloads"
pass 'production tree, permissions, SKIs and EFI variables'

for cert in "$ca/files/secureboot-DB-1-R1.crt" "$ca/files/secureboot-DB-2-R1.crt" "$ms_2011" "$ms_2023" "$extra"; do
	openssl x509 -in "$cert" -outform DER -out "$tmp/cert.der"
	python3 -c 'from pathlib import Path; assert Path("cert.der").read_bytes() in Path("DB.esl").read_bytes()'
done
grep -Eq '^ms_uefi_2023_sha256=[A-F0-9]{64}$' "$ca/FINGERPRINTS"
grep -Eq '^extra_db_1_sha256=[A-F0-9]{64}$' "$ca/FINGERPRINTS"
refused 'expected certificate CN=Microsoft Corporation UEFI CA 2023' \
	"$provision" --ca-dir "$tmp/wrong-2023" --ms-uefi-2023-cert "$extra"
refused 'Microsoft UEFI CA 2011 fingerprint mismatch' \
	"$provision" --ca-dir "$tmp/wrong-2011" --ms-uefi-2011-cert "$extra"
pass 'DB includes both Arca and Microsoft signers, plus the extra signer'

cert-to-efi-sig-list "$ms_2011" ms-revocation.esl
openssl x509 -in "$ms_2011" -outform DER -out ms-2011.der
python3 - <<'PY'
from hashlib import sha256
from pathlib import Path
from struct import pack
from uuid import UUID

digest = sha256(Path("ms-2011.der").read_bytes()).digest()
kind = UUID("c1c41626-504c-4092-aca9-41f936934328")
Path("ms-hash.esl").write_bytes(kind.bytes_le + pack("<III", 76, 0, 48) + bytes(16) + digest)
PY
for esl in ms-revocation.esl ms-hash.esl; do
	refused 'DBX would revoke ms-uefi-2011' "$provision" --ca-dir "$tmp/hostile" --dbx-esl "$esl"
	[ ! -e "$tmp/hostile" ] || fail "a refused DBX left a CA directory behind"
done
cert-to-efi-hash-list -s 384 "$ms_2023" ms-2023-tbs.esl
refused 'DBX would revoke ms-uefi-2023' "$provision" --ca-dir "$tmp/hostile" \
	--ms-uefi-2023-cert "$ms_2023" --dbx-esl ms-2023-tbs.esl
printf 'short EFI list' > malformed.esl
refused 'truncated EFI signature list' "$provision" --ca-dir "$tmp/malformed" --dbx-esl malformed.esl

cp "$ca/files/DBX.auth" backup.auth
sign-efi-sig-list -c "$ca/files/secureboot-KEK-R1.crt" -k "$ca/certs/secureboot-KEK-R1.key" \
	dbx ms-hash.esl "$ca/files/DBX.auth" >/dev/null
refused 'DBX would revoke ms-uefi-2011' "$inject" --check
mv backup.auth "$ca/files/DBX.auth"
pass 'provision and injection refuse protected DBX entries'

cp "$ca/FINGERPRINTS" fingerprints
refused 'already exists' "$provision"
refused 'DBX would revoke ms-uefi-2011' "$provision" --force --dbx-esl ms-revocation.esl
cmp fingerprints "$ca/FINGERPRINTS"
sign-efi-sig-list -a -c "$extra" -k "$tmp/fixture.key" dbx \
	"$scratch/scripts/test/dbx/revoked-efi-binary.esl" vendor.bin >/dev/null
runs "$provision" --force --ca-dir "$ca" --dbx-esl vendor.bin
if cmp -s fingerprints "$ca/FINGERPRINTS"; then fail '--force did not replace the CA'; fi
extract_esl "$ca/files/DBX.auth" DBX.esl
cmp DBX.esl "$scratch/scripts/test/dbx/revoked-efi-binary.esl"
pass 'refuses overwrite and atomically replaces with --force, importing the vendor ESL'

runs "$inject" --check
[ ! -e "$scratch/mkosi.crt" ] && [ ! -e "$scratch/certs" ] || fail "--check modified the checkout"
cp "$ca/FINGERPRINTS" fingerprints
sed -i 's/^update_ca_sha256=./update_ca_sha256=Z/' "$ca/FINGERPRINTS"
refused 'FINGERPRINTS does not match' "$inject" --check
mv fingerprints "$ca/FINGERPRINTS"

cp "$ca/files/DB.auth" backup.auth
printf '\377' >> "$ca/files/DB.auth"
refused 'DB.auth has an invalid signature' "$inject" --check
cert-to-efi-sig-list "$ca/files/secureboot-DB-1-R1.crt" incomplete-db.esl
sign-efi-sig-list -c "$ca/files/secureboot-KEK-R1.crt" -k "$ca/certs/secureboot-KEK-R1.key" \
	db incomplete-db.esl "$ca/files/DB.auth" >/dev/null
refused 'db certificate entries do not match' "$inject" --check
rm "$ca/files/DB.auth"
refused 'missing files' "$inject" --check
mv backup.auth "$ca/files/DB.auth"

runs "$inject" --ca-dir "$ca"
cmp "$scratch/mkosi.crt" "$ca/files/secureboot-DB-1-R1.crt"
cmp "$scratch/mkosi.key" "$ca/certs/secureboot-DB-1-R1.key"
cmp "$scratch/mkosi.images/base/mkosi.extra/boot/EFI/mkosi.der" "$ca/files/secureboot-DB-1-R1.der"
diff -r "$scratch/incus-osd/certs/files" "$ca/files"
[ "$(find "$scratch/certs" -name '*.key' -printf '%f\n')" = secureboot-DB-1-R1.key ] \
	|| fail "checkout received offline keys"
pass 'inject checks pins and signed files before installing only build material'

status=0
"$build" --help > "$tmp/output" 2>&1 || status=$?
[ "$status" = 2 ] || fail "unexpected exit $status for build help"
grep -Fq -- '--ca <test|prod>' "$tmp/output" || fail "build help omits --ca"
refused 'invalid CA mode' "$build" --ca invalid
mkdir "$tmp/bin"
printf '#!/bin/sh\necho 0\n' > "$tmp/bin/id"
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/mkosi"
chmod +x "$tmp/bin/id" "$tmp/bin/mkosi"
refused 'no production CA' env PATH="$tmp/bin:$PATH" ARCA_PROD_CA_DIR="$tmp/absent" "$build" --ca prod
pass 'build CA selection and fail-closed production mode'
