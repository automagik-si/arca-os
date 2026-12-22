#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Build crun against Debian's libraries, and pack the source that must be published beside every image.
set -euo pipefail
# The build runs with umask 077, which must not reach the directories of the image.
umask 022

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/arca-os2/common.sh
source "$here/common.sh"
[[ $# == 3 ]] || die "usage: $0 EXTRA_TREE SCRATCH SOURCE_ARCHIVE"
tree=$1
work=$2/crun
archive=$3
# To update crun, change these two values. crun.keyring is the file of that name in the crun source.
version=1.32
source_sha=7ee9404fddd0def1ad6d2e9de9db0e0afb998a14919d9320447122611386b2bb
source=crun-$version.tar.gz

install -d -m0700 "$work" "$work/gnupg"
install -d "$work/crun-source"
for name in "$source" "$source.asc"; do
    curl -fsSL --proto '=https' --retry 3 -o "$work/crun-source/$name" \
        "https://github.com/containers/crun/releases/download/$version/$name"
done
printf '%s  %s\n' "$source_sha" "$work/crun-source/$source" | sha256sum -c --quiet -
gpg --homedir "$work/gnupg" --no-autostart --batch --quiet --import "$here/crun.keyring"
gpg --homedir "$work/gnupg" --no-autostart --batch --quiet --verify "$work/crun-source/$source.asc" "$work/crun-source/$source" ||
    die "bad signature on $source"

tar -xzf "$work/crun-source/$source" -C "$work" --no-same-owner
src=$work/crun-$version
(
    cd "$src"
    flags=$(DEB_BUILD_MAINT_OPTIONS=hardening=+all dpkg-buildflags --export=sh)
    eval "$flags"
    [[ ${LDFLAGS:-} == *-z,now* ]] || die 'dpkg-buildflags gave no hardening flags'
    # The image has no libcriu. The other libraries are already in it, for systemd and cryptsetup.
    ./configure --quiet --disable-shared --disable-criu --enable-embedded-blake3
    make -s -j"${ARCA_OS2_KERNEL_JOBS:-4}"
)
install -D -s -m0755 "$src/crun" "$tree/usr/bin/crun"

licences=$tree/usr/share/licenses/crun
install -d "$licences"
install -m0644 "$src/COPYING" "$src/COPYING.libcrun" "$licences/"
install -m0644 "$src/libocispec/COPYING" "$licences/COPYING.libocispec"
install -m0644 "$src/libocispec/runtime-spec/LICENSE" "$licences/Apache-2.0"
notices=$(grep -rhoE 'Copyright (\(C\) )?[0-9]{4}.*' "$src/src" "$src/libocispec/src" "$src/libocispec/runtime-spec/LICENSE" \
    --include='*.[ch]' --include=LICENSE | sort -u)
[[ -n $notices ]] || die 'found no copyright notices in the crun source'
cat >"$licences/NOTICE" <<EOF
crun $version, built unchanged from $source
SHA-256 $source_sha
The source and the build script are published beside the image, in the file that ends in .crun-source.tar.

crun: GPL-2.0-or-later (COPYING). libcrun: LGPL-2.1-or-later (COPYING.libcrun).
libocispec: GPL-3.0-or-later with an exception for its output (COPYING.libocispec).
BLAKE3 and the OCI runtime specification: Apache-2.0.

$notices
EOF

install -m0755 "$here/stage-crun.sh" "$work/crun-source/"
install -m0644 "$here/common.sh" "$here/crun.keyring" "$work/crun-source/"
tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -cf "$archive" -C "$work" crun-source
