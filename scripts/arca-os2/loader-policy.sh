#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Check that the ESP loader.conf is the generated one and that each boot policy is set exactly once.
set -euo pipefail
export LC_ALL=C

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/arca-os2/common.sh
source "$here/common.sh"
[[ $# == 3 ]] || die "usage: $0 EMITTED_LOADER_CONF GENERATED_LOADER_CONF ENROLL_MODE"
emitted=$1 generated=$2 enroll=$3
cmp -s -- "$emitted" "$generated" || die 'the emitted loader.conf differs from the generated one'
# systemd-boot applies assignments in file order, so a second assignment could override the first.
for setting in 'editor no' "secure-boot-enroll $enroll"; do
    key=${setting%% *}
    [[ $(grep -Ec "^[[:space:]]*$key([[:space:]=]|$)" "$emitted") == 1 ]] && grep -qxF "$setting" "$emitted" ||
        die "the emitted loader.conf does not set $setting exactly once"
done
