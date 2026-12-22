#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

version=6.18.65
sha256=c92606f956f09dc50b5a0e2af9e86763fce27ada1647de97f8d1ac8cfc95801d
here=$(cd "$(dirname "$0")" && pwd)
[[ $# == 3 ]] || { echo "usage: $0 WORK OUT VERITY_CERTIFICATE" >&2; exit 2; }
work=$(realpath -m "$1")
out=$(realpath -m "$2")
cert=$(realpath -e "$3")
[[ $work == /var/tmp/arca/tmp-s0-arca-os-2/* ]] || { echo 'use the S0 scratch directory' >&2; exit 2; }
mkdir -p "$work" "$out"
cd "$work"

curl -fsSL --retry 3 "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-$version.tar.xz" -o source.tar.xz
printf '%s  source.tar.xz\n' "$sha256" | sha256sum -c -
tar -xf source.tar.xz
cd "linux-$version"
openssl x509 -in "$cert" -out certs/arca-os2.pem
make -s x86_64_defconfig
# Preserve the shared Arca feature fragment while giving this host a distinct release name.
sed '/^CONFIG_LOCALVERSION=/d' "$here/arca.config" > "$work/arca.config"
scripts/kconfig/merge_config.sh -m .config "$work/arca.config" "$here/os2.config"
scripts/config --set-str LOCALVERSION -arca-os2 --disable LOCALVERSION_AUTO \
    --set-str SYSTEM_TRUSTED_KEYS certs/arca-os2.pem
make -s olddefconfig
while IFS= read -r setting; do
    grep -qxF "$setting" .config || { echo "6.18 config rejected $setting" >&2; exit 1; }
done < <(cat "$work/arca.config" "$here/os2.config")
grep -qx 'CONFIG_SYSTEM_TRUSTED_KEYS="certs/arca-os2.pem"' .config

export KBUILD_BUILD_TIMESTAMP='2026-11-23 00:00:00 UTC'
export KBUILD_BUILD_USER=arca KBUILD_BUILD_HOST=arca KBUILD_BUILD_VERSION=1
export KDEB_CHANGELOG_DIST=trixie KDEB_PKGVERSION="$version-1" KDEB_COMPRESS=xz
export DEBFULLNAME=Arca DEBEMAIL=build@arca.invalid
make -j"${ARCA_OS2_KERNEL_JOBS:-4}" bindeb-pkg
release=$(cat include/config/kernel.release)
mapfile -t packages < <(find "$work" -maxdepth 1 -type f -name "linux-image-${release}_*_amd64.deb")
[[ ${#packages[@]} == 1 ]] || { echo 'kernel image package missing or ambiguous' >&2; exit 1; }
mapfile -t headers < <(find "$work" -maxdepth 1 -type f -name "linux-headers-${release}_*_amd64.deb")
[[ ${#headers[@]} == 1 ]] || { echo 'kernel headers package missing or ambiguous' >&2; exit 1; }
install -m644 "${packages[0]}" "$out/"
install -m644 "${headers[0]}" "$out/"
install -m644 .config "$out/kernel.config"
{
    printf 'source_sha256=%s\nrelease=%s\n' "$sha256" "$release"
    openssl x509 -in "$cert" -outform DER | sha256sum | awk '{print "verity_ca_sha256=" $1}'
} >"$out/kernel.info"
(cd "$out" && sha256sum -- linux-image-*.deb linux-headers-*.deb kernel.config kernel.info > SHA256SUMS)
