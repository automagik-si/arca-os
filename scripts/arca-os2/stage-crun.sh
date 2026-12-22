#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
# The build runs with umask 077, which must not reach the directories of the image.
umask 022

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/arca-os2/common.sh
source "$here/common.sh"
[[ $# == 2 ]] || die "usage: $0 EXTRA_TREE SCRATCH"
tree=$1
work=$2/crun
# To update crun, change these three values. crun.keyring is the file of that name in the crun source.
version=1.32
binary_sha=5774caf8c8829ddd80581b8cb43b49ead741bc07d647c80b857d66674764bae7
source_sha=7ee9404fddd0def1ad6d2e9de9db0e0afb998a14919d9320447122611386b2bb
binary=crun-$version-linux-amd64
source=crun-$version.tar.gz

install -d -m0700 "$work" "$work/gnupg"
gpg --homedir "$work/gnupg" --no-autostart --batch --quiet --import "$here/crun.keyring"
for file in "$binary" "$source"; do
    for name in "$file" "$file.asc"; do
        curl -fsSL --proto '=https' --retry 3 -o "$work/$name" \
            "https://github.com/containers/crun/releases/download/$version/$name"
    done
done
printf '%s  %s\n' "$binary_sha" "$work/$binary" "$source_sha" "$work/$source" | sha256sum -c --quiet -
for file in "$binary" "$source"; do
    gpg --homedir "$work/gnupg" --no-autostart --batch --quiet --verify "$work/$file.asc" "$work/$file" ||
        die "bad signature on $file"
done

install -D -m0755 "$work/$binary" "$tree/usr/bin/crun"
licences=$tree/usr/share/licenses/crun
install -d -m0755 "$licences"
for name in COPYING COPYING.libcrun; do
    tar -xOzf "$work/$source" "crun-$version/$name" >"$licences/$name"
done
