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
`FINGERPRINTS` outside that directory, and transfer it independently
to the builder. Injection compares it byte for byte with the fingerprints
and any empty DBX opt-in computed from the bundle. Issue release-signing
credentials from the production Update CA separately.

An existing CA is preserved unless `--force` is passed. Replacing the
bundle creates new trust anchors and prints the path of a private backup
of the previous bundle. Use `--force` only when no enrolled machine
depends on the existing keys.

## Preserve HPE DL380 Gen10 Option ROM trust

The Microsoft Corporation UEFI CA 2011 certificate stays in DB so Secure
Boot can accept compatible legacy PCIe Option ROMs for network, storage
and graphics hardware. The script checks its SHA-256 fingerprint against
the pinned value. Supply the published, fingerprint-pinned Microsoft
UEFI CA 2023 PEM with `--ms-uefi-2023-cert` for newer third-party EFI
applications. Microsoft's
2023 certificate for Option ROMs is a separate trust anchor. When required
by installed hardware, supply its PEM with the repeatable
`--extra-db-cert` option. [Microsoft Secure Boot certificate inventory](https://github.com/microsoft/secureboot_objects/blob/main/Templates/MostCompatible.toml)

Before production enrollment, dump the firmware's `dbDefault` on a
physical HPE DL380 Gen10. Check it for HPE OEM certificates needed by
the installed hardware and supply them with `--extra-db-cert`.

Obtain and verify the x64 revocation file from the UEFI Forum's linked
Microsoft distribution before transferring it to the offline machine.
Pass a raw EFI signature list or an authenticated `dbxupdate_x64.bin`
with `--dbx-esl`. For a wrapped file, provisioning extracts the ESL and
signs it with the Arca KEK. Provisioning and injection refuse DBX lists
containing a DB certificate, either chain CA, or the staged DB-3
certificate when present. This includes SHA-256, SHA-384 and SHA-512
digests, including UEFI revocations that hash the to-be-signed portion.
[UEFI Forum revocation files](https://uefi.org/revocationlistfile)

Provisioning requires a non-empty `--dbx-esl` by default. The explicit
`--allow-empty-dbx` option prints a warning and records
`dbx_mode=empty_opt_in` in `FINGERPRINTS`. Injection accepts a signed
empty DBX only when both the bundle and trusted pin record that opt-in.
An empty replacement can clear firmware revocations. Supply a vetted
revocation list before production enrollment and verify that the server
can see its boot disks and network adapters with Secure Boot enabled.

## Build and verify

```sh
scripts/arca/inject-prod-ca.sh --check --ca-dir /srv/arca-prod-ca \
    --expect-fingerprints /srv/trusted/arca-prod.FINGERPRINTS
scripts/arca/build.sh --ca prod --prod-fingerprints /srv/trusted/arca-prod.FINGERPRINTS
```

The production build verifies fingerprints and EFI variable signatures
before installing the build material. The mode can also be set with
`ARCA_CA_MODE=prod`. Set `ARCA_PROD_CA_DIR` to override the default
bundle path or `ARCA_PROD_CA_FINGERPRINTS` to supply the trusted pin.
`in-builder.sh` does not forward these three variables. With that
wrapper, pass `--ca prod --prod-fingerprints <path>` explicitly, using
a pin path inside the builder and the default bundle path. An unset
mode selects the persistent test CA. An absent or invalid bundle or
trusted pin stops the production build. The build removes the injected
DB-1 key and mkosi signing files when it exits.

Each build records the CA mode and SHA-256 of the embedded Update CA
certificate in `ca.info` and includes it in `SHA256SUMS`.
`publish-build.sh` and `release-tree.sh` require this metadata, when
present, to identify the test CA used for signing. Older test builds
without `ca.info` remain supported. `autopublish.sh` refuses production
mode. Production updates require offline or dedicated production signing.

The Ferrari HA base installs `drbd-utils` from the configured apt
repositories, Debian Trixie and LINBIT's `proxmox-9 drbd-9` source
in `mkosi.sandbox/etc/apt/sources.list.d/linbit-drbd9.sources`.
It also includes `thin-provisioning-tools` and `iperf3`. The image presets disable
`drbd.service` and `iperf3.service` at boot. Arca Storage manages DRBD
resources explicitly, and operators can invoke `iperf3` for diagnostics.
The image build reads the embedded Arca release tag from `scripts/arca/arca.version`
and verifies it against the commit in `scripts/arca/arca.commit`.
