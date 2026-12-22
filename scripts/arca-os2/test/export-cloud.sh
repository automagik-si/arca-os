#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
export LC_ALL=C
exporter=$(cd "$(dirname "$0")/.." && pwd)/export-cloud.sh
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
truncate -s 32M ArcaOS.raw
sgdisk -n 1:2048:+8M -t 1:ef00 ArcaOS.raw >/dev/null
sha256sum ArcaOS.raw >source.sha256
zstd -q ArcaOS.raw
for name in empty missing damaged; do echo source >"$name.crun-source.tar"; done
if "$exporter" --input ArcaOS.raw --target gce --out rejected >log 2>&1; then
    echo 'exported an image without the source of crun' >&2
    exit 1
fi
grep -q 'missing ./ArcaOS.crun-source.tar' log
echo source >ArcaOS.crun-source.tar

reject() {
    if "$exporter" --input "$1" --target "$2" --out rejected >log 2>&1; then
        echo "unexpected export of $1 to $2" >&2
        exit 1
    fi
    [[ ! -d rejected || -z $(ls -A rejected) ]]
}
truncate -s 32M empty.raw
reject empty.raw both
reject missing.raw gce
reject ArcaOS.raw unknown
cp ArcaOS.raw damaged.raw
printf 'broken' | dd of=damaged.raw bs=1 seek=512 conv=notrunc status=none
reject damaged.raw aws

check_disk() {
    [[ $(stat -c %s "$1") == 1073741824 ]]
    sgdisk -v "$1" >verify
    grep -q '^No problems found\.' verify
    python3 - "$1" <<'PY'
import struct
import sys

with open(sys.argv[1], "rb") as disk:
    disk.seek(512 + 32)
    assert struct.unpack("<Q", disk.read(8))[0] == 2097151
    disk.seek(-512, 2)
    assert disk.read(8) == b"EFI PART"
PY
}

for profile in tpm2 notpm2; do
    input=ArcaOS.raw
    if [[ $profile == notpm2 ]]; then input+=.zst; fi
    "$exporter" --input "$input" --target both --out "$profile" --profile "$profile" --version 1
    (
        cd "$profile"
        [[ $(find . -mindepth 1 -maxdepth 1 -printf . | wc -c) == 6 && $(wc -l <SHA256SUMS) == 5 ]]
        sha256sum -c SHA256SUMS
        cmp ArcaOS_1.crun-source.tar ../ArcaOS.crun-source.tar
        archive=ArcaOS_1-gce.tar.gz
        aws=ArcaOS_1-aws.raw
        [[ $(tar -tzf "$archive") == disk.raw ]]
        tar -xzf "$archive"
        check_disk disk.raw
        check_disk "$aws"
        python3 - "$profile" "$archive" "$aws" <<'PY'
import gzip
import hashlib
import json
from pathlib import Path
import sys

profile, archive, aws = sys.argv[1:]
with gzip.open(archive, "rb") as stream:
    header = stream.read(512)
    assert header[156:157] == b"S" and header[257:265] == b"ustar  \0"
sums = {name: digest for digest, name in (line.split() for line in Path("SHA256SUMS").read_text().splitlines())}
assert set(sums) == {archive, aws, "ArcaOS_1-gce.manifest.json", "ArcaOS_1-aws.manifest.json", "ArcaOS_1.crun-source.tar"}
for target in ("gce", "aws"):
    manifest = json.loads(Path(f"ArcaOS_1-{target}.manifest.json").read_text())
    assert manifest["target"] == target and manifest["profile"] == profile
    assert manifest["diskRawBytes"] == 1073741824 and manifest["diskRawSha256"] == sums[aws]
    assert "/dev/kvm" in manifest["nestedKvm"]
    if target == "aws":
        assert manifest["bootMode"] == "uefi" and manifest["enaSupport"] is True
        assert manifest["tpmSupport"] == ("v2.0" if profile == "tpm2" else None)
        assert ".metal" in manifest["nestedKvm"]
    else:
        assert manifest["guestOsFeatures"] == ["UEFI_COMPATIBLE", "GVNIC", "VIRTIO_SCSI_MULTIQUEUE"]
        assert "--enable-nested-virtualization" in manifest["nestedKvm"]
        assert manifest["archiveSha256"] == sums[archive]
        with open("disk.raw", "rb") as disk:
            assert hashlib.file_digest(disk, "sha256").hexdigest() == sums[aws]
PY
    )
done
cmp tpm2/ArcaOS_1-gce.tar.gz notpm2/ArcaOS_1-gce.tar.gz
sha256sum -c source.sha256
echo 'Cloud export tests passed'
