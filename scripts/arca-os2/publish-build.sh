#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
umask 077

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
# shellcheck source=scripts/arca-os2/common.sh
source "$here/common.sh"

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    echo "Usage: $0 BUILD_DIR TREE testing|stable ED25519_PRIVATE_KEY [--with-image]"
    exit 0
fi
[[ $# == 4 || ( $# == 5 && $5 == --with-image ) ]] ||
    die "usage: $0 BUILD_DIR TREE testing|stable ED25519_PRIVATE_KEY [--with-image]"
with_image=${5:-}
build=$(realpath -e "$1")
tree=$(realpath -m "$2")
channel=$3
edkey=$(realpath -e "$4")
[[ $channel == testing || $channel == stable ]] || die 'use the testing or stable channel'
[[ $edkey != "$repo/"* && $tree != "$repo/"* && $tree != "$repo" ]] ||
    die 'keep the update tree and signing key outside the checkout'
ca=$(sed -n 's/^ca_mode=//p' "$build/ca.info")
profile=$(sed -n 's/^profile=//p' "$build/ca.info")
version=$(sed -n 's/^image_version=//p' "$build/ca.info")
valid_version "$version" || die 'build metadata has no valid version'
publishable_version "$version" || die "version $version is later than now in UTC, and machines that ran it would take no real release"
[[ $profile == bare-metal ]] || die 'rehearsal images cannot be published'
case "$ca" in
    test) bundle=${ARCA_TEST_CA_DIR:-/srv/arca-test-ca} ;;
    prod) bundle=${ARCA_PROD_CA_DIR:-/srv/arca-prod-ca} ;;
    *) die 'invalid build CA mode' ;;
esac
chain=$bundle/files/update-E1.crt
key=$bundle/certs/update-E1.key
cert=$bundle/certs/update-E1.crt
[[ $(cert_hash "$chain") == "$(sed -n 's/^update_ca_sha256=//p' "$build/ca.info")" ]] ||
    die 'publishing CA does not match the image update trust'
# Machines run the version before this one, so its signer must be a key of that image too. See "Update keys" in the README.
signer=$(openssl pkey -in "$edkey" -pubout -outform DER | sha256sum | cut -d' ' -f1)
grep -qxE "update_(offline_)?ed25519_sha256=$signer" "$build/ca.info" ||
    die 'Ed25519 signer does not match the image update trust'
(cd "$build" && sha256sum -c --quiet SHA256SUMS)
# crun in the image is GPL, so its source is published with every version.
crun_source=ArcaOS_$version.crun-source.tar
[[ -s $build/$crun_source ]] && grep -Eq "^[0-9a-f]{64}  ${crun_source//./\\.}$" "$build/SHA256SUMS" ||
    die "the build has no $crun_source"
# A machine is installed once, so nothing is published that the machines in use could not take, start and leave again.
proof=$build/lifecycle.proof
profiles="$(sed -n 's/^encryption_profile=//p' "$build/ca.info") $(sed -n 's/^secure_boot_profile=//p' "$build/ca.info")"
list=$repo/os2/installed-images
[[ -r $list ]] || die 'cannot read os2/installed-images'
known=() pair='(tpm2|no-tpm2-opt-in) (required|no-secure-boot-opt-in)'
while read -r line || [[ $line ]]; do
    [[ $line && $line != \#* ]] || continue
    [[ $line =~ ^([0-9]{12}\ $pair\ [0-9a-f]{64}|none\ $pair)$ ]] || die "os2/installed-images has a line that is not valid: $line"
    read -r installed encryption secure sum <<<"$line"
    [[ "$encryption $secure" != "$profiles" ]] || known+=("$installed${sum:+ $sum}")
done <"$list"
((${#known[@]})) || die "os2/installed-images names no image with the profiles $profiles: add the one that machines are installed with"
if [[ ${known[*]} == none ]]; then
    printf 'installed=none\n' >"$proof"
else
    [[ -s $proof ]] && grep -qxF "sums=$(sha256sum <"$build/SHA256SUMS" | cut -d' ' -f1)" "$proof" ||
        die 'the build has no lifecycle.proof of its own: run lifecycle-test.py first'
    for image in "${known[@]}"; do
        grep -qxF "upgraded=$image" "$proof" || die "nothing proves that a machine installed with ${image%% *} can take this build and keep its data"
    done
fi
mkdir -p "$tree"
exec 9>"$tree/.publish.lock"
flock -n 9 || die 'another publisher owns this tree'
# Keep each encryption profile on its own tree so an update never changes the disk contract.
encryption=$(sed -n 's/^encryption_profile=//p' "$build/ca.info")
encryption=${encryption:-tpm2}
if [[ ! -e $tree/.encryption-profile ]]; then
    served=$encryption
    [[ ! -e $tree/index.json ]] || served=tpm2
    printf '%s\n' "$served" >"$tree/.encryption-profile"
fi
[[ $(cat "$tree/.encryption-profile") == "$encryption" ]] ||
    die "this tree serves $(cat "$tree/.encryption-profile") images; publish $encryption builds to a separate tree"
# The Secure Boot profile is part of the same contract; trees from before it serve required images.
secure=$(sed -n 's/^secure_boot_profile=//p' "$build/ca.info")
secure=${secure:-required}
if [[ ! -e $tree/.secure-boot-profile ]]; then
    served=$secure
    [[ ! -e $tree/index.json ]] || served=required
    printf '%s\n' "$served" >"$tree/.secure-boot-profile"
fi
[[ $(cat "$tree/.secure-boot-profile") == "$secure" ]] ||
    die "this tree serves $(cat "$tree/.secure-boot-profile") Secure Boot images; publish $secure builds to a separate tree"
work=$(make_workdir publish)
trap 'remove_workdir "$work"' EXIT
export TMPDIR=$work
prefix=ArcaOS_$version
files=("$build/$prefix.efi")
for type in usr-x86-64 usr-x86-64-verity usr-x86-64-verity-sig; do
    partition=("$build/$prefix.$type".*.raw)
    [[ ${#partition[@]} == 1 && -s ${partition[0]} ]] || die "missing $type artifact"
    files+=("${partition[0]}")
done

publisher=$work/image-publisher
(cd "$repo/incus-osd" && go build -o "$publisher" ./cmd/image-publisher)
export SIG_KEY=$key SIG_CERTIFICATE=$cert SIG_CHAIN=$chain UPDATE_CHANNEL=$channel
# A machine takes updates only from the origin that names its own profiles.
export UPDATE_ORIGIN=arca-os2/$encryption/$secure

check_published() {
    local metadata=$tree/$version/update.json file name expected
    for file in "${files[@]}"; do
        name=${file##*/}
        expected=$(jq -er --arg n "x86_64/$name.gz" '.files[] | select(.filename == $n) | .sha256' "$metadata")
        [[ $expected =~ ^[0-9a-f]{64}$ ]] || die "invalid published hash for $name"
        printf '%s  %s\n' "$expected" "$tree/$version/x86_64/$name.gz" | sha256sum -c --quiet -
        cmp "$file" <(pigz -dc -- "$tree/$version/x86_64/$name.gz") || die "published artifact differs: $name"
    done
}

import_release() {
    mkdir "$work/upload"
    for file in "${files[@]}"; do
        name=${file##*/}
        grep -Eq "^[0-9a-f]{64}  ${name//./\\.}$" "$build/SHA256SUMS" || die "artifact $name absent from SHA256SUMS"
        ln -s "$file" "$work/upload/$name"
    done
    if [[ $with_image == --with-image ]]; then
        ln -s "$build/$prefix.raw" "$work/upload/$prefix.img"
    fi
    zipfile=$work/ArcaOS-$version-amd64.zip
    (
        cd "$work/upload"
        sha256sum -- ./* | sed 's|  \./|  |' >"$work/SHA256SUMS"
        for file in *; do
            pigz -1 -c -- "$file" >"$file.gz"
        done
        zip -q -0 -j "$zipfile" ./*.gz "$work/SHA256SUMS"
    )
    "$publisher" sync "$tree" "$zipfile"
}

verify_meta() {
    local meta=$1
    openssl smime -verify -text -no_check_time -partial_chain -CAfile "$chain" -in "$tree/$meta.sjson" -out "$work/verified.json"
    [[ $(jq -Sc . "$work/verified.json") == "$(jq -Sc . "$tree/$meta.json")" ]] ||
        die "$meta.sjson contains different metadata"
}

if [[ -d $tree/$version ]]; then
    verify_meta "$version/update"
    verify_meta index
    check_published
    if ! jq -e --arg channel "$channel" '.channels | index($channel) != null' "$tree/$version/update.json" >/dev/null; then
        "$publisher" promote "$tree" "$version" "$channel"
    fi
else
    import_release
    check_published
fi
install -m0644 "$build/$crun_source" "$tree/$version/$crun_source"
install -m0644 "$proof" "$tree/$version/lifecycle.proof"
jq -e --arg version "$version" --arg channel "$channel" \
    '.updates | any(.version == $version and (.channels | index($channel)) != null)' "$tree/index.json" >/dev/null
openssl pkey -in "$edkey" -pubout -out "$work/update.pub"
# Sign release metadata first. The index is visible to the native updater once its signature arrives.
for meta in "$version/update" index; do
    verify_meta "$meta"
    "$here/sign-metadata.sh" "$edkey" "$work/update.pub" "$tree/$meta.json"
done
