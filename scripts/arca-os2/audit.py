#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
import json
from pathlib import Path
import re
import sys

# These bootstrap packages are audited separately in the final /usr tree. stage-crun.sh ships crun, so no package may.
FORBIDDEN = re.compile(
    r"^(?:incus|lxc|liblxc|docker|containerd|kube[a-z]*|openssh-server|crun|"
    r"python3|libpython3|qemu|clang|gcc|g\+\+|cpp|binutils)(?:[-0-9.]|$)"
)
NEEDED = {
    "systemd", "systemd-boot", "systemd-boot-efi", "udev", "systemd-repart",
    "systemd-container", "systemd-cryptsetup", "systemd-resolved",
    "systemd-timesyncd", "nftables", "iproute2", "wireguard-tools", "lvm2",
    "drbd-utils", "xfsprogs", "e2fsprogs", "dosfstools", "cryptsetup-bin", "kmod", "util-linux",
    "smartmontools", "nvme-cli", "ethtool", "erofs-utils", "ipmitool",
    "dmidecode", "pciutils", "thin-provisioning-tools", "intel-microcode",
    "amd64-microcode", "firmware-linux", "firmware-bnx2", "firmware-bnx2x", "firmware-intel-misc",
    "firmware-qlogic", "firmware-realtek", "firmware-misc-nonfree",
    # systemd loads these only when it talks to a TPM, so no package asks for them. Encrypted storage pools need them.
    "libtss2-esys-3.0.2-0t64", "libtss2-rc0t64", "libtss2-tcti-device0t64",
}


def check_manifest(path: Path) -> None:
    data = json.loads(path.read_text())
    names = {entry["name"] for entry in data["packages"]}
    bad = {name for name in names if FORBIDDEN.match(name) and not re.fullmatch(r"gcc-\d+-base", name)}
    if bad:
        raise ValueError(f"forbidden packages: {', '.join(sorted(bad))}")
    missing = NEEDED - names
    if missing:
        raise ValueError(f"missing required packages: {', '.join(sorted(missing))}")


if __name__ == "__main__":
    try:
        check_manifest(Path(sys.argv[1]))
    except (KeyError, ValueError, OSError) as error:
        raise SystemExit(f"Arca OS 2 manifest: {error}") from error
