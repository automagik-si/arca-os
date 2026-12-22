#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Cut the /usr of a build to what dm-verity covers, and refuse a release that an installed machine cannot take.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/arca-os2/common.sh
source "$here/common.sh"
[[ $# == 2 ]] || die "usage: $0 BUILD_DIR VERSION"

# A machine is installed once and must take every later release, and no update moves a partition. So the partitions of the
# machines in use are a contract: the smallest have 3 GiB for /usr and a 1 GiB ESP, which holds two boot images. Never
# raise these limits, whatever the size of the partitions in repart.d.
usr_limit=$((3 * 1024**3)) boot_limit=$((480 * 1024**2))

usr=("$1/ArcaOS_$2.usr-x86-64".*.raw) verity=("$1/ArcaOS_$2.usr-x86-64-verity".*.raw) boot=$1/ArcaOS_$2.efi
[[ ${#usr[@]} == 1 && -s ${usr[0]} && ${#verity[@]} == 1 && -s ${verity[0]} && -s $boot ]] || die 'missing split artifacts'

# The header of the hash partition has the block size at byte 64 and the number of blocks at byte 72.
[[ $(head -c 6 "${verity[0]}") == verity ]] || die 'the hash partition has no dm-verity header'
covered=$(($(od -An -tu4 -j64 -N4 "${verity[0]}") * $(od -An -tu8 -j72 -N8 "${verity[0]}")))
size=$(stat -c %s "${usr[0]}")
[[ $covered -gt 0 && $covered -le $size ]] || die 'dm-verity does not cover this /usr'
[[ $covered -le $usr_limit ]] || die "/usr needs $((covered >> 20)) MiB, and installed machines have 3072 MiB for it"
[[ $(stat -c %s "$boot") -le $boot_limit ]] ||
    die "the boot image has $(($(stat -c %s "$boot") >> 20)) MiB, and only two of up to 480 MiB fit in the ESP of installed machines"
cmp -s -n $((size - covered)) -i "$covered:0" "${usr[0]}" /dev/zero || die 'dm-verity does not cover all of /usr'
truncate -s "$covered" "${usr[0]}"
