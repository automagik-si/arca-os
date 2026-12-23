#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

repo=$(cd "$(dirname "$0")/../../.." && pwd)
for tool in openssl python3 cert-to-efi-sig-list cert-to-efi-hash-list sign-efi-sig-list; do
	command -v "$tool" >/dev/null || { printf 'Required tool missing: %s\n' "$tool" >&2; exit 1; }
done

tmp=$(mktemp -d)
memory=$(mktemp -d /dev/shm/prod-ca-test.XXXXXXXX)
trap 'chmod -R u+w "$tmp"; rm -rf -- "$tmp" "$memory"' EXIT
unset ARCA_PROD_CA_FINGERPRINTS
scratch=$tmp/checkout
mkdir -p "$scratch/scripts/arca" "$scratch/incus-osd/certs"
touch "$scratch/Makefile" "$scratch/incus-osd/go.mod"
printf '%s\n' '[Output]' 'ImageId=arca-os' > "$scratch/mkosi.conf"
cp "$repo"/scripts/arca/{provision-prod-ca.sh,inject-prod-ca.sh,prod-ca.py,build.sh,autopublish.sh,publish-build.sh,release-tree.sh,release-sums.sh} "$scratch/scripts/arca/"
cp -a "$repo/scripts/test" "$scratch/scripts/"
cd "$tmp"

ca="$tmp/production CA"
provision=$scratch/scripts/arca/provision-prod-ca.sh
inject=$scratch/scripts/arca/inject-prod-ca.sh
build=$scratch/scripts/arca/build.sh
publish=$scratch/scripts/arca/publish-build.sh
release=$scratch/scripts/arca/release-tree.sh
autopublish=$scratch/scripts/arca/autopublish.sh
sums=$scratch/scripts/arca/release-sums.sh
ms_2011=$scratch/scripts/test/dbx/MicCorUEFCA2011_2011-06-27.crt
ms_2023=$tmp/ms-2023.crt
extra=$tmp/extra.crt
pin=$tmp/trusted.FINGERPRINTS
revocations=$scratch/scripts/test/dbx/revoked-efi-binary.esl
artifacts=$tmp/artifacts
sed -i "s|=/srv/artifacts/os$|=$artifacts|" "$build" "$publish" "$release"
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
refused '--dbx-esl is required' "$provision"
refused 'Microsoft UEFI CA 2023 fingerprint mismatch' \
	"$provision" --ca-dir "$tmp/wrong-2023" --ms-uefi-2023-cert "$ms_2023" --dbx-esl "$revocations"
runs "$provision" --org 'Arca + São / Lab' --extra-db-cert "$ms_2023" --extra-db-cert "$extra" --dbx-esl "$revocations"
cp "$ca/FINGERPRINTS" "$pin"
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
[ -s PK.esl ] && [ -s KEK.esl ] && [ -s DB.esl ] && [ -s DBX.esl ] || fail "unexpected EFI variable payloads"
cmp DBX.esl "$revocations"
pass 'production tree, permissions, SKIs and EFI variables'

mapfile -t issued < <(find "$ca" -name '*.crt' ! -name 'ms-uefi-*' ! -name 'extra-db-*')
[ "${#issued[@]}" = 12 ] || fail "expected 12 issued certificates, found ${#issued[@]}"
for cert in "${issued[@]}"; do
	[ "$(openssl x509 -in "$cert" -noout -enddate -dateopt iso_8601)" = 'notAfter=2049-12-31 23:59:59Z' ] \
		|| fail "wrong end date: $cert"
	[ "$(openssl asn1parse -in "$cert" | grep -c UTCTIME)" = 2 ] || fail "a date is not in the two-digit form: $cert"
done
update=$ca/certs/update-E1
openssl x509 -in "$update.crt" -noout -subject -nameopt utf8 | grep -Fq 'CN=Arca + São / Lab - Update Signing E1'
openssl pkey -in "$update.key" -noout -text 2>/dev/null | grep -Fq 'NIST CURVE: P-384' || fail 'update signing key type'
cmp <(openssl pkey -in "$update.key" -pubout) <(openssl x509 -in "$update.crt" -noout -pubkey)
runs openssl verify -trusted "$ca/files/root-E1.crt" -untrusted "$ca/files/update-E1.crt" "$update.crt"
echo '{}' > index.json
openssl smime -text -sign -signer "$update.crt" -inkey "$update.key" -certfile "$ca/files/update-E1.crt" -in index.json -out index.sjson
runs openssl smime -verify -text -partial_chain -CAfile "$ca/files/update-E1.crt" -in index.sjson
pass 'every certificate ends on 2049-12-31, and the Update CA has its signing certificate'

key=$ca/certs/secureboot-DB-1-R1.key
mv "$key" plain.key
for form in '' -traditional; do
	openssl pkey -in plain.key -aes-256-cbc -passout pass:fixture $form -out "$key"
	refused 'secureboot-DB-1-R1.key has a passphrase' "$inject" --check --expect-fingerprints "$pin"
done
mv plain.key "$key"
pass 'a DB-1 key with a passphrase stops with a clear sentence'

# The stage holds a plain copy of the key.
mkdir "$tmp/spy"
printf '#!/bin/sh\nstat -f -c %%T "$3" > "%s"\necho "$3" >> "%s"\nexec %s "$@"\n' "$tmp/stage" "$tmp/stage" "$(command -v python3)" > "$tmp/spy/python3"
chmod +x "$tmp/spy/python3"
for dir in /var/tmp "$memory"; do
	runs env TMPDIR="$dir" PATH="$tmp/spy:$PATH" "$inject" --check --expect-fingerprints "$pin"
	[ "$(head -1 "$tmp/stage")" = tmpfs ] || fail "the key was copied to a disk with TMPDIR=$dir"
	[ ! -e "$(tail -1 "$tmp/stage")" ] || fail 'the check left its copy of the key'
done
[[ $(tail -1 "$tmp/stage") == "$memory"/* ]] || fail 'the check does not use the memory of its caller'
pass 'the check keeps its copy of the key in memory'

# A CA of the past, and two on either side of the day the warning starts.
dated_ca() {
	local dir=$1 from=$2 until=$3
	sed "s/-not_after \"\$end\"/-not_before $from -not_after $until/" "$provision" > "${provision%.sh}-dated.sh"
	chmod +x "${provision%.sh}-dated.sh"
	runs "${provision%.sh}-dated.sh" --ca-dir "$dir" --dbx-esl "$revocations"
	cp "$dir/FINGERPRINTS" "$dir.pin"
}
dated_check() { "$inject" --check --ca-dir "$1" --expect-fingerprints "$1.pin"; }
warning='WARNING: the certificates of the production CA end'
dated_ca "$tmp/past" 20200101000000Z 20240131235959Z
runs dated_check "$tmp/past"
grep -Fq "${warning}ed on 2024-01-31" "$tmp/output" || fail 'no warning after the end'
dated_ca "$tmp/soon" 20200101000000Z "$(date -u -d '+729 days' +%Y%m%d%H%M%SZ)"
runs dated_check "$tmp/soon"
grep -Fq "$warning on $(date -u -d '+729 days' +%Y-%m-%d)" "$tmp/output" || fail 'no warning two years before the end'
dated_ca "$tmp/later" 20200101000000Z "$(date -u -d '+733 days' +%Y%m%d%H%M%SZ)"
runs dated_check "$tmp/later"
! grep -Fq WARNING "$tmp/output" || fail 'a warning more than two years before the end'

# Every other check stays strict after the end.
refused 'trusted FINGERPRINTS does not match' "$inject" --check --ca-dir "$tmp/past" --expect-fingerprints "$tmp/soon.pin"
mv "$tmp/past/certs/secureboot-DB-1-R1.key" plain.key
cp "$tmp/soon/certs/secureboot-DB-1-R1.key" "$tmp/past/certs/"
refused 'private key does not match its certificate' dated_check "$tmp/past"
mv plain.key "$tmp/past/certs/secureboot-DB-1-R1.key"
# The same key and name from another Root CA. No pin holds the Hotfix CA, so only its chain gives it away.
printf '%s\n' 'subjectKeyIdentifier = hash' 'basicConstraints = critical, CA:true' > strange.conf
openssl req -new -key "$tmp/past/certs/cas/hotfix-E1.key" -subj '/CN=Arca OS - Hotfix E1/O=Arca OS' -out strange.csr
openssl x509 -req -in strange.csr -extfile strange.conf -CA "$tmp/soon/files/root-E1.crt" -CAkey "$tmp/soon/certs/cas/root-E1.key" \
	-set_serial 7 -not_after 20491231235959Z -out "$tmp/past/files/hotfix-E1.crt" 2>/dev/null
refused 'verify failed' dated_check "$tmp/past"
pass 'the end date warns and never stops a build, and every other check stays strict after it'

for cert in "$ca/files/secureboot-DB-1-R1.crt" "$ca/files/secureboot-DB-2-R1.crt" "$ms_2011" "$ms_2023" "$extra"; do
	openssl x509 -in "$cert" -outform DER -out "$tmp/cert.der"
	python3 -c 'from pathlib import Path; assert Path("cert.der").read_bytes() in Path("DB.esl").read_bytes()'
done
grep -Eq '^extra_db_1_sha256=[A-F0-9]{64}$' "$ca/FINGERPRINTS"
refused 'Microsoft UEFI CA 2011 fingerprint mismatch' \
	"$provision" --ca-dir "$tmp/wrong-2011" --ms-uefi-2011-cert "$extra" --dbx-esl "$revocations"
pass 'DB includes Arca, pinned Microsoft 2011 and extra signers; rejects spoofed Microsoft 2023'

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
refused 'DBX would revoke extra-db-1' "$provision" --ca-dir "$tmp/hostile" \
	--extra-db-cert "$ms_2023" --dbx-esl ms-2023-tbs.esl
printf 'short EFI list' > malformed.esl
refused 'truncated EFI signature list' "$provision" --ca-dir "$tmp/malformed" --dbx-esl malformed.esl

cp "$ca/files/DBX.auth" backup.auth
sign_dbx() {
	local bundle=$1 esl=$2
	sign-efi-sig-list -c "$bundle/files/secureboot-KEK-R1.crt" -k "$bundle/certs/secureboot-KEK-R1.key" \
		dbx "$esl" "$bundle/files/DBX.auth" >/dev/null
}
sign_dbx "$ca" ms-hash.esl
refused 'DBX would revoke ms-uefi-2011' "$inject" --check --expect-fingerprints "$pin"
for cert in "$ca/files/root-E1.crt" "$ca/files/secureboot-E1.crt" "$ca/certs/efi/updates/secureboot-DB-3-R1.crt"; do
	cert-to-efi-sig-list "$cert" chain-revocation.esl
	sign_dbx "$ca" chain-revocation.esl
	name=$(basename "$cert" .crt)
	refused "DBX would revoke $name" "$inject" --check --expect-fingerprints "$pin"
done
: > empty.esl
sign_dbx "$ca" empty.esl
refused 'empty DBX requires an explicit opt-in' "$inject" --check --expect-fingerprints "$pin"
mv backup.auth "$ca/files/DBX.auth"
pass 'DBX verification rejects empty replacements and revocation of trusted signers, chain CAs and staged DB-3'

empty=$tmp/empty-ca
runs "$provision" --ca-dir "$empty" --allow-empty-dbx
grep -Fq 'WARNING: enrolling an empty DBX' "$tmp/output" || fail 'no empty DBX warning'
grep -Fxq 'dbx_mode=empty_opt_in' "$empty/FINGERPRINTS"
extract_esl "$empty/files/DBX.auth" empty.esl
[ ! -s empty.esl ] || fail 'unexpected ESL in the empty DBX'
cp "$empty/FINGERPRINTS" "$tmp/empty-pin"
runs env ARCA_PROD_CA_FINGERPRINTS="$tmp/empty-pin" "$inject" --check --ca-dir "$empty"
sed -i '/^dbx_mode=empty_opt_in$/d' "$tmp/empty-pin"
refused 'trusted FINGERPRINTS does not match' "$inject" --check --ca-dir "$empty" --expect-fingerprints "$tmp/empty-pin"
pass 'empty DBX requires explicit provisioning and a matching external opt-in'

refused 'a trusted pin file is required' "$inject" --check
cp "$pin" "$ca/local-copy"
ln "$ca/FINGERPRINTS" "$tmp/hardlink"
ln -s "$pin" "$tmp/symlink"
refused 'outside the CA directory' "$inject" --check --expect-fingerprints "$ca/FINGERPRINTS"
refused 'outside the CA directory' "$inject" --check --expect-fingerprints "$ca/local-copy"
refused 'outside the CA directory' "$inject" --check --expect-fingerprints "$tmp/hardlink"
refused 'regular file without a symlink' "$inject" --check --expect-fingerprints "$tmp/symlink"
refused 'already exists' "$provision" --dbx-esl "$revocations"
refused 'DBX would revoke ms-uefi-2011' "$provision" --force --dbx-esl ms-revocation.esl
cmp "$pin" "$ca/FINGERPRINTS"
old_root=$(sha256sum < "$ca/certs/cas/root-E1.key")
sign-efi-sig-list -a -c "$extra" -k "$tmp/fixture.key" dbx \
	"$revocations" vendor.bin >/dev/null
runs "$provision" --force --ca-dir "$ca" --dbx-esl vendor.bin
backup=$(sed -n 's/^provision-prod-ca: preserved replaced CA at //p' "$tmp/output")
[[ $backup == "$tmp/.production CA.replaced-"* ]] || fail 'backup path was not reported'
[ "$(stat -c %a "$backup")" = 700 ] || fail 'backup permissions'
[ "$(sha256sum < "$backup/certs/cas/root-E1.key")" = "$old_root" ] || fail 'old Root CA key was lost'
[ -z "$(find "$backup" -type f -name '*.key' -perm /077 -print)" ] || fail 'backup key permissions'
cmp "$pin" "$backup/FINGERPRINTS"
refused 'trusted FINGERPRINTS does not match' "$inject" --check --expect-fingerprints "$pin"
extract_esl "$ca/files/DBX.auth" DBX.esl
cmp DBX.esl "$revocations"
pass 'force backs up old keys, imports the vendor ESL, and the old pin rejects the replacement CA'

cp "$ca/FINGERPRINTS" "$pin"
export ARCA_PROD_CA_FINGERPRINTS=$pin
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
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/pigz"
printf '#!/bin/sh\nexit 0\n' > "$scratch/scripts/arca/build-arca.sh"
cat > "$tmp/bin/make" <<'EOF'
#!/usr/bin/env bash
set -eu
[ -s mkosi.key ] && [ -s mkosi.crt ]
[ -s mkosi.images/base/mkosi.extra/boot/EFI/mkosi.der ]
if [ "${FAIL_MAKE:-0}" = 1 ]; then
	echo 'simulated make failure' >&2
	exit 1
fi
mkdir -p mkosi.output/base/usr/share/{arca-wifi,arca-gpu} test
printf 'fixture\n' > mkosi.output/base/usr/share/arca-wifi/firmware.txt
printf 'fixture\n' > mkosi.output/base/usr/share/arca-gpu/firmware.txt
touch mkosi.output/arca-os_202612070001.{efi,raw} test/metadata.tar.xz
python3 - <<'PY'
from pathlib import Path
import struct

image = bytearray(1152)
struct.pack_into("<I", image, 1024, 0xe0f5e1e2)
struct.pack_into("<B", image, 1036, 12)
struct.pack_into("<I", image, 1060, 1)
Path("mkosi.output/arca-os_202612070001.usr-fixture.raw").write_bytes(image)
PY
EOF
chmod +x "$tmp"/bin/* "$scratch/scripts/arca/build-arca.sh"
export PATH=$tmp/bin:$PATH
refused 'production builds require a trusted pin file' env -u ARCA_PROD_CA_FINGERPRINTS "$build" --ca prod
refused 'no production CA' env ARCA_PROD_CA_DIR="$tmp/absent" "$build" --ca prod
clean_build_keys() {
	local path
	for path in certs mkosi.key mkosi.crt mkosi.images/base/mkosi.extra/boot/EFI/mkosi.der; do
		[ ! -e "$scratch/$path" ] && [ ! -L "$scratch/$path" ] || fail "build left $path behind"
	done
}
refused 'simulated make failure' env FAIL_MAKE=1 ARCA_CA_MODE=prod "$build"
clean_build_keys
runs env -u ARCA_PROD_CA_FINGERPRINTS "$build" --ca prod --prod-fingerprints "$(basename "$pin")"
clean_build_keys
version=202612070001
src=$artifacts/$version
sha=$(sha256sum < "$ca/files/update-E1.crt")
printf 'ca_mode=prod\nupdate_ca_sha256=%s\n' "${sha%% *}" > expected.info
cmp expected.info "$src/ca.info"
runs "$sums" check "$src" "$src/ca.info"
pass 'build requires a trusted pin, records checksummed CA metadata and cleans signing material on success and failure'

test_ca=$tmp/test-ca
mkdir -p "$test_ca/files" "$tmp/tree/$version"
cp "$extra" "$test_ca/files/update-E1.crt"
export ARCA_TEST_CA_DIR=$test_ca
printf '{"updates":[]}\n' > "$tmp/tree/index.json"
printf '{"changes":[]}\n' > "$tmp/notes.json"
test_publish=( "$publish" --version "$version" --out "$tmp/published" )
test_release=( "$release" --tree "$tmp/tree" notes --version "$version" --file "$tmp/notes.json" )
refused 'ca.info does not identify a test CA build' "${test_publish[@]}"
refused 'ca.info does not identify a test CA build' "${test_release[@]}"
printf '{"updates":[{"version":"%s"}]}\n' "$version" > "$tmp/tree/index.json"
refused 'ca.info does not identify a test CA build' "$release" --tree "$tmp/tree" prune --remove 202612060001
chmod u+w "$src" "$src/ca.info"
sed -i 's/ca_mode=prod/ca_mode=test/' "$src/ca.info"
refused 'changed after the build: ca.info' "${test_publish[@]}"
runs "$sums" write "$src"
refused 'ca.info Update CA does not match the signing CA' "${test_publish[@]}"
refused 'ca.info Update CA does not match the signing CA' "${test_release[@]}"
chmod u+w "$src"
rm "$src/ca.info"
refused 'missing the ca.info listed in SHA256SUMS' "${test_publish[@]}"
sha=$(sha256sum < "$test_ca/files/update-E1.crt")
printf 'ca_mode=test\nupdate_ca_sha256=%s\n' "${sha%% *}" > "$src/ca.info"
runs "$sums" write "$src"
runs "$sums" check-test-ca "$src" "$test_ca/files/update-E1.crt"
chmod u+w "$src"
rm "$src/ca.info"
runs "$sums" write "$src"
runs "$sums" check-test-ca "$src" "$test_ca/files/update-E1.crt"
[ ! -e "$tmp/published" ] && [ ! -e "$tmp/tree/$version/notes.json" ] || fail 'a refused build changed the tree'
for options in '--ca prod' '--ca=prod' 'ARCA_CA_MODE=prod'; do
	printf 'BUILD_ARGS=%s\n' "$options" > autopublish.conf
	refused 'automated publishing signs with the test Update CA' "$autopublish" --config autopublish.conf --dry-run
done
: > autopublish.conf
refused 'automated publishing signs with the test Update CA' env ARCA_CA_MODE=prod "$autopublish" --config autopublish.conf --dry-run
pass 'test publishing rejects production, mismatched and tampered CA metadata; autopublish refuses production mode'
