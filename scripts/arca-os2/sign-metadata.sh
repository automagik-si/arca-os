#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

[[ $# == 3 && -s $3 ]] || { echo "usage: $0 ED25519_KEY PUBLIC_KEY METADATA.json" >&2; exit 2; }
umask 077
signature=$(mktemp "$3.sig.XXXXXX")
trap 'rm -f -- "$signature"' EXIT
openssl pkeyutl -sign -rawin -inkey "$1" -in "$3" -out "$signature"
[[ $(stat -c %s "$signature") == 64 ]] || { echo 'expected an Ed25519 signature' >&2; exit 1; }
openssl pkeyutl -verify -rawin -pubin -inkey "$2" -in "$3" -sigfile "$signature" >/dev/null
chmod 0644 "$signature"
mv -T "$signature" "$3.sig"
