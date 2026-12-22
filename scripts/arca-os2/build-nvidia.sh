#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
umask 022

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
[[ $# == 3 ]] || { echo "usage: $0 WORK OUT KERNEL_DIR" >&2; exit 2; }
work=$(realpath -m "$1")
out=$(realpath -m "$2")
kernel_dir=$(realpath -e "$3")
[[ $work == /var/tmp/arca/tmp-s0-arca-os-2/* ]] || { echo 'use the S0 scratch directory' >&2; exit 2; }
[[ ! -e $out ]] || { echo "output directory already exists: $out" >&2; exit 2; }

(cd "$kernel_dir" && sha256sum --check --quiet SHA256SUMS)
release=$(sed -n 's/^release=//p' "$kernel_dir/kernel.info")
[[ $release == 6.18.*-arca-os2 ]] || { echo "unexpected kernel release: $release" >&2; exit 1; }
headers_debs=("$kernel_dir"/linux-headers-"$release"_*_amd64.deb)
[[ ${#headers_debs[@]} == 1 && -s ${headers_debs[0]} ]] || { echo 'missing linux-headers package in KERNEL_DIR' >&2; exit 1; }

nvidia_dir=$repo/mkosi.images/nvidia
version=$(tr -d '[:space:]' <"$nvidia_dir/version")
cache_dir=${ARCA_NVIDIA_CACHE_DIR:-/var/tmp/arca/nvidia-cache}
mkdir -p "$work/headers" "$work/src" "$work/stage/usr" "$cache_dir"

dpkg-deb -x "${headers_debs[0]}" "$work/headers"
syssrc=$work/headers/usr/src/linux-headers-$release
[[ -d $syssrc ]] || { echo "missing extracted headers at $syssrc" >&2; exit 1; }
install -m0644 "$kernel_dir/kernel.config" "$syssrc/.config"

python3 - "$nvidia_dir" "$cache_dir" "$work/src" "$work/stage" "$repo/COPYING" <<'PY'
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request

nvidia_dir, cache_dir, src_dir, dest_dir, copying = map(Path, sys.argv[1:])
version = (nvidia_dir / "version").read_text().strip()
artifacts = json.loads((nvidia_dir / "artifacts.json").read_text())["x86_64"]

def fetch(url: str, filename: str, digest: str) -> Path:
    target = cache_dir / filename
    if not target.exists():
        tmp = cache_dir / f".{filename}.part"
        with urllib.request.urlopen(url, timeout=300) as resp, tmp.open("wb") as out:
            shutil.copyfileobj(resp, out)
        tmp.replace(target)
    with target.open("rb") as fh:
        actual = hashlib.file_digest(fh, "sha256").hexdigest()
    if actual != digest:
        target.unlink(missing_ok=True)
        raise RuntimeError(f"SHA256 mismatch for {filename}: got {actual}, expected {digest}")
    return target

archive_name = f"nvidia_driver-linux-x86_64-{version}-archive.tar.xz"
archive_url = f"https://developer.download.nvidia.com/compute/nvidia-driver/redist/nvidia_driver/linux-x86_64/{archive_name}"
archive = fetch(archive_url, archive_name, artifacts["driver_sha256"])

meta = dest_dir / "usr/share/nvidia"
meta.mkdir(parents=True, exist_ok=True)
(meta / "container-runtime").mkdir(exist_ok=True)
(meta / "version").write_text(version + "\n")

libdir = dest_dir / "usr/lib/x86_64-linux-gnu"
libdir.mkdir(parents=True, exist_ok=True)
licences = dest_dir / "usr/share/licenses/nvidia"
licences.mkdir(parents=True, exist_ok=True)
shutil.copyfile(copying, licences / "Apache-2.0")

libraries = (
    "libcuda.", "libnvidia-ml.", "libnvidia-cfg.", "libnvidia-ptxjitcompiler.",
    "libnvidia-nvvm.", "libnvidia-gpucomp.", "libnvidia-allocator.",
)
with tarfile.open(archive) as tar:
    prefix = tar.getnames()[0].rstrip("/") + "/"
    for member in tar:
        name = member.name.removeprefix(prefix)
        if name.startswith("src/kernel-module-source/"):
            member.name = name.removeprefix("src/kernel-module-source/")
            if member.name:
                tar.extract(member, src_dir, filter="data")
            continue
        if not member.isfile():
            continue
        target = None
        if name.startswith("firmware/"):
            target = dest_dir / "usr/lib/firmware/nvidia" / version / Path(name).name
        elif name.startswith("lib/") and Path(name).name.startswith(libraries):
            target = libdir / Path(name).name
        elif name in ("sbin/nvidia-smi", "bin/nvidia-modprobe"):
            target = dest_dir / "usr/bin" / Path(name).name
        elif name == "src/nvidia-modprobe/COPYING":
            target = licences / "COPYING-nvidia-modprobe"
        elif name == "LICENSE":
            target = licences / "LICENSE"
        if target:
            target.parent.mkdir(parents=True, exist_ok=True)
            with tar.extractfile(member) as content, target.open("wb") as out:
                shutil.copyfileobj(content, out)
            target.chmod(member.mode & 0o755)

for library in list(libdir.iterdir()):
    dynamic = subprocess.check_output(["readelf", "-d", str(library)], text=True)
    match = re.search(r"\(SONAME\).*\[(.+?)\]", dynamic)
    if match and match[1] != library.name:
        alias = libdir / match[1]
        if not alias.exists():
            alias.symlink_to(library.name)

readme = (src_dir / "README.md").read_text()
ids = sorted(set(re.findall(r"^\|[^|]*\|\s*([0-9A-Fa-f]{4})\b", readme, re.MULTILINE)))
if not ids:
    raise RuntimeError("Missing open-driver GPU compatibility table")
(meta / "supported-gpus").write_text("\n".join(v.lower() for v in ids) + "\n")
shutil.copyfile(src_dir / "COPYING", licences / "COPYING-open-modules")

for package in artifacts["toolkit"]:
    url = "https://nvidia.github.io/libnvidia-container/stable/deb/amd64/" + package["file"]
    deb = fetch(url, package["file"], package["sha256"])
    with tempfile.TemporaryDirectory() as tmp:
        subprocess.run(["dpkg-deb", "-x", str(deb), tmp], check=True)
        # NVIDIA packages a root directory that only root can search.
        Path(tmp).chmod(0o755)
        shutil.copytree(Path(tmp) / "usr", dest_dir / "usr", dirs_exist_ok=True, symlinks=True)
        cfg = Path(tmp) / "etc/nvidia-container-runtime"
        if cfg.exists():
            shutil.copytree(cfg, meta / "container-runtime", dirs_exist_ok=True)
PY

make -C "$work/src" -j"${ARCA_OS2_KERNEL_JOBS:-4}" modules \
    "KERNEL_UNAME=$release" "SYSSRC=$syssrc"

mod_dest=$work/stage/usr/lib/modules/$release/updates/nvidia
mkdir -p "$mod_dest" "$work/stage/usr/lib/tmpfiles.d"
for mod in nvidia nvidia-modeset nvidia-drm nvidia-uvm nvidia-peermem; do
    install -m0644 "$work/src/kernel-open/${mod}.ko" "$mod_dest/${mod}.ko"
done
printf '%s\n' "$release" >"$work/stage/usr/share/nvidia/kernel"
modinfo -F firmware "$mod_dest/nvidia.ko" >"$work/stage/usr/share/nvidia/firmware.txt"
printf '%s\n' 'C /etc/nvidia-container-runtime - - - - /usr/share/nvidia/container-runtime' \
    >"$work/stage/usr/lib/tmpfiles.d/arca-nvidia.conf"
chmod 0644 "$work/stage/usr/lib/tmpfiles.d/arca-nvidia.conf"
chmod -R go-w "$work/stage/usr"

mkdir -p "$out"
mv "$work/stage" "$out/overlay"
kernel_cfg_sha=$(sha256sum "$kernel_dir/kernel.config" | awk '{print $1}')
{
    printf 'version=%s\nkernel=%s\nkernel_config_sha256=%s\n' "$version" "$release" "$kernel_cfg_sha"
} >"$out/nvidia.info"
(
    cd "$out"
    find overlay nvidia.info -type f -print0 | sort -z | xargs -0 sha256sum -- >SHA256SUMS
)
printf 'Arca OS 2 NVIDIA %s (%s): %s\n' "$version" "$release" "$out"
