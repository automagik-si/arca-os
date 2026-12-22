#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Write the keys an image takes updates from: 32 raw bytes each, as os-update reads them.
set -euo pipefail
umask 022

[[ $# -ge 3 ]] || { echo "usage: $0 OUT_DIR RELEASE_PUB.pem OFFLINE_PUB.pem [RETIRED_PUB.pem...]" >&2; exit 2; }
die() { echo "update-keys: $*" >&2; exit 1; }
out=$1
shift
install -d -m0755 "$out" "$out/retired"
names=(release offline)
for ((i = 2; i < $#; i++)); do names+=("retired/$((i - 1))"); done
seen=' '
for pem; do
    hex=$(openssl pkey -pubin -in "$pem" -outform DER | od -An -v -tx1 | tr -d ' \n')
    [[ $hex =~ ^302a300506032b6570032100[0-9a-f]{64}$ ]] || die "$pem is not an Ed25519 public key"
    [[ $seen != *" $hex "* ]] || die "$pem is given twice: the release key, the offline key and retired keys must differ"
    seen+="$hex "
    openssl pkey -pubin -in "$pem" -outform DER | tail -c 32 >"$out/${names[0]}.pub"
    names=("${names[@]:1}")
done
