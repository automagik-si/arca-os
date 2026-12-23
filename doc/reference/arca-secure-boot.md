# Production Secure Boot for Arca OS

The production CA is persistent across builds. Provision it on an offline
Debian Trixie machine with OpenSSL 3.4, Python 3, `efitools` and GNU coreutils 9.7,
or newer. Keep a protected backup before enrolling any server.

## Provision and export the CA

```sh
scripts/arca/provision-prod-ca.sh --ca-dir /srv/arca-prod-ca --org 'Arca OS' \
    --ms-uefi-2023-cert /media/secure-boot/ms-uefi-2023.pem \
    --extra-db-cert /media/secure-boot/ms-option-rom-uefi-2023.pem \
    --dbx-esl /media/secure-boot/dbxupdate_x64.bin
```

The command creates a P-384 Root CA and Secure Boot, Update, Hotfix and
Support intermediates. RSA-2048 EFI keys populate PK, KEK and DB. PK signs
KEK, and KEK R1 signs DB and DBX. DB-3 and its signed append update are
staged under `certs/efi/updates/` for a future rotation. The Update CA also
issues `certs/update-E1.crt`, which signs the update index.

| File | Where it is kept |
| --- | --- |
| Every file of the CA, with all private keys | Two offline copies, in two places |
| `files/`, `FINGERPRINTS`, `certs/secureboot-DB-1-R1.key` | Also on the build machine, in a private directory with mode `0700` |
| `certs/update-E1.key`, `certs/update-E1.crt` | Also on the machine that publishes updates, in the same directory |
| A second copy of `FINGERPRINTS` | On the build machine, outside that directory, brought there separately |

No other private key belongs on the build machine. Injection compares the
second copy of `FINGERPRINTS` byte for byte with the fingerprints
and any empty DBX opt-in computed from the bundle.

An existing CA is preserved unless `--force` is passed. Replacing the
bundle creates new trust anchors and prints the path of a private backup
of the previous bundle. Use `--force` only when no enrolled machine
depends on the existing keys.

## The key DB-1-R1

`certs/secureboot-DB-1-R1.key` signs the boot image, its PCR policy and `/usr`.

- **Never lose it.** The TPM of an installed machine opens the data only for this
  key, so without it that machine takes no remote update again. Keep the two offline
  copies as well as the one on the build machine.
- **The copy on the build machine has no passphrase.** A build signs several times
  with nobody at the keyboard, and it would have to store the passphrase beside the
  key. A key with a passphrase stops the build. Protect the machine instead. The
  offline copies can have one.

A build of Arca OS 2 keeps its plain copies of the key in memory, below `/dev/shm`. It
removes them when it ends, and the next build removes those of a build that was killed.
Memory can reach a disk through swap, so turn swap off or encrypt it.
`scripts/arca/build.sh` copies the key into the checkout instead, and removes it when it
exits.

## The end date

All certificates of the CA end on 2049-12-31. This is the last year that X.509 writes
with two digits, a form that every firmware reads. The date stops no machine with Arca
OS 2 from starting or updating:

- UEFI firmware checks the signature and its own lists, not the date. This is how
  systems signed under Microsoft's certificate of 2011 still start after it ended in
  June 2026. [`edk2`](https://github.com/tianocore/edk2/blob/edk2-stable202408/CryptoPkg/Library/BaseCryptLib/Pk/CryptPkcs7VerifyCommon.c)
  turns the check off by name, and `sbverify` accepts such certificates too.
- The kernel compares the dates of a certificate only with a signing time inside the
  signature, and `systemd-repart` writes none into the one of `/usr`.
- systemd-boot, systemd-stub and `os-update` do not look at the date. The TPM policy
  holds a key and no certificate.

`build.sh` warns from two years before the end and goes on after it, and
`publish-build.sh` does not check the date. Every other check stays strict. Do not give
installed machines a new CA because of the warning: they would refuse the next update.

The first Arca OS is different. Its service checks its own certificates and the update
index with the clock, so machines with it stop updating when their CA ends.

## Vendor certificates for network, storage and graphics cards

A card can bring its own driver for the time before Linux, its Option ROM. With Secure
Boot on, firmware starts it only when DB holds the certificate that signed it. Without
that certificate the card gives no network start, no start from its disks, or no
picture until Linux runs. Linux brings its own drivers. Firmware does not check the
drivers that are part of the firmware itself.

| Certificate | Signs | Option |
| --- | --- | --- |
| Microsoft Corporation UEFI CA 2011 | Cards and boot programs until June 2026 | Always in DB |
| Microsoft Option ROM UEFI CA 2023 | Cards and card firmware since then | `--extra-db-cert` |
| Microsoft UEFI CA 2023 | Boot programs and vendor tools since then, no cards | `--ms-uefi-2023-cert` |

Give both 2023 certificates from the start. A later change of DB needs the offline KEK
and changes PCR 7, so every machine with a TPM would ask for its recovery key. The
script pins the first and the third by fingerprint. The SHA-256 of the second is
`E5BE3E64C6E66A281457ECDECE0D6D0787577AAD2A3A0144262C10C14BA8D8F1`. The Windows
certificates are not needed.
[Microsoft's purpose of each certificate](https://support.microsoft.com/help/5062710),
[certificate files](https://github.com/microsoft/secureboot_objects)

The profile of the image and the state of the firmware decide what the first start does:

| Firmware | `required` | `no-secure-boot-opt-in` |
| --- | --- | --- |
| Setup mode, without keys | Counts down 15 seconds, enrolls these keys and restarts with Secure Boot on | Enrolls nothing and starts |
| Secure Boot off, with keys | Enrolls nothing, and the image refuses to start | Enrolls nothing and starts |
| Secure Boot on, with other keys | Firmware refuses the image | Firmware refuses the image |

Use `no-secure-boot-opt-in` where the Secure Boot state must not change, such as on a
machine with another system that opens its disk through the TPM. Use it also where the
start goes through a boot program that none of these certificates signed.

Some server makers sign Option ROMs with a certificate of their own. Before a server
gets the `required` profile, read the `dbDefault` of one of each model. This changes
nothing on it: start any Linux in UEFI mode and run
`scripts/arca-os2/hardware-intake.sh --sanitized --cert-dir DIR` as root. Supply a
certificate of the maker with another `--extra-db-cert`.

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

For Arca OS 2, the same two options go to its own build. The
[guide of Arca OS 2](https://github.com/automagik-si/arca-os/blob/main/os2/README.md) explains the others:

```sh
scripts/arca-os2/build.sh --ca prod --prod-fingerprints /srv/trusted/arca-prod.FINGERPRINTS --check
scripts/arca-os2/build.sh --ca prod --prod-fingerprints /srv/trusted/arca-prod.FINGERPRINTS \
    --version YYYYMMDDHHMM --artifacts DIR --out DIR \
    --update-ed25519-pub release.pub.pem --offline-ed25519-pub offline.pub.pem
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
