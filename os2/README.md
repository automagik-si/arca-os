# Arca OS 2

This independent mkosi 27.1 project builds a Debian Trixie amd64 seed disk with
a signed UKI, signed PCR 11 policy, and an EROFS `/usr` protected by signed
dm-verity. It uses the OS 1 CA injectors and update tree publisher. Run mkosi
through `scripts/arca-os2/build.sh` to supply the kernel, trust anchors,
artifact checks and initrd overlay.

## Build inputs

Run as root inside the Debian Trixie `arcaos-builder`. Before starting the
builder or a QEMU VM, verify 20 GiB of available RAM and 60 GiB of free space
on the host root filesystem. The builder needs mkosi 27.1, the kernel package
build dependencies, curl, e2fsprogs, erofs-utils, cpio, zstd and
sbsigntool. Scratch lives under `/var/tmp/arca/tmp-s0-arca-os-2`. Direct outputs
to a separate artifacts directory.

Prepare an artifact directory with `arca` from an Incus-optional revision,
`arca-fc-helper`, `arca-fc-agent`, guest `vmlinux`, `workload.ext4` containing
the identical agent at `/usr/local/sbin/arca-fc-agent`, and `empty.ext4`.
Include `ARCA_COMMIT` with the full source revision and `SHA256SUMS` covering
each of these files. The witness entry point uses `arca witness` from the
same release. Staging fetches Firecracker and jailer v1.18.0 and verifies the
pinned upstream archive SHA-256 before extraction.

```sh
scripts/arca-os2/build.sh --ca test --version "$version" \
    --artifacts "$bundle" --update-ed25519-pub "$update_pub" --out "$output"
```

Use the same persistent test CA and Ed25519 public key for every rehearsal
version. The host kernel build verifies the kernel.org 6.18.65 source hash,
merges the shared Arca config with `kernel/os2.config`, and embeds the public
verity-signing certificate. Use `--kernel-dir` to reuse its audited package,
config and checksums while building more versions with the same CA. The build
audits the host and initrd modules, XFS settings, firmware SHA-256 inventory,
UKI signature and PCR sections, and EROFS size.

Debian bootstraps with apt and dpkg. Mkosi records the Debian package manifest,
cleans the package database using `CleanPackageMetadata=yes`, and deletes
package manager executables and support files with `RemoveFiles=` before
serializing `/usr`. The manifest gate rejects runtime packages such as Incus,
LXC, QEMU, SSH servers and compilers. The final-tree gate checks for forbidden
executables after package manager removal. A `gcc-N-base` runtime metadata
package may appear in the manifest. Debian xfsprogs pulls Python for its
optional scheduled scrub orchestrator. A post-install script purges those
Python packages with dpkg while retaining the native XFS tools. The build
also removes the scheduled orchestrator and its unit files.

## Hardware intake and first boot

From the server's KVM or live Linux console, run
`scripts/arca-os2/hardware-intake.sh --sanitized`. Use root to include DMI
and BMC details. For the OEM option ROM trust inventory, add
`--cert-dir DIR` to export DER certificates from UEFI `dbDefault`. Existing
exports are preserved.
Production CA tooling accepts selected OEM certificates via
`provision-prod-ca.sh --extra-db-cert`. Check both `SetupMode` and
`SecureBoot` before commissioning.

The X11 BigTwin uses AST graphics for the BMC console and has explicit
`ast`, `skx_edac`, `vmd`, IPMI and SIOM driver coverage in the initrd and
host, with `i2c_i801` built into the kernel for the Intel watchdog. If intake
shows the TPM resource manager is absent, enable TPM 2.0 in firmware or
install the compatible physical module. Provisioning
stops before changing the partition table until `/dev/tpmrm0` is available
and the SHA-256 PCR bank is allocated. Enable the bank in UEFI setup if
intake reports it missing. A recovery-key-only profile would require a
separate owner decision.

The seed disk contains the 1 GiB ESP and the signed A slot. The initrd
resolves the ESP's parent using the actual UEFI boot-loader device UUID. It
appends the 3 GiB B slot and its verity partitions and creates the encrypted
root, state and engine partitions exclusively on that parent. Provision
using a target large enough for the 8 GiB root, 64 GiB state, 200 GiB minimum
engine, and the ESP and two `/usr` slots. Equal repart weight and padding
weight give the engine half of the remaining space when the disk is large
enough. Padding remains unallocated. Rehearsal reduces state and the engine
minimum to 4 GiB each.

Both production and rehearsal use 1 MiB verity signature slots. This leaves
room for the 16 KiB signature partition mkosi produces and meets the 4 MiB
ceiling enforced by systemd's image tools. The 16 MiB draft size in RFC §6.3
exceeds that ceiling.

All writable Linux volumes enroll LUKS2 against PCR 7 and the signed PCR 11
policy. Capture each recovery key when it appears on the local console and
keep it in the operator's recovery store. Recover with trusted maintenance
media and the corresponding key if TPM unlock becomes unavailable. The
engine uses XFS with reflink and metadata CRCs and mounts with
`exec,dev,nosuid`. Root and Arca state mount with `noexec,nodev,nosuid`.

Arca runs as the `arca` user. The console requests a first-passkey setup code
and shows the approval URL. For access from another device, commission
`/etc/arca/node.json` with the site's HTTPS approval origin and proxy or
tailnet settings. The seed's default listener is loopback. The host uses
passkey enrollment and has no console login.

## Updates and rehearsal

`publish-build.sh BUILD_DIR TREE testing|stable ED25519_PRIVATE_KEY` produces
the shared update tree with S/MIME `.sjson` and raw 64-byte Ed25519 `.json.sig`
files. The authenticated bytes are the complete corresponding `.json` file.
A native updater can verify them using the 32-byte public key embedded in
the verity-protected image and verify each artifact digest before staging.

The root-owned handoff directory is `/var/lib/arca-os2/update`. After trusted
metadata and artifact verification, the native updater invokes
`/usr/lib/arca-os2/apply-update VERSION` through its privileged handoff. The
transfers write the inactive data, hash and signature partitions first, then
install a three-try UKI on the ESP. Boot assessment requires a responsive
Arca socket, a read-only Firecracker helper probe through the Arca user,
accessible KVM when advertised, and a correctly mounted engine. A failed
health check reboots an unblessed entry so systemd-boot can try again and fall
back after three failures. The native Arca client, its update window and
promotion control are cross-repository integration points. The OS 2 image
provides the staging and boot contract.

Run `scripts/arca-os2/test/validate-os2.sh` locally and in the builder. For
the boot rehearsal, build versions A and B with `--rehearsal` and a greater
version C with `--rehearsal-fail`, all using the test CA. Run
`scripts/arca-os2/vm-test.sh A B C OVMF_CODE.secboot.fd OVMF_VARS.fd` with
matching OVMF images, QEMU, swtpm, usable KVM and nested virtualization. The
script uses a sparse disposable 40 GiB disk by default. It requires the
first boot and B to unlock the TPM volumes, a Firecracker jailer guest to reach
init on the engine volume, B to be blessed, and C to fail three times before
B boots again. The harness reports only test checkpoints from the serial log.

For authorized production work later, supply `--ca prod --prod-fingerprints
FILE` with an independently trusted pin file. The injector runs from a
scratch workspace and the build records the CA mode and Update CA digest in
`ca.info`, which is included in `SHA256SUMS`.
