#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

die() { printf 'arca-os2: %s\n' "$*" >&2; exit 1; }

require_vm_budget() {
    local memory disk
    memory=$(awk '/^MemAvailable:/ {print int($2/1048576)}' /proc/meminfo)
    disk=$(df -BG --output=avail / | awk 'NR==2 {sub(/G$/, "", $1); print $1}')
    [[ $memory =~ ^[0-9]+$ && $disk =~ ^[0-9]+$ && $memory -ge 20 && $disk -ge 60 ]] ||
        die "VM requires 20 GiB memory and 60 GiB root disk free (have ${memory:-unknown} GiB and ${disk:-unknown} GiB)"
}

make_workdir() {
    local base=/var/tmp/arca/tmp-s0-arca-os-2
    (umask 077; mkdir -p "$base")
    mktemp -d "$base/$1.XXXXXXXX"
}

remove_workdir() {
    python3 - "$1" <<'PY'
from pathlib import Path
import shutil
import sys

path = Path(sys.argv[1])
if path.parent != Path("/var/tmp/arca/tmp-s0-arca-os-2") or path.is_symlink():
    raise SystemExit("refusing to remove an invalid scratch path")
shutil.rmtree(path)
PY
}

# First sector of the ESP, which is always partition 1 of a seed disk.
esp_start() { sfdisk --dump "$1" | sed -nE 's/^[^:]*[^0-9]1 : start= *([0-9]+),.*type=C12A7328-.*$/\1/p'; }

valid_version() { [[ $1 =~ ^[0-9]{12}$ ]]; }

# A machine takes only newer versions, so one from the future would keep every real release away from it.
publishable_version() {
    valid_version "$1" && [[ ! $1 > $(date -u -d '10 minutes' +%Y%m%d%H%M) ]]
}

cert_hash() { openssl x509 -in "$1" -outform DER | sha256sum | awk '{print $1}'; }

ca_check() {
    local repo=$1 mode=$2 pin=$3
    case "$mode" in
        test) "$repo/scripts/arca/inject-test-ca.sh" --check ;;
        prod) "$repo/scripts/arca/inject-prod-ca.sh" --check --expect-fingerprints "$pin" ;;
        *) die "unknown CA mode: $mode" ;;
    esac
}
