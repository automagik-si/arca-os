<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/readme/arca-logo-night.svg">
    <img src="assets/readme/arca-logo-day.svg" alt="Arca" width="240">
  </picture>
</p>

<h1 align="center">Arca OS</h1>

<p align="center">
  <strong>Immutable bare-metal Linux OS for dedicated Arca compute hosts.</strong><br>
  Built on Debian 13 (Trixie) and <code>mkosi</code> · UEFI Secure Boot + TPM 2.0 by default · A/B atomic updates.
</p>

<p align="center">
  <a href="https://automagik.si/arca/">Website</a> ·
  <a href="https://github.com/automagik-si/arca">Arca</a> ·
  <a href="os2/README.md">Arca OS 2 Guide</a> ·
  <a href="doc/index.md">IncusOS Docs</a> ·
  <a href="COPYING">Apache-2.0</a>
</p>

---

Arca OS turns dedicated physical servers and VMs into locked-down compute nodes for [**Arca**](https://github.com/automagik-si/arca).

> **Warning:** Installing Arca OS **erases the target disk** and provisions its own signed A/B OS and data partitions on first boot.

## What is in this repository

This repository contains two image tracks built on **Debian 13 (Trixie)** with **`mkosi`**:

| Track | Path | Architecture | Runtime & Purpose |
|---|---|---|---|
| **Arca OS 2** (active) | [`os2/`](os2/README.md) · [`scripts/arca-os2/`](scripts/arca-os2/build.sh) | `x86_64` | **Zero-Incus, Firecracker-native** host OS for Arca: signed UKI + PCR 11 policy, signed EROFS `dm-verity` `/usr`, `systemd-boot` + `systemd-repart` + A/B `systemd-sysupdate`, Layer 1 `nftables` perimeter, locked root, no SSH, and no runtime package manager. |
| **IncusOS-based image** (legacy) | [`mkosi.conf`](mkosi.conf) · [`mkosi.images/`](mkosi.images/) | `x86_64`, `arm64` | IncusOS-derived immutable OS bundling **Incus + Arca** ([`mkosi.images/arca/`](mkosi.images/arca/)), managed through [`incus-osd/`](incus-osd/). |

## Security defaults & hardware profiles

- **UEFI Secure Boot and TPM 2.0 LUKS2 disk encryption are enforced by default.** On first boot, provisioning refuses to partition or start unless Secure Boot is enforcing and a TPM 2.0 device (`/dev/tpmrm0` with SHA-256 PCR bank) is present.
- **Explicit build-time opt-in profiles.** For hardware without TPM 2.0 or Secure Boot, Arca OS 2 (`scripts/arca-os2/build.sh`) provides explicit opt-in flags:
  - `--encryption-profile no-tpm2-opt-in` — allows unencrypted data volumes only when no TPM 2.0 device is present.
  - `--secure-boot-profile no-secure-boot-opt-in` — allows booting without Secure Boot enforcement while still signing the UKI and `dm-verity` `/usr`.
- **Passkey-enrolled Arca console.** Arca OS 2 boots without a shell login or SSH server; the local console issues a first-passkey setup code and approval URL for node administration.

## Building from source

### Arca OS 2 (`os2/`)

Run inside a Debian Trixie builder with `mkosi` 27.1 and the Arca artifact bundle (see [`os2/README.md`](os2/README.md) for full prerequisites and partition layout):

```sh
# Optional hardware preflight on the target host
scripts/arca-os2/hardware-intake.sh --sanitized

# Build a seed disk image (defaults: --encryption-profile tpm2 --secure-boot-profile required)
scripts/arca-os2/build.sh --ca test --version "$version" \
  --artifacts "$bundle" --update-ed25519-pub "$release_pub" \
  --offline-ed25519-pub "$offline_pub" --out "$output"
```

### IncusOS-based image (`Makefile`)

```sh
make build       # build disk image via mkosi
make build-iso   # build bootable ISO
```

## Part of Automagik

[Automagik](https://github.com/automagik-si/automagik) builds open building blocks for personal superintelligence. Arca OS is the bare-metal foundation beneath the rest of the family:

| Project | What it gives you |
|---|---|
| [**Arca**](https://github.com/automagik-si/arca) | Distributed compute control plane, MCP door, P2P `arca link`, passkey approvals, and service templates that run on Arca OS |
| [**Automagik**](https://github.com/automagik-si/automagik) | Desktop app & persistent AI agent team hosted on Arca |
| [**Omni**](https://github.com/automagik-si/omni) | Omnichannel chat gateway (WhatsApp, Telegram, Slack, Discord) hosted on Arca |
| [**Genie**](https://github.com/automagik-si/genie) | Structured `/wish` workflow for contributing or automating builds |

Learn more at [automagik.si/arca](https://automagik.si/arca/).

## License & contributing

Released under the [Apache-2.0 License](COPYING). See [CONTRIBUTING.md](CONTRIBUTING.md) and [AGENTS.md](AGENTS.md) for DCO (`Signed-off-by`) and contribution requirements.
