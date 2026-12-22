#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Package a seed disk offline. Never edit the input in place.
set -euo pipefail
export LC_ALL=C
unset TAR_OPTIONS GZIP

die() { printf 'export-cloud: %s\n' "$*" >&2; exit 1; }
usage() {
    die "usage: $0 --input FILE.raw[.zst] --target gce|aws|both --out DIR [--profile tpm2|notpm2] [--version VERSION]"
}

input='' target='' out='' profile=tpm2 version=''
while (($#)); do
    [[ $# -ge 2 && -n $2 ]] || usage
    case "$1" in
        --input) input=$2 ;;
        --target) target=$2 ;;
        --out) out=$2 ;;
        --profile) profile=$2 ;;
        --version) version=$2 ;;
        *) usage ;;
    esac
    shift 2
done
[[ -n $input && -n $out ]] || usage
case "$target" in gce|aws|both) ;; *) usage ;; esac
case "$profile" in tpm2|notpm2) ;; *) usage ;; esac
[[ -f $input && -s $input ]] || die 'expected a nonempty regular input file'
name=${input##*/}
case "$name" in
    *.raw.zst) stem=${name%.raw.zst} ;;
    *.raw) stem=${name%.raw} ;;
    *) usage ;;
esac
# crun in the image is GPL, so its source goes with every copy of the image.
crun_source=$(dirname -- "$input")/$stem.crun-source.tar
[[ -s $crun_source ]] || die "missing $crun_source, which must be published with the image"
if [[ -n $version ]]; then stem=ArcaOS_$version; fi
[[ $stem =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || die 'invalid image name or version'

mkdir -p -- "$out"
out=$(realpath -- "$out")
scratch=$(mktemp -d "$out/.export-cloud.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
disk=$scratch/disk.raw
cp -- "$crun_source" "$scratch/$stem.crun-source.tar"
if [[ $name == *.zst ]]; then
    zstd -qd --sparse -o "$disk" -- "$input"
else
    cp --sparse=always -- "$input" "$disk"
fi

# sgdisk alone will invent a table in memory on a blank disk and can return success on errors.
verify_gpt() {
    local report
    report=$(sgdisk -v "$disk" 2>&1) || die 'cannot verify GPT'
    [[ $report == *'No problems found.'* && $report != *'Warning!'* && $report != *'Caution!'* &&
       $report != *'invalid GPT'* ]] || die "invalid GPT: $report"
}
sfdisk --json "$disk" | python3 -c '
import json, sys
if json.load(sys.stdin)["partitiontable"]["label"] != "gpt":
    sys.exit("expected a GPT disk")
' || die 'invalid GPT input'
verify_gpt
gib=1073741824
bytes=$(stat -c %s "$disk")
(( bytes % 512 == 0 )) || die 'incomplete disk sector'
bytes=$(( (bytes + gib - 1) / gib * gib ))
truncate -s "$bytes" "$disk"
sgdisk -e "$disk" >/dev/null
verify_gpt

cd "$scratch"
raw_hash=$(sha256sum disk.raw)
archive_hash=
manifest() {
    python3 - "$1" "$profile" "$bytes" "${raw_hash%% *}" "${archive_hash%% *}" >"$stem-$1.manifest.json" <<'PY'
import json
import sys

target, profile, size, digest, archive = sys.argv[1:]
manifest = dict(target=target, profile=profile, diskRawBytes=int(size), diskRawSha256=digest)
if target == "gce":
    manifest.update(
        archiveSha256=archive,
        guestOsFeatures=["UEFI_COMPATIBLE", "GVNIC", "VIRTIO_SCSI_MULTIQUEUE"],
        nestedKvm="For Firecracker /dev/kvm use --enable-nested-virtualization on Intel N2/C2/C3/M3.",
    )
else:
    manifest.update(bootMode="uefi", enaSupport=True, tpmSupport="v2.0" if profile == "tpm2" else None,
                    nestedKvm="Use a .metal instance for Firecracker /dev/kvm.")
print(json.dumps(manifest, indent=2, sort_keys=True))
PY
}

artifacts=("$stem.crun-source.tar")
if [[ $target != aws ]]; then
    archive=$stem-gce.tar.gz
    tar --mtime=@0 --owner=0 --group=0 --numeric-owner --mode=0644 --hole-detection=raw \
        --format=oldgnu -Sczf "$archive" -C "$scratch" disk.raw
    archive_hash=$(sha256sum "$archive")
    manifest gce
    artifacts+=("$archive" "$stem-gce.manifest.json")
fi
if [[ $target != gce ]]; then
    mv disk.raw "$stem-aws.raw"
    manifest aws
    artifacts+=("$stem-aws.raw" "$stem-aws.manifest.json")
fi
sha256sum -- "${artifacts[@]}" >SHA256SUMS
artifacts+=(SHA256SUMS)
for file in "${artifacts[@]}"; do
    [[ ! -e $out/$file && ! -L $out/$file ]] || die "output already exists: $file"
done
mv -- "${artifacts[@]}" "$out/"
