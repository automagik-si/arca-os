# Production Secure Boot for Arca OS

The production CA is persistent across builds. Provision it on an offline
Debian Trixie machine with OpenSSL, Python 3, `efitools` and GNU coreutils 9.7
or newer. Keep a protected backup before enrolling any server.

## Provision and export the CA

```sh
scripts/arca/provision-prod-ca.sh --ca-dir /srv/arca-prod-ca --org 'Arca OS' \
    --ms-uefi-2023-cert /media/secure-boot/ms-uefi-2023.pem \
    --dbx-esl /media/secure-boot/dbxupdate_x64.bin
```

The command creates a P-384 Root CA and Secure Boot, Update, Hotfix and
Support intermediates. RSA-2048 EFI keys populate PK, KEK and DB. PK signs
KEK, and KEK R1 signs DB and DBX. DB-3 and its signed append update are
staged under `certs/efi/updates/` for a future rotation.

Keep `certs/cas/root-E1.key`, the other CA keys under `certs/cas/`,
`certs/secureboot-PK-R1.key`, both `certs/secureboot-KEK-R*.key` keys, and
the unused DB-2 and DB-3 signing keys in offline cold storage. Export
`FINGERPRINTS`, `files/` and `certs/secureboot-DB-1-R1.key` to the builder
in a private directory with mode `0700`. Keep a separate trusted copy of
`FINGERPRINTS` to check the export before building. Issue release-signing
credentials from the production Update CA separately.

An existing CA is preserved unless `--force` is passed. Replacing the
bundle creates new trust anchors. Use `--force` only when no enrolled
machine depends on the existing keys.

## Preserve HPE DL380 Gen10 Option ROM trust

The Microsoft Corporation UEFI CA 2011 certificate stays in DB so Secure
Boot can accept compatible legacy PCIe Option ROMs for network, storage
and graphics hardware. The script checks its SHA-256 fingerprint against
the pinned value. Supply the Microsoft UEFI CA 2023 PEM with
`--ms-uefi-2023-cert` for newer third-party EFI applications. Microsoft's
2023 certificate for Option ROMs is a separate trust anchor. When required
by installed hardware, supply its PEM with the repeatable
`--extra-db-cert` option. [Microsoft Secure Boot certificate inventory](https://github.com/microsoft/secureboot_objects/blob/main/Templates/MostCompatible.toml)

Obtain and verify the x64 revocation file from the UEFI Forum's linked
Microsoft distribution before transferring it to the offline machine.
Pass a raw EFI signature list or an authenticated `dbxupdate_x64.bin`
with `--dbx-esl`. For a wrapped file, provisioning extracts the ESL and
signs it with the Arca KEK. Provisioning and injection refuse DBX lists
containing any DB certificate or its SHA-256, SHA-384 or SHA-512 digest,
including UEFI certificate revocations that hash the to-be-signed
portion. [UEFI Forum revocation files](https://uefi.org/revocationlistfile)

Omitting `--dbx-esl` produces a signed empty DBX. An empty replacement
can clear firmware revocations. Supply a vetted revocation list before
production enrollment and verify that the server can see its boot disks
and network adapters with Secure Boot enabled.

## Build and verify

```sh
scripts/arca/inject-prod-ca.sh --check --ca-dir /srv/arca-prod-ca
ARCA_PROD_CA_DIR=/srv/arca-prod-ca scripts/arca/build.sh --ca prod
```

The production build verifies fingerprints and EFI variable signatures
before installing the build material. The mode can also be set with
`ARCA_CA_MODE=prod`. An unset mode selects the persistent test CA.
An absent or invalid production bundle stops the build.

The Ferrari HA base includes Debian Trixie's `drbd-utils`,
`thin-provisioning-tools` and `iperf3`. The image presets disable
`drbd.service` and `iperf3.service` at boot. Arca Storage manages DRBD
resources explicitly, and operators can invoke `iperf3` for diagnostics.
The embedded `arca` binary is built from the tagged and commit-pinned
`v0.95.0` release.
