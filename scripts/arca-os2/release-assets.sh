#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Lay out a published version the way Arca looks for it. This uploads nothing.
set -euo pipefail
umask 077

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/arca-os2/common.sh
source "$here/common.sh"
[[ $# == 4 && ( $3 == testing || $3 == stable ) ]] || die "usage: $0 TREE VERSION testing|stable OUT"
tree=$(realpath -e "$1") version=$2 channel=$3 out=$(realpath -m "$4")
valid_version "$version" || die 'VERSION must be YYYYMMDDHHMM'
publishable_version "$version" || die "version $version is later than now in UTC, and machines that ran it would take no real release"
[[ ! -e $out ]] || die 'use a new output directory'
meta=$tree/$version/update.json
[[ -s $meta && $(stat -c %s "$meta.sig") == 64 ]] || die 'publish and sign the version first'
jq -e --arg channel "$channel" '.channels | index($channel) != null' "$meta" >/dev/null ||
    die "$version is not in the $channel channel"
origin=$(jq -er .origin "$meta")
[[ $origin =~ ^arca-os2/[a-z0-9-]+/[a-z0-9-]+$ ]] || die 'this is not an Arca OS 2 release'
[[ -s $tree/$version/lifecycle.proof ]] || die 'nothing proves that installed machines can take this version: publish it with its lifecycle.proof'
# The GPL asks for the sources of crun next to its binary.
sources=$tree/$version/ArcaOS_$version.crun-source.tar
[[ -s $sources ]] || die "the tree has no ${sources##*/}"
[[ $(stat -c %s "$sources") -lt $((2 ** 31)) ]] || die "${sources##*/} is too large for a release asset"
name=${origin//\//-}
mkdir -p "$out/$name-$version" "$out/$name-$channel"
for dir in "$out/$name-$version" "$out/$name-$channel"; do
    cp -- "$meta" "$meta.sig" "$dir/"
done
while read -r sha size file; do
    # GitHub refuses a release asset of 2 GiB or more.
    [[ $size -lt $((2 ** 31)) ]] || die "$file is too large for a release asset"
    cp --reflink=auto -- "$tree/$version/$file" "$out/$name-$version/"
    printf '%s  %s\n' "$sha" "$out/$name-$version/${file##*/}" | sha256sum -c --quiet -
done < <(jq -r '.files[] | select(.component == "os" and (.type | startswith("update-"))) | "\(.sha256) \(.size) \(.filename)"' "$meta")
cp --reflink=auto -- "$sources" "$out/$name-$version/"
cat <<NEXT
Ready in $out. The card in Arca must show version $version with the digest
  $(sha256sum "$meta" | cut -d' ' -f1)
After the owner approves the release, upload the version first and the channel last:
  gh release create $name-$version --repo automagik-si/arca-os --latest=false $out/$name-$version/*
  gh release upload $name-$channel --repo automagik-si/arca-os --clobber $out/$name-$channel/*
When $version is already public and only moves to another channel, upload its new metadata instead of creating it:
  gh release upload $name-$version --repo automagik-si/arca-os --clobber $out/$name-$version/update.json*
The channel's release is made once: gh release create $name-$channel --repo automagik-si/arca-os --latest=false
When $version adds or retires an update key, leave its metadata for machines that miss the change, until the next one:
  gh release create $name-$channel-bridge --repo automagik-si/arca-os --latest=false
  gh release upload $name-$channel-bridge --repo automagik-si/arca-os --clobber $out/$name-$channel/*
NEXT
