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
build dependencies, curl, gnupg, e2fsprogs, erofs-utils, cpio, zstd,
sbsigntool, and libcap-dev, libjson-c-dev, libseccomp-dev and libsystemd-dev for
crun. Scratch lives under `/var/tmp/arca/tmp-s0-arca-os-2`. Direct outputs
to a separate artifacts directory.

`kernel/build-os2-kernel.sh` also emits the matching `linux-headers` package.
To ship the NVIDIA open driver, build an overlay for that exact kernel and
pass it with `--nvidia-dir`. The image build refuses an overlay made for
another kernel release or config.

```sh
scripts/arca-os2/build-nvidia.sh /var/tmp/arca/tmp-s0-arca-os-2/nvidia "$nvidia" "$kernel"
```

Prepare an artifact directory with `arca` from an Incus-optional revision,
`arca-fc-helper`, `arca-fc-agent`, guest `vmlinux`, `workload.ext4` containing
the identical agent at `/usr/local/sbin/arca-fc-agent`, and `empty.ext4`.
Include `ARCA_COMMIT` with the full source revision and `SHA256SUMS` covering
each of these files. The witness entry point uses `arca witness` from the
same release. Staging fetches Firecracker and jailer v1.18.0 and verifies the
pinned upstream archive SHA-256 before extraction.

```sh
scripts/arca-os2/build.sh --ca test --version "$version" \
    --artifacts "$bundle" --update-ed25519-pub "$release_pub" \
    --offline-ed25519-pub "$offline_pub" --out "$output"
```

Use the same persistent test CA and the same two Ed25519 public keys for every
rehearsal version. "Update keys" below says what the two are for. The host kernel build verifies the kernel.org 6.18.65 source hash,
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
`SecureBoot` before commissioning. Hosts that cannot run Secure Boot need the
explicit opt-in profile described under Secure Boot profiles.

The X11 BigTwin uses AST graphics for the BMC console and has explicit
`ast`, `skx_edac`, `vmd`, IPMI and SIOM driver coverage in the initrd and
host, with `i2c_i801` built into the kernel for the Intel watchdog. If intake
shows the TPM resource manager is absent, enable TPM 2.0 in firmware or
install the compatible physical module. Provisioning
stops before changing the partition table until `/dev/tpmrm0` is available
and the SHA-256 PCR bank is allocated. Enable the bank in UEFI setup if
intake reports it missing. Hosts that cannot have TPM 2.0 need the explicit
opt-in profile described below.

The seed disk contains the 2 GiB ESP and the signed A slot. The initrd
resolves the ESP's parent using the UEFI boot-loader device UUID. If firmware
does not expose that variable, or it names a disk without the `/usr` of this image,
the initrd uses the signed UKI's `usrhash=` to identify a unique A or B slot and find
the ESP on that same disk. It appends
the 4 GiB B slot and its verity partitions and creates the encrypted root,
state, engine and storage pool partitions exclusively on that parent:

| Partition | Size |
| --- | --- |
| 1 ESP, 2-4 `/usr` A, 5-7 `/usr` B | about 10.5 GiB |
| 8 `root` | 8 GiB |
| 9 `arca-state` | 64 GiB |
| 10 `arca-engine`, XFS for images, jails and snapshots | at least 200 GiB, see below |
| 11 `arca-pool0`, see Storage pools | from 2 TB, or on request: all remaining space, at least 8 GiB |

The system drive needs at least 291 GiB. Its size decides the rest of the layout:

| System drive | Engine | Pool |
| --- | --- | --- |
| below 2 TB (2,000,000,000,000 bytes), so also 1.92 TB | all remaining space: 811 GiB on 960 GB, 1705 GiB on 1.92 TB | none |
| below 2 TB with `system-pool=yes` in `storage.conf` | three quarters: 608 GiB on 960 GB, 1279 GiB on 1.92 TB | 202 GiB, 426 GiB |
| 2 TB or more | three quarters, at most 1536 GiB, which it reaches at about 2.3 TB | the rest: 1958 GiB on 3.84 TB |

**This choice is permanent.** The engine cannot grow into the pool, and a pool cannot be
added later without reinstalling. The initrd reads `system-pool=yes` from
`arca-seed/storage.conf` on the ESP, only while it creates the partitions. A
`storage.conf` that breaks the rules under [Storage pools](#storage-pools) stops
that boot before anything is written, so correct the file and start again.

To change the share with a pool, set `SizeMinBytes`, `SizeMaxBytes` and `Weight` in
`repart.d/50-arca-engine.conf` before building. Without a pool the engine always takes
the whole rest. A disk installed by an earlier image keeps its
ten partitions and boots unchanged, without a system pool, even with `system-pool=yes`.
A data drive can still be added to it. Rehearsal reduces
state and the engine to 4 GiB each and the pool minimum to 1 GiB.

Write the seed disk straight to the drive from rescue Linux, or let it copy
itself from a USB or virtual USB disk, see [USB installer](#usb-installer).

A machine keeps these sizes for its whole life, since an update never moves a
partition. A machine is installed once and takes every later release, so the smallest
sizes in use are a fixed contract: the machines installed first have 3 GiB for each
`/usr` and a 1 GiB ESP. `fit-slots.sh` holds every build to that. It cuts the `/usr` file
of a release to what dm-verity covers, so that one release fits every slot, and refuses
more than 3 GiB of `/usr` or a boot image of more than 480 MiB. New machines get more
room, for the day when the first ones are gone:

| Partition | Size | Why |
| --- | --- | --- |
| ESP | 2 GiB | A boot image is about 95 MiB now. The volume holds four of 480 MiB, so a set-aside or damaged one never stands in the way. |
| `/usr`, twice | 4 GiB | The compressed tree is about 450 MiB now, and drivers and tools will be added. More than 4 GiB would not help: an update is unpacked on the 8 GiB root volume first and checked there. |
| verity hashes, twice | 256 MiB | The hash tree of 4 GiB needs 33 MiB. |
| verity signature, twice | 1 MiB | See below. |

Both production and rehearsal use 1 MiB verity signature slots. This leaves
room for the 16 KiB signature partition mkosi produces and meets the 4 MiB
ceiling enforced by systemd's image tools. The 16 MiB draft size in RFC §6.3
exceeds that ceiling.

In the default `tpm2` profile all writable Linux volumes enroll LUKS2 against
PCR 7 and the signed PCR 11 policy. Capture each recovery key when it appears on the local console and
keep it in the operator's recovery store. Recover with trusted maintenance
media and the corresponding key if TPM unlock becomes unavailable. The
engine uses XFS with reflink and metadata CRCs and mounts with
`exec,dev,nosuid`. Root and Arca state mount with `noexec,nodev,nosuid`.

Arca runs as the `arca` user. If `node.json` configures a link or enables
fleet mode, the local console displays a pairing link and QR code at boot.
Press **p** for a fresh pairing link. Press **s** or **Enter** to request a
first-passkey setup code and its approval URL. For access from another device, commission
`/etc/arca/node.json` with the site's HTTPS approval origin and proxy or
tailnet settings. The seed's default listener is loopback. The host uses
passkey enrollment and has no console login.

## USB installer

A seed image written to a USB disk can install itself. Create an
`arca-installer` file at the root of the USB disk's ESP and boot from it. The
initrd copies the seed to one other disk, removes the marker from the copy,
and asks for the USB disk to be unplugged. It then restarts, and the new disk
provisions itself as described above. An `arca-seed/` directory on the ESP is
copied too and also stays on the USB disk, so erase that disk afterwards if
the seed holds secrets.

An empty marker selects the only internal disk, and only if that disk is
blank: its first and last 16 MiB must read back as zeros, where DRBD and RAID
metadata hide too. To choose between several disks, name one by the serial
`lsblk -dno SERIAL` prints. To overwrite a disk that holds data, repeat its
serial as consent:

```text
target=SERIAL
erase=SERIAL
```

`target=` also takes a stable link, `/dev/disk/by-id/NAME` or
`/dev/disk/by-path/NAME`. However the disk is named, only `erase=` with its
serial lets the installer overwrite data. A disk with data and no usable serial
must be erased elsewhere first. Kernel names such as `/dev/sda` are refused because
they can change between boots. The installer stops before its first write if

- the marker holds anything else, or sits on a disk that is not USB
- another disk already holds Arca OS 2, since all images share one ESP
  identity. The machine then either stops or boots that disk. Erase or unplug
  it first. `erase=` does not override this, so a USB disk left in place never
  installs twice
- two disks report the serial, or the target is in use, is a partition or the
  USB disk itself, uses a different logical sector size, or is smaller than the
  provisioned layout
- the USB disk is unplugged during the five-second countdown

If the copy fails or loses power part way, boot the USB disk again to start
over. A target that was given with `erase=` still needs it in the marker. Until the last write, the target's first sector holds a copy in progress mark instead of
a partition table, so the machine cannot boot from it.

## Encryption profiles

`build.sh --encryption-profile` takes `tpm2`, the default, or
`no-tpm2-opt-in`. The profile is written into the signed UKI initrd, so it
cannot be chosen at boot. Nothing selects the opt-in profile automatically.

- `tpm2` refuses to provision or boot without `/dev/tpmrm0` and the SHA-256
  PCR bank, and refuses any unencrypted data volume.
- `no-tpm2-opt-in` still seals every volume with TPM 2.0 when a TPM 2.0 device
  answers on the first start. A TPM without the SHA-256 bank stops
  provisioning, as in the default profile. Only a host where no TPM 2.0 device
  answers gets unencrypted root, state, engine and pool volumes, created from
  `repart-no-tpm2.d`, which adds `Encrypt=off` drop-ins to the same layout.
  The initrd maps them with dm-linear under the usual `/dev/mapper` names. A
  disk that mixes encrypted and unencrypted volumes is refused. If a TPM 2.0
  device appears later, unencrypted volumes are refused until the disk is
  reprovisioned and sealed, so leave the TPM off in the firmware of a host
  installed without one. Some firmware still announces a TPM 2.0 that is
  switched off or does not answer. On the first start this profile then prints
  a warning and creates unencrypted volumes, while `tpm2` refuses. If that TPM
  answers on a later start, the host refuses to start and its data stays as it
  is. Without an unlock hook, a host with sealed volumes also refuses to start
  while its TPM does not answer. So before the first start, either make sure
  the TPM works or switch it off in the firmware.

The opt-in profile keeps the signed UKI, the signed dm-verity `/usr`, A/B
rollback, the locked root account and the absence of SSH, shells and package
managers. Publish each profile to its own update tree. `publish-build.sh`
records the profile a tree serves in `.encryption-profile` and refuses the
other one.

`arca-security-profile.service` writes `/run/arca-os/security-profile.json`
on every boot and logs a summary, with warnings at warning priority. The
enrollment console prints it too. The fields are `profile`, `encryption`
(`luks2-tpm2`, `luks2` when a hook unlocked any volume, `none-opt-in`,
`mixed` or `unknown`), `volumes` with each volume's unlock method
(`luks2-tpm2`, `luks2-hook:NAME` or `none-opt-in`), `tpm2_present`,
`secure_boot`, `secure_boot_enforced`, `secure_boot_profile`, `uki_signed`, `verity`, `root_locked`, `ssh_server`,
`package_manager`, `unlock_hooks` (the hooks the initrd used) and
`warnings`. The report
never fails the boot.

## Secure Boot profiles

`build.sh --secure-boot-profile` takes `required`, the default, or
`no-secure-boot-opt-in`. Like the encryption profile, it is written to
`/usr/lib/arca-os2/secure-boot-profile` in the signed UKI initrd and the
verity `/usr`, and recorded in `ca.info`. Nothing selects the opt-in profile
automatically.

- `required` adds `secure-boot-enroll force` to `loader.conf`, and the
  initrd refuses to provision or boot unless the `SecureBoot` variable reads 1.
- `no-secure-boot-opt-in` adds `secure-boot-enroll manual`. systemd-boot
  offers the enrollment entries without acting on them, even on a
  setup-mode VM where the default `if-safe` would enroll the keys, so
  firmware with Secure Boot off, or without `SecureBoot` and `SetupMode`
  variables, boots without stalling. The UKI and the verity `/usr` are still signed with the
  build CA. When Secure Boot is off, the initrd prints a warning on the
  console. When firmware does enforce Secure Boot, the image runs exactly as
  a `required` image.

The build removes the stock `loader.conf` that `bootctl` installs, so the
image's is the only one on the ESP. `audit-build.sh` reads `loader.conf` from
the ESP in the emitted disk image, following firmware's long-name rules, and
requires it to equal the generated file with exactly one `editor` and one
`secure-boot-enroll` line. It reads both profile files from the signed UKI
initrd and the emitted EROFS `/usr`, and fails the build if any is missing or
differs.

The initrd records `secure_boot_profile` and `secure_boot_at_initrd` in
`/run/arca-os2/posture`. In schema 1, `secure_boot` and
`secure_boot_enforced` report the live firmware Secure Boot flag.
`uki_signed` is a legacy alias for that flag. The build audits the UKI
signature separately. The report warns when Secure Boot is off or its
state differs from what the initrd saw. The console prints the Secure
Boot state and profile.

The opt-in profile never weakens disk encryption. With TPM 2.0 present,
volumes still seal to PCR 7 and the signed PCR 11 policy. PCR 7 then
measures the Secure Boot disabled state, so turning Secure Boot on or
changing its keys later breaks TPM unlock. Unlock with the recorded
recovery key and re-enroll, or reprovision. To re-enroll, start the machine with
its final Secure Boot state from media of the same CA, and run in a root shell:

```sh
for volume in root arca-state arca-engine; do
    systemd-cryptenroll --wipe-slot=tpm2 --tpm2-device=auto --tpm2-pcrs=7 \
        --tpm2-public-key=/run/systemd/tpm2-pcr-public-key.pem --tpm2-public-key-pcrs=11 \
        "/dev/disk/by-partlabel/$volume"
done
```

It asks for the recovery key of each volume. Name the public key: without it,
`systemd-cryptenroll` can write an entry that opens for every boot image with the
same Secure Boot key, and no longer only for those with a signed policy.

`publish-build.sh` records the
profile in `.secure-boot-profile`, treats older trees as `required`, and
refuses to publish the other profile to the same tree.

A `required` image needs no TPM and combines with `no-tpm2-opt-in`. Before its
first boot the firmware must be in Setup Mode, so that systemd-boot can enroll
the PK, KEK, DB and DBX of the build CA from `loader/keys/auto` on the ESP, or
must already enforce Secure Boot with those keys. The UKI is signed with that
CA's DB key. Option ROMs of network and storage cards must be covered by DB as
well. See [doc/reference/arca-secure-boot.md](../doc/reference/arca-secure-boot.md).

A host installed with `no-secure-boot-opt-in` can turn Secure Boot on later
without reinstalling: its UKI is already signed and its ESP carries the keys.
Put the firmware in Setup Mode and choose the enrollment entry in the
systemd-boot menu. Unencrypted volumes are not bound to PCR 7 and open as
before. Volumes sealed to a TPM need their recovery keys once.

### Unlock hooks

The initrd runs executables in `/usr/lib/arca-os/unlock-hook.d/` in lexical
order before its built-in unlock, as `HOOK VOLUME DEVICE` for `root`,
`arca-state` and `arca-engine`, with `ARCA_ENCRYPTION_PROFILE` and
`ARCA_TPM2_PRESENT` set. Hooks ship only inside the signed UKI. A hook that
exits 0 after creating `/dev/mapper/VOLUME` from a LUKS2 device has unlocked
it, and provisioning records `luks2-hook:NAME`. A hook that exits 0 without
creating it passes to the next hook or the TPM 2.0 unlock. A non-zero exit,
or a hook that maps an unencrypted device, stops the boot. Today's images
ship no hooks. A network-bound witness unlock will use this point.

## Interactive installer

`installer-iso.sh` wraps a bare-metal build in a UEFI installer that asks its
questions on the screen or the serial console. It runs from RAM and needs the
image directory of the build and the kernel package that image uses:

```sh
scripts/arca-os2/installer-iso.sh "$image_dir" "$kernel_deb" arca-installer.iso
scripts/arca-os2/installer-iso.sh "$image_dir" "$kernel_deb" arca-net.iso net
```

The first form is one file for optical, virtual and USB media. The `net` form
is small enough for a network start: `NEW_ISO` or, for firmware that takes no
ISO over HTTP, `NEW_ISO.efi`. It asks for the web address of `NEW_ISO.image`.
The build also writes `NEW_ISO.sha256` and `NEW_ISO.efi.sha256`. Check the copy
that a server will start with `sha256sum -c`, because the server cannot do it.

Arca OS is installed once and then updates itself, so the build refuses an image
that has no update client or does not know the installer's `storage.conf`. An image
signed with test keys can never take a release. It needs
`ARCA_INSTALLER_TEST_IMAGE=yes`, and the installer shows it on the screen, next to
the encryption and Secure Boot profile, which no update can change either.

Turn Secure Boot off before starting the installer, because the ISO and the EFI
program are not signed. This is needed only while installing. The signatures of
the installed system stay the same, so an image with the `required` profile
starts only after Secure Boot is set up again as described above. The last screen
says so. An image with the `tpm2` profile is not installed on a server without
TPM 2.0, because it would not start there.

The installer offers fixed drives only, never USB, removable or read-only ones,
and says what each one holds. A drive is called `blank` only if it has no
partitions, no signature `wipefs` knows and zeros in its first and last 16 MiB.
The list is read once. If a drive is no longer the one that was shown, by serial
or by the kernel's number for this attachment, the installer stops before it
writes. It writes only to drives confirmed with `ERASE`, after the last question
and a check of the image:

- **Data drive:** both ends are cleared, so an old Arca OS on it cannot start,
  and the seed gets `erase=`. If the drive has an Arca storage pool, the
  installer asks whether to keep it, which is the default. It then writes
  nothing to that drive, and the seed only names it with `data=`.
- **System drive:** the partition table is written last, after the image was
  read back and the seed is in place. After a power cut the drive does not start.
  Install again. Below 2 TB the installer asks whether this drive gets a storage
  pool too (`system-pool=yes`), because that cannot be changed later.

The installer always starts from nothing: it cannot update an installed Arca OS
and keep its VMs. Upgrade media do that (`upgrade-media.sh`). If a chosen drive
holds Arca OS, the installer says so at once and asks for the serial of the drive
instead of `ERASE`. The same goes for a drive with a
storage pool that is not kept. The installer keeps a pool only on the data drive.

A drive that keeps an old Arca OS gets a warning. Remove or erase it before the
first start.

`ARCA_INSTALLER_SEED` names a folder with settings for the new servers: an
optional `node.json` and token hashes in `tokens/SERVER_NAME/ID.hash`. The build
refuses any other file, and any line that is not part of a token hash, so a
token cannot get in by mistake. `link` and `fleet` in `node.json` keep their
other settings, but the server and cluster names typed during the installation
replace `link.name` and `fleet.clusterId`. Without a cluster name, `fleet` is
turned off. **Anyone with a copy of the installer can read the server names,
`node.json` and the token hashes.** The hashes do not reveal the tokens. Do not
publish an installer built with a seed.

### Network start

The `net` installer accepts only the image it was built for, so that download
needs no HTTPS. Nothing checks the installer itself. Anyone who can change
`NEW_ISO` or `NEW_ISO.efi` on its way to the server controls the server, and no
check inside the installer could show that. Use one of these:

- firmware HTTPS boot, with the CA of your web server enrolled in the firmware
- an isolated network that holds only the web server and the new servers

The installer says so and goes on only after `TRUSTED` is typed. The normal ISO
has the same risk when a server gets it as a virtual CD over a network.

## First-boot commissioning seed

A host with static addressing and no DHCP can be commissioned from rescue
Linux before its first Arca OS boot. Write the seed into `arca-seed/` at the
root of the seed disk's ESP, which the image mounts at `/boot`:

| Entry | Limit | Installed as |
| --- | --- | --- |
| `network/NN-NAME.network` | 16 KiB | `/etc/systemd/network/`, `0644 root:root` |
| `network/NN-NAME.netdev` | 16 KiB | `/etc/systemd/network/`, `0640 root:systemd-network` |
| `ingress-ports.nft` | 16 KiB | `/etc/arca-os/ingress-ports.nft`, `0644 root:root` |
| `node.json` | 64 KiB | `/etc/arca/node.json`, `0640 root:arca`, replacing the image link |
| `hostname` | 256 bytes | `/etc/hostname`, `0644 root:root` |
| `storage.conf` | 1 KiB | `/etc/arca-os/storage.conf`, `0644 root:root` |
| `tokens/<id>.hash` | 4 KiB per file | `/var/lib/arca/tokens/<id>.hash`, `0400 arca:arca` |

Every entry is optional. Each whole network file name matches
`^[0-7][0-9]-[A-Za-z0-9._-]+\.(network|netdev)$`, so names with spaces or
control characters are refused and units sort ahead of the image's
`80-arca-dhcp.network`. `ingress-ports.nft` must pass the perimeter's own
check (`perimeter validate FILE`). `node.json` must hold exactly one JSON
object and `hostname` a single RFC 1123 host label. A `.netdev` requires the
`systemd-network` group and `node.json` the `arca` group.

Seed only token hashes. Each ID matches `^[a-z0-9][a-z0-9-]{0,63}$`.
The names `owner-approval` and `approved-action` are reserved. Line one is
`scope=viewer`, `scope=doctor`, `scope=operator` or `scope=admin`. Line two
is `sha256=` followed by 64 lowercase hexadecimal digits. Optional token
fields follow, one per line. Use LF endings, including on the last line.
The state and token directories both use mode `0700` and owner `arca:arca`.

`arca-os2-seed.service` runs after `/boot` and `/var/lib/arca` are mounted and system users exist,
and before the perimeter, `network-pre.target`, `systemd-networkd`,
`systemd-tmpfiles-setup` and Arca. It validates every entry before writing
anything, then copies each file to a short temporary name beside its target
with its final mode and owner. Only when every copy succeeded does it rename
them into place, so a target such as the `node.json` link is replaced in one
step. Any symlink, hidden or unknown entry, oversized file or invalid
content rejects the whole seed. Nothing is installed, the error appears on
the console and in the journal, and the boot continues with the unseeded
defaults. After a successful apply it deletes `arca-seed/` from the ESP and
logs only the installed paths, never file contents, since a `.netdev` may
hold a WireGuard private key.

The ESP is outside the verified image, so the seed is read on one boot only.
The initrd writes `/run/arca-os2/first-boot` only on the boot that creates
the data volumes: the partition listing must succeed, the disk must hold
exactly the four seed partitions, and partitions 5 to 10, and 11 if the drive
gets a pool, must exist after `systemd-repart`. A failed listing or any other layout stops the boot without
opening the window. The helper also exits without reading the ESP once
`/var/lib/arca-os2/.seed-applied` exists. A first boot with no seed writes
that marker too. A rejected seed writes no marker, but the window still
closes at the next reboot, so fix the seed and reflash. A seed placed on the
ESP after the first boot is never applied.

Example, from rescue Linux with the ESP mounted at `/mnt`. Match interfaces by
the permanent MAC address of the network function, never by name:

```sh
mkdir -p /mnt/arca-seed/network
cat >/mnt/arca-seed/network/10-uplink.network <<'EOF'
[Match]
MACAddress=02:00:00:00:00:01

[Network]
Address=192.0.2.10/29
Gateway=192.0.2.9
Address=2001:db8::10/64
Gateway=2001:db8::1
DNS=192.0.2.53
EOF
printf 'add element inet arca_perimeter ingress_tcp { 443 }\n' >/mnt/arca-seed/ingress-ports.nft
printf 'node-a\n' >/mnt/arca-seed/hostname
printf 'data=SERIAL_OF_THE_DATA_DRIVE\n' >/mnt/arca-seed/storage.conf
umount /mnt
```

## GCE and EC2

The host and initrd include Google gVNIC (`gve`) and Amazon ENA (`ena`).
Package an unbooted GPT seed disk offline with GNU tar, zstd, gdisk, sfdisk,
Python 3 and coreutils. Use a fresh output directory.

```sh
scripts/arca-os2/export-cloud.sh --input ArcaOS.raw.zst --target both --out images --profile tpm2
(cd images && sha256sum -c SHA256SUMS)
```

The exporter accepts `.raw` and `.raw.zst`, and needs the build's
`.crun-source.tar` of the same name beside it. It pads a copy to a whole GiB,
moves and verifies the backup GPT, then emits a sparse GNU archive containing
only `disk.raw` for `gce`, a UEFI raw disk for `aws`, or both. Each manifest
records the disk hash, import settings and Firecracker requirements.
`--version VERSION` sets the filename stem to `ArcaOS_VERSION`. Otherwise the
input stem is used. Match `--profile` to the signed image (`tpm2` by default,
`notpm2` for `no-tpm2-opt-in`). It only labels the export. Provision enough
disk space for the layout above and match the image's Secure Boot policy.

On the provisioning boot, an installed ESP seed takes precedence
(`.esp-seed-installed`). Otherwise the cloud service checks DMI before
any request. Other machines skip metadata without waiting for DHCP.
On GCE set the instance attribute `arca-seed`. On EC2 supply the same
JSON as user data. The service requests Google metadata with
`Metadata-Flavor: Google` or uses EC2 IMDSv2 exclusively.

The `arca-cloud-seed/v1` payload is one UTF-8 JSON object up to 64 KiB
with numeric `"version": 1`. The only optional fields are `hostname`
(a single host label), `node` (the node configuration object), `tokens`
(an object mapping `<id>.hash` to a complete LF-terminated hash record)
and `ingressPortsNft` (a string of perimeter declarations). Use only
non-secret configuration and token hashes. Never include plaintext
credentials or scripts. The payload has no `storage.conf`, because the partitions exist
before the network does: to ask for a system pool, write the ESP seed into the
image. The ESP limits, checks, modes and staging rules
above apply. The live hostname and perimeter update before Arca starts.

A successful install, a non-cloud machine, a missing attribute or user
data (HTTP 404), or empty EC2 user data records `.cloud-seed-applied` in
`/var/lib/arca-os2/`. A rejected payload installs nothing. The first-boot
window closes at reboot even on failure.

## Hardware support

`be2net` covers Emulex OneConnect BE2, BE3, Lancer and Skyhawk adapters and
is in the host and initrd module allowlists. The driver declares no
`MODULE_FIRMWARE`. It runs from the adapter's flash and requests a file only
when an operator flashes the adapter with `ethtool -f`, so the image ships no
be2net firmware. The final-tree audit fails if the module goes missing or
starts declaring firmware.

The host includes USB Ethernet drivers for Realtek RTL8152 and RTL8153, ASIX
AX88179, CDC Ethernet and CDC NCM adapters.

Images built with `--nvidia-dir` carry the NVIDIA open kernel modules, the
CUDA and NVML libraries, `nvidia-smi` and the NVIDIA container toolkit, using
the versions pinned in `mkosi.images/nvidia`. When an NVIDIA display
controller is present, `arca-nvidia-init.service` loads the modules and writes
the CDI specification to `/run/cdi/nvidia.json` before Arca starts. It is JSON
because Arca's root helper reads it and has no YAML parser. A failure marks that
unit failed and does not stop Arca or block boot assessment.

The build adds `"gpuServices": true` to the helper's `firecracker.json` in these
images only. It is root's switch for GPU services, and the site still sets
`gpuServices` in its `node.json`. A helper without GPU services refuses a file
with that key and then starts no microVM. So `--nvidia-dir` needs an Arca release
that has GPU services: the build stops if the helper in the bundle does not know
the key or reads the CDI specification from another path.

Every image includes `crun`, the OCI runtime for GPU containers, in version 1.32
or newer. Older ones have published faults that a hostile image or container can
use, the last one CVE-2026-133553. Before 1.26 NVIDIA's hooks also fail on a
read-only root ([crun #1924](https://github.com/containers/crun/issues/1924)).
Debian Trixie has 1.21, so `scripts/arca-os2/stage-crun.sh` builds the upstream
source, after checking its SHA-256 and its signature against `crun.keyring`. It
links to Debian libraries that the image already has, and leaves out
checkpoint and restore (CRIU), as Debian's package does. To update it, change
the version and the digest in that script. The build fails if `crun` is missing,
older than 1.32, does not run with the image's libraries or is not the file this
build made, or if a Debian package brings another one.

`crun` is GPL-2.0-or-later and its library LGPL-2.1-or-later. The licence texts and
copyright notices are in `/usr/share/licenses/crun`. The source and the build
script are in `ArcaOS_VERSION.crun-source.tar` in the build output. **Publish that
file wherever the image is published.** `publish-build.sh` copies it into the
update tree and `export-cloud.sh` into its output, and both stop without it. If you
hand out the `.raw` file yourself, hand out this file with it.

`MicrocodeHost=no` makes mkosi pack every Intel and AMD microcode file from
`intel-microcode` and `amd64-microcode` into an uncompressed cpio at
`kernel/x86/microcode/GenuineIntel.bin` and `AuthenticAMD.bin`. With
systemd 257 the UKI carries it in its `.ucode` section, which systemd-stub
passes ahead of the initrd so the kernel loads it at early boot.
`microcode.py` checks the built UKI, walks every Intel update and AMD patch
container, and fails the build if either vendor is missing.

## MicroVM boot files

Arca's root helper boots every microVM from the folder that `images` names in
`firecracker.json`, `/var/lib/arca-engine/images`. It also writes the image of
each app there and hard-links these files into the jails, so the folder is on
the engine volume beside them. At every boot, before Arca starts,
`arca-fc-images.service` compares `vmlinux`, `workload.ext4` and `empty.ext4`
there with the verified `/usr` and replaces any that differ, for example after
an update, a rollback or a change by anyone else. App images stay. The compare
runs at boot only.

All copies are finished and checked before the first file is swapped, and each
swap is one rename. If a copy fails, for example on a full volume, the current
set stays complete. The health check then fails, so a new version that has not
been blessed falls back to the version that this set belongs to. The previous
version of each file stays beside it as `.<file>.old`, so going back needs no
free space. The folder therefore holds two sets, as `/usr` has two slots. The
unit gives up after two minutes, and Arca starts either way. A file altered on a
volume with no room for a copy fails the health check, but stays in use and
does not reboot a confirmed version.

`/etc/arca/firecracker.json` is a link to the settings of the image. If a machine
has a file of its own there, an older version may read the same folder and has no
way to put its files back. So a new version that is still on trial leaves that
folder alone and works with a folder beside it, until the health check has passed.
If that file still names the folder in `/usr` of an older image, the helper uses
the folder on the engine volume instead.

The three files belong to root and are checked against the running version at
every boot. This does not yet guarantee which kernel runs.

## Storage pools

A node has up to two LVM thin pools, one on the system drive and one on a data
drive. Each is independent, so losing a drive loses only its pool. A volume
group never spans drives. Other drives are left alone.

| Drive | Partition | Volume group and thin pool |
| --- | --- | --- |
| System drive, from 2 TB or on request | 11 `arca-pool0` | `vg_nvme0/thin0` |
| Data drive, optional | 1 `arca-pool1` | `vg_nvme1/thin1` |

The names are the same on SATA and SAS drives. `/etc/arca-os/storage.conf`,
normally written by the commissioning seed, holds the owner's choices:

```text
data=SERIAL
erase=SERIAL
system-pool=yes
```

| Line | Meaning |
| --- | --- |
| `data` | The data drive, by its serial or by a whole-drive `/dev/disk/by-id/` link, never by a kernel name |
| `erase` | Consent to destroy what is on that drive. Must repeat its serial |
| `system-pool=yes` | Creates the system pool on a drive below 2 TB. Counts only during installation, see the layout above |

`data` may be left out only when `system-pool=yes` is there and `erase` is not. The
data drive may be NVMe, SATA or SAS, also behind a RAID controller, but not USB
or removable. A drive nobody named is never written. To add the drive later,
write the file and reboot. The host has no shell, so edit the file from rescue
Linux.

What happens to a named drive that this system has no record of:

| The drive holds | Without `erase` | With `erase` |
| --- | --- | --- |
| nothing: no partitions, no signature `wipefs` knows, zeros where they are checked | new pool | new pool |
| a pool of Arca OS as its only partition | **the pool is kept** and used | erased, new pool |
| anything else, or a pool that does not open or is damaged | refused, nothing is changed | erased, new pool |
| anything that is mounted or otherwise in use | refused, nothing is changed | refused, nothing is changed |

**`erase` is valid for one boot.** That boot removes the line from the file, also when it
was not needed, the drive was missing or refused, or the preparation failed. If the boot
loses its power before the drive has its new partition, the line is still there and
counts for one more boot. A remark above it says so. The consent is kept nowhere else:
take the line out and it is gone. After that the drive is judged as in the table, so data
written to it later is never erased without a new line. A pool that this system has
finished is never erased, with or without the line.

Zeros are checked in the first and last 16 MiB and in 64 evenly spaced MiB between them.
The rest is not read, because that would take hours. A drive with data only in the gaps
counts as blank, and one with old bytes in a checked place needs `erase`.

`arca-os2-storage-pools.service` prepares and activates the pools on every boot
before Arca starts, one after the other with a time limit each. It records its
progress in `/var/lib/arca-os2/storage`. A finished pool is only ever activated, never
repaired or reformatted. When a creation was cut short, the next boot looks at what the
partition holds now, whatever the record says:

| The partition of an unfinished pool holds | The next boot |
| --- | --- |
| nothing: no signature, zeros in the first and last MiB and in 64 between them | creates the pool |
| what this system began: a volume group with the tag `arca-unfinished`, without a named volume | finishes the pool |
| our volume group with its thin pool | keeps the pool as it is and uses it |
| anything else | refuses it, nothing is changed |

The tag goes away when the pool is recorded as finished, before anything can use it.

The places that are checked are cleared once, right after a new partition is made, because
a drive without TRIM still shows its old bytes there. A power loss between the two leaves
a partition that is refused. A refused data drive needs a new `erase` line. The system
pool has no such line. If nothing in it is needed, clear partition 11 with
`blkdiscard --zeroout` from rescue Linux; an encrypted one needs a reinstallation instead.

The pools follow the encryption of the system volumes. Sealed pools print their
recovery keys on the console once, like the other volumes.

### Replacing or reinstalling a drive

If the **system drive** is lost or reinstalled, name the data drive again without
`erase`, and its pool is kept. An encrypted pool opens by itself only with the same
TPM, not cleared, the same Secure Boot state and keys, and an image from the same
signer. On another server, or after any of these changed, the pool is refused and
stays as it is. Its recovery key, printed when it was created, still opens it from
rescue Linux. A new system with the other encryption setting refuses it too.

If the **data drive** fails, power off, swap it, name the new serial in
`storage.conf` and reboot. This also works when the drive died while its pool was
being created. The new drive follows the table above. While the old
drive is still attached the change is refused, as are two drives with the same
serial or the same pool partition.

### Report, fill level and reserve

The service writes `/run/arca-os/storage-pools.json`, `0644 root:root`:

```json
{"schema":1,"pools":[{"vg":"vg_nvme0","thinPool":"thin0","serial":"S1","sizeBytes":1375731712000,"encrypted":false,"dataPercent":12.5,"metadataPercent":3.07}]}
```

| Field | Meaning |
| --- | --- |
| `serial` | Serial of the drive, empty when unknown |
| `sizeBytes` | Size of the thin pool, without the reserve |
| `dataPercent`, `metadataPercent` | How full the pool and its metadata were at this boot. `lvs` gives the current values |
| `error` | Why the pool is not usable. Takes the place of the two percentages |

A node with an unusable pool still boots and starts Arca. A node without pools
reports an empty list. The reasons also appear on the console.

**A full pool fails writes at once**, so volumes without a healthy replica get I/O
errors. This holds for full data and for full metadata. Each new pool therefore
leaves 5% of its volume group free. The reserve is not extra capacity but time to
delete or move data after a pool has filled up. These commands use it while the
volumes stay in use:

```sh
lvextend --poolmetadatasize +1G vg_nvme1/thin1
lvextend --extents +100%FREE vg_nvme1/thin1
```

Nothing extends a pool by itself. The host has no shell, so this is a task for Arca, or
for rescue Linux until Arca does it.

LVM ignores DRBD, RBD, NBD and loop devices through `/etc/lvm/lvm.conf`, so a
volume group created inside a guest is never activated by the host. Volume
groups named `vg_nvme0` or `vg_nvme1` belong to the image.

## Storage and the Layer 1 perimeter

The image includes `lvm2`, `thin-provisioning-tools`, `wireguard-tools` and
`drbd-utils`. The kernel provides device-mapper, dm-thin and WireGuard.
`drbd.service` is disabled because Arca manages DRBD resources explicitly.

Debian Trixie ships `drbd-utils` 9.22.0, which drives both DRBD 8.4 and DRBD
9 kernel modules, and no DRBD kernel module package. The in-tree
`CONFIG_BLK_DEV_DRBD` driver in 6.18.65 is DRBD 8.4.11, not DRBD 9, so it
stays disabled to avoid mixing the two. DRBD 9 comes from LINBIT's
out-of-tree source. LINBIT added Linux 6.18 support in `drbd-9.3.0`. To ship
it, build a pinned and checksummed `drbd-9.3.x` release in the builder with
`make KDIR=` pointing at the configured 6.18.65 tree from
`build-os2-kernel.sh`. Stage `drbd.ko` and `drbd_transport_tcp.ko` in the
image tree under `mkosi.extra/usr/lib/modules/6.18.65-arca-os2/updates/`,
or package them, and run `depmod` against the image's module tree in a
post-install script. The image then carries the modules in the
verity-protected `/usr`, with no compiler or DKMS in the image. Pair DRBD 9.3 features with a matching LINBIT
`drbd-utils`.

`arca-perimeter.service` loads `/usr/lib/arca-os2/nftables/perimeter.nft`
before `network-pre.target`, and `systemd-networkd` requires it. The
`inet arca_perimeter` input chain drops by default. It accepts loopback,
established and related traffic, rate-limited essential ICMP and ICMPv6,
neighbor discovery and DHCP client replies. It drops invalid connection
state, SSH and the Arca approval port on every interface, fabric included,
and sources in the timed ban sets.
SYN bursts and repeated probes of closed ports put a source in a ban set for
an hour. Only ports Arca declares are open. The forward and output paths are
left to Arca.

Declared ingress lives in `/etc/arca-os/ingress-ports.nft`, as one-line
`add element inet arca_perimeter SET { ... }` statements for `ingress_tcp`,
`ingress_udp`, `fabric_ifaces`, `fabric_tcp` and `fabric_udp`. Port sets take
comma-separated ports or ranges from 0 to 65535, and `fabric_ifaces` takes
quoted interface names of up to 15 characters. `perimeter validate FILE`
also runs `nft -c` against the base table, which never changes the live
ruleset. The fabric
sets open ports only on private WireGuard and storage interfaces. Without the
file the perimeter is closed. `systemctl reload arca-perimeter.service`
replaces the declared sets in one transaction, and clears them if the file
was removed. A file with anything else is
rejected and the previous sets stay in force. Boot assessment requires the
perimeter table. See
`mkosi.extra/usr/lib/arca-os2/nftables/ingress-ports.nft.example`.

## Install once, update for ever

A machine is installed once in its life. Everything after that is an update, and an
update never touches your data: not your virtual machines, not the state of Arca, not
the network settings.

A machine has two places for the system. One is in use. An update goes to the other
one, and the machine then starts from there. If the new version does not start, or the
network does not work any more, the machine goes back to the version before it by
itself. See [Updates and rehearsal](#updates-and-rehearsal) for how it works inside.

- **Every day:** Arca shows a card when a new version is ready. You approve it, and the
  machine restarts once.
- **An image that is too old to update itself:** use the rescue media below, once. After
  that the machine updates itself like every other one.
- **A machine that no longer starts:** the rescue media can also bring back a machine
  whose data and installed version are intact. They refuse a machine that is damaged,
  and never erase anything.

The USB installer is not an update. It is for a new and empty disk.

### Rescue media

The rescue media are the new release itself, with a small file of settings. They start
the machine from a USB stick, a virtual CD or the network, write the release to the place
that is not in use, and restart.

They change only the place that is not in use and the boot partition: the new boot image,
the settings of the boot loader, and a report. The partitions 8 and up hold the data.
They are never written and never unlocked. The whole release is read into memory and
checked before the first write, and the medium is not needed any more from then on.

The installed version is the way back, so the media prove that it can still start before
they write anything: they read its boot image and the boot loaders in full and compare them
with their signatures, and check every block of its system. After the last write they read
these files from the disk again. Only then do they say that it starts again if the new
version fails.

Make a backup of the virtual machines first, as before every change to a server. A version
that fails is tried three times, which takes about 15 minutes, and the virtual machines
restart with every try.

1. Download the files of the release for the profile of the machine into one folder, and
   make the media:

   ```sh
   scripts/arca-os2/upgrade-media.sh RELEASE_DIR stable NEW_DIR start=check
   ```

   This writes `NEW_DIR/arca-upgrade.iso`. Write it to a USB stick, or give it to the
   server as a virtual CD.
2. Choose the medium for the next start only, in the boot menu of the server. With
   `start=check` it says what it found and what it would do, and writes only its report.
   It repairs nothing. When the boot partition needs a repair, it says so on the screen
   only, and leaves no report.
   The virtual machines are off during this time. Step 3 checks the same things again, so
   leave this one out where every restart counts.
3. Make the media again with `start=auto`, or without `start` if somebody is at the screen
   to type `UPGRADE`. Start the server from it once more, and remove the medium. The media
   eject their own CD at the end. If the server starts from them again all the same, they
   change nothing and switch it off. Then remove the medium and switch the server on.
4. The machine restarts into the new version. The old one stays until the update after
   this one. Arca shows the running version. The result stays on the screen for a while,
   and in `arca-upgrade.txt` on the boot partition, which is `/boot` on the running machine.

| Setting | Meaning |
| --- | --- |
| `start=ask` | Wait until somebody types `UPGRADE`. This is the default. |
| `start=auto` | Start after ten seconds, for a server without a screen. |
| `start=check` | Only look, and write the report. |
| `disk=/dev/disk/by-id/NAME` | The disk to upgrade. It is needed only when more than one disk holds Arca OS 2. |
| `network=no` | This machine has no network. Otherwise the new version must reach its gateway, or the machine goes back. |
| `retry=yes` | Try a version again that did not stay on this machine. |
| `finish=poweroff` | Switch off at the end instead of restarting. |
| `testkeys=yes` | Take a release that is signed with test keys. Anybody may have those, so this is only for a test machine. |
| `release=http://ADDRESS/FILE` | Fetch the release from there. The medium then holds only what the machine starts. |
| `address=`, `gateway=`, `card=` | A fixed address such as `192.0.2.4/24`, its gateway, and the hardware address of the network card. Without them the machine asks a DHCP server. |

A virtual CD of a management card is often slow, and the whole release is about 600 MiB.
With `release=` the ISO has only about 110 MiB. The script also writes the release file: serve
it from a web server that the machine reaches. A transfer that breaks off goes on where it
was, from a CD and from a server. The release is signed, so plain HTTP is enough.

For firmware that starts from an address by itself (UEFI HTTP) there is `arca-upgrade.efi`.
Serve it too, and type its address into the firmware. Its settings are inside, which breaks
its signature: a machine with Secure Boot takes it only after it was signed again, and the
script says how. The ISO keeps the signature.

The media stop with one sentence, before the first write, when something is not exactly as
expected:

- no disk or more than one holds Arca OS 2, or the named one does not,
- the partitions, their names or their types are not those of Arca OS 2,
- the installed version or the boot loader is damaged, or the version was never confirmed, so
  there would be no way back,
- the boot partition needs a repair that would cost one of them,
- the profile is another one: TPM or not, Secure Boot or not,
- the TPM would not open the data for this release, because another key signed it,
- the release is damaged, not signed by a key of the image, or older than the installed one,
- the release is signed with test keys, and nobody asked for that,
- the boot partition has no room.

A power cut at any point leaves the old version startable. Start the media again to go on.

Such a cut can also leave damage on the boot partition, and an older image never repairs
it. The media treat it by this rule:

1. They first only look, with `fsck.fat -n`. Marks in the header, such as "not closed", need
   no repair. Every other damage has to be repaired before a write, because a file with a
   wrong chain can share its blocks with the new boot image.
2. For that they copy the boot partition into memory and repair the copy. All boot loaders and
   the installed boot image must be there with the content that they have on the partition. If
   something is missing or differs, if damage remains, or if there is no memory for the copy,
   they stop and change nothing. What `fsck.fat` says is not enough to decide this, since it
   does not name every file that a repair harms.
3. The partition itself is repaired last, after every other check has passed. The same content
   is compared again after that, and once more after the last write.

An installed version checks the boot partition at each start by the same rule, see
[A damaged boot partition](#a-damaged-boot-partition).

If the media stop because the installed boot image is damaged, and the machine still starts
from its disk, update it through Arca instead. That writes a new boot image.

The media need no boot entry in the firmware and make none.

## Updates and rehearsal

Before a build is published, prove that the machines in use can take it:

```sh
python3 scripts/arca-os2/lifecycle-test.py BUILD_DIR NEXT_BUILD_DIR ED25519_PRIVATE_KEY \
    OVMF_CODE OVMF_VARS INSTALLED_IMAGE_DIR...
```

It needs KVM with nested virtualization, QEMU, Go, mtools, about 10 GB of disk, and swtpm for
a `tpm2` build.
`NEXT_BUILD_DIR` is a build of the same source with a newer version, which is never
published. `os2/installed-images` lists every image that machines were installed with. The
test installs each of them in a virtual machine, puts data and two microVMs on it, upgrades
it with the [rescue media](#rescue-media), and checks that the build starts, takes the next
signed release, goes back from it, and gives up by itself when its network does not work,
always with the data intact, and with Arca running the microVM from its old disk. It then writes `lifecycle.proof` into `BUILD_DIR`. Without a proof for
every image in the list, nothing is published. Add a line whenever a new image is given out
to install machines, and keep that image for as long as one of those machines exists. Where no
machine has the profiles of a build yet, a line such as `none tpm2 no-secure-boot-opt-in`
says so on purpose. A list that says nothing about them stops the release.

`publish-build.sh BUILD_DIR TREE testing|stable ED25519_PRIVATE_KEY [--with-image]` produces
the shared update tree with S/MIME `.sjson` and raw 64-byte Ed25519 `.json.sig`
files. The authenticated bytes are the complete corresponding `.json` file.
The signed `origin` of an OS 2 release is
`arca-os2/ENCRYPTION_PROFILE/SECURE_BOOT_PROFILE`, so an image never takes a
release that was built for another profile. A machine takes only newer versions, so
`publish-build.sh` and `release-assets.sh` refuse a version that is more than ten
minutes later than now in UTC: after such a one, no real release would be newer.

`/usr/lib/arca-os2/os-update` is the root step of an update and the only way
to write a slot. Its source is `incus-osd/cmd/os2-update`. Arca runs it with
`sudo`, and it trusts nothing Arca gives it:

| Command | What it does |
| --- | --- |
| `status` | Prints the versions, the trial and failure state and the update keys as JSON. |
| `stage VERSION CHANNEL DIGEST` | Reads a signed release from stdin and writes it to the inactive slot. |
| `retry VERSION CHANNEL DIGEST` | The same, for a version that failed on this machine. |
| `reboot VERSION` | Arms the staged version and restarts into it, or restarts without it for a [repair](#a-damaged-boot-partition). |
| `rollback VERSION` | Sets the running version aside and restarts into the previous one. |
| `check` | On trial, waits until the machine is as reachable as before the restart. |
| `known FAULT` | On trial, says whether the version before had this fault of `boot-ok` too. |
| `confirm` | Keeps a healthy version and repairs what a power cut left on the ESP. |

`DIGEST` is the SHA-256 of `update.json`, which holds the digest of every file. It
is what the owner read on the card, and nothing else is installed.

The stream for `stage` and `retry` is the 64-byte signature, the length of
`update.json` as four big-endian bytes, `update.json`, and then the `.gz` file of
each `os` artifact of type `update-efi`, `update-usr`, `update-usr-verity` and
`update-usr-verity-signature`, in the order of the metadata. The helper opens no
path that Arca controls. It checks the following, in this order:

1. No other update runs. A kernel lock is held until the writer ends.
2. The version is newer than the running one, which is already confirmed, and
   not older than any version confirmed here before. A version that failed here
   needs `retry`. The only way back is `rollback`.
3. The signature matches a key in the verity-protected image. Nothing in the
   metadata is read before this.
4. The approved digest, the version, the channel, the origin, and one file of
   each type with a possible size.
5. The size and SHA-256 of each file, while it is unpacked into
   `/var/lib/arca-os2/update`, which only root can open. The root volume always
   keeps 256 MiB free.
6. The boot image is signed by a certificate that this firmware accepts.
7. The TPM opens `root`, `arca-state` and `arca-engine` for it: its PCR policy is signed
   with the key they were sealed for, and the boot image with the same Secure Boot key as
   the running one. An entry of the TPM that names no policy key asks only for the second.
   Volumes that the TPM does not open, such as those of a machine without one, ask for
   nothing.

Check 7 refuses only when it has read both keys and they differ. Where one cannot be
read, for example because the boot image of the running version is damaged, the helper
says so in the kernel log and goes on: an update is what repairs such a machine, and a
version that cannot open the data falls back. The same holds for a `loader.conf` that
cannot be read. A check of this helper judges every later release on machines that are
installed once, so one that cannot decide must not refuse. Check 6 is the exception:
firmware that does not accept a boot image can wait for a person instead of falling back.

Only then does the disk change. The helper finds the running slot by the root
hash the kernel booted with, removes the boot image of the inactive slot, and
empties that slot's labels. `systemd-sysupdate` writes the data, hash and
signature partitions, and installs the boot image on the ESP last. The helper then
reads the three partitions and the boot image from the disk and compares their SHA-256
with what it unpacked from the signed files. If one differs or the disk returns an error,
it removes the boot image again. A boot image therefore always has a complete slot, and a
power cut at any point leaves the running version bootable. The next attempt
starts over. The transfers match only the two `/usr` slots, and the helper
compares the partition table afterwards. A refusal prints
`{"error": KIND, "message": TEXT}` and exits with 1.

The approval of the owner is checked by Arca, and the helper cannot see it. Whoever
controls the `arca` account can therefore stage and start any newer signed release,
confirm it, or return to the previous version in the other slot. That account can
never install anything unsigned, or go back further than that one version.

The name of a boot image says what systemd-boot does with it:

| Name ends in | State |
| --- | --- |
| `+0-0` | Staged. It has no tries, so it does not start, whatever restarts the machine. |
| `+3-0` | `reboot` armed it: it starts next. |
| `+2-1`, `+1-2`, `+0-3` | On trial, and the last try. |
| none | Confirmed. |
| `+0` | A rollback set it aside. |

FAT has no atomic rename. A cut in the middle can leave an empty file, or two names
for one file. `arca-os2-esp-check.service` checks the ESP before it is mounted
(see [A damaged boot partition](#a-damaged-boot-partition)),
systemd-boot skips an empty file, and every command of the helper first repairs the
names it finds or refuses with a sentence that says what to do. This includes slot
labels that a cut left half changed.

### A damaged boot partition

`arca-os2-esp-check.service` looks at the ESP at each start, before anything opens it. It
changes nothing when it is intact or has only marks in its header, such as "not closed" after
a power cut. Otherwise it tries the repair on a copy in `/var/lib/arca-os2`, and looks there
for the content of every boot loader and every boot image that can be read today. Only if all
of it is there does it repair the ESP itself. A power cut in a rename leaves two names for one
boot image. The repair empties one of them, so the check then leaves the name that counts.
One image may go: a new one that `systemd-sysupdate` was just giving its name. Nothing starts
it yet, and the update can be sent again. With that the next start solves whatever a power cut
leaves of an update.

If the repair would lose content, if there is no room for the copy, or after four minutes, it
leaves the ESP alone, and the machine starts as before. Arca then says what is wrong. Until it
is solved the machine takes no update, because that removes a boot image whose blocks another
one may share. What only changes names still works: starting an update that waits, if its boot
image is intact, going back to the version before, and confirming the one that runs.

If a power cut left a second name for the boot image of an update that waits, `reboot` restarts
the machine without that update, because only a start can repair this. It answers "restarted
without the update to repair the boot partition; send the update again". The update did not fail
then, and it can be sent again.

A power cut alone does not lead there on a disk that keeps what it has stored. It takes a disk
that loses or changes data, is full, or reads less than about 10 MB a second, which is too slow
for the four minutes. Each start tries again, so if it was only full, the next start solves it:
start the update that waits, go back, or restart the machine at its console. Nothing in Arca can
solve the rest yet: the boot partition has to be written anew at the machine or its remote
console, and the disk checked.

### The trial

Boot assessment requires a responsive Arca socket, a read-only Firecracker
helper probe through the Arca user, accessible KVM when advertised, and a
correctly mounted engine. `check` then compares the machine with what `reboot` or
`rollback` recorded right before the restart:

- every gateway that answered answers again, and the default routes are there,
- the perimeter lets in everything it let in,
- if a paired machine was connected over Arca Link, one of them has connected again.

What did not work before is not asked for. The same holds for the engine, KVM, the
perimeter, the Firecracker helper and the microVM boot files: right before the restart,
`boot-ok faults` names what is wrong with them, and the next version is not refused for a
fault that is on this list. Otherwise a machine with such a fault could never take the
version that repairs it. A name keeps its meaning in every later version. If the list is
not finished in 30 seconds, it ends with `unlisted`, which stands for every fault. A
record without a list excuses nothing.

The rescue media cannot run the checks of the installed version, so their list has only
`perimeter`, which has no part in the virtual machines, and what they see on partition 10
before the upgrade: `engine-mount` if it holds no XFS, and `engine-reflink` if that XFS
cannot share blocks. They cannot look into an encrypted volume. A new version that lacks
anything else that the virtual machines need goes back, also when the old one lacked it
already: that has to be solved first.

Every storage pool that the version before opened last must open too, also when the drive
is not there, because the new version may lack its driver. If the version before, or any
other confirmed one, cannot open the pool either after the fallback, the pool is at fault
and no longer counts. A dead drive therefore costs one fallback, and the refused version
must then be approved again.

Arca's socket is an exception to the rule about known faults. It is always asked for, even where Arca did not answer
before the restart, because it is the only way to the next update. If Arca answered
before, the machine would lose that way. If it did not, a version that does not change
that is worth no more than the one before it, and falling back loses nothing.

`check` waits up to three minutes and asks
no host beyond the gateway and the paired machines. A network fault during the trial
can therefore cause a fallback that was not needed, which is the safe side.

A version that fails restarts, so systemd-boot can try again and fall back after
three failures. That also covers a kernel that panics, a start that ends in emergency
mode in the initrd or later, and a start that does not finish in 15 minutes. A kernel
that hangs without a panic needs the hardware watchdog of the server. The reason is
kept in `status`, and the version is offered again only as a retry.

Nothing here needs a boot entry in the firmware. Where the firmware cannot start the
system disk itself, another boot loader on a USB stick can start
`EFI/BOOT/BOOTX64.EFI` from the ESP of that disk. It must start that file, which is
systemd-boot, and never a boot image: only systemd-boot counts the tries. Where the
firmware hides the variables of systemd-boot from Linux, every start that ends in
emergency mode restarts after five minutes, since nothing says whether it is a trial.

Rescue media can put a version on trial without this helper. It leaves the record in
`/arca-os2-trial.json` on the ESP before it installs the boot image:
`{"version": "...", "digest": "...", "probes": [{"kind": "network"}]}`, with the
SHA-256 of the signed `update.json`. The probe `network` asks for any gateway that
answers. A failed `check` adds the `reason`, and the next confirmation or approved
restart removes the file.

What is stored on the data partitions must stay usable for the version before, until
the new one is confirmed. Arca holds its migrations back for that. The helper's own
record, `/var/lib/arca-os2/update-history.json`, only ever gains fields.

### Update keys

An image trusts the keys in `/usr/lib/arca-os2/update-keys`, two in normal use. A
release signed by either is valid.

- The **release key** signs releases.
- The **offline key** signs nothing until the release key is lost or stolen.

`build.sh --retire-ed25519-pub OLD.pem` makes a release that withdraws a key. The
withdrawal counts from the moment that release is confirmed, and it stays when the
machine later returns to an image that still holds the old key. A machine never drops
its last key.

The owner makes the real keys once, before the first image, because an image installed
from USB trusts only the keys that were built into it:

1. Start a computer from a live system without a network, and make both keys there.
   `openssl` asks for a passphrase; use a different one for each.

   ```sh
   umask 077
   for name in release offline; do
       openssl genpkey -algorithm ed25519 -aes-256-cbc -out "$name.pem"
       openssl pkey -in "$name.pem" -pubout -out "$name.pub.pem"
   done
   ```

2. Copy `offline.pem` to two storage devices, and keep them in two places that one
   fire or one thief cannot reach together. Keep its passphrase in neither. Nothing
   else has a copy: no CI, no password manager that syncs, no server.
3. Test every copy before relying on it: sign a file and check it with the public key.

   ```sh
   openssl pkeyutl -sign -rawin -inkey offline.pem -in note -out note.sig
   openssl pkeyutl -verify -rawin -pubin -inkey offline.pub.pem -in note -sigfile note.sig
   ```

4. Keep `release.pem` where releases are signed, readable only for the person who
   signs. It never goes into a repository.
5. Give both public files to every build. `ca.info` in the build output names the
   SHA-256 of each; compare them with the originals.
6. Once a year, repeat step 3 for both copies of the offline key.

When the release key is lost or stolen, make a new one, build a release with the new
key, the same offline key and `--retire-ed25519-pub` for the old one, and sign it with
the offline key. When the offline key is lost, do the same the other way round, signed
with the release key. Keep that release the newest of its channel until every machine
runs it: a machine that skipped it does not know the new key. If both keys are lost,
no installed machine can be updated remotely again.

A machine that was off during such a change, or that later returned to a version from
before it, trusts only the old keys and cannot check the newest release. The bridging
release, which is signed with a key it knows and brings the new one, therefore stays at
a fixed address: `ORIGIN-CHANNEL-bridge/` holds its `update.json` and signature. Arca
looks there when it does not know the key of the channel's newest release, and offers
the bridge first. `release-assets.sh` prints the command that puts it there. Replace it
only with the next change of a key, and never delete the files of a bridging release.

A machine that missed two such changes can know neither key of the last bridge, and Arca
then reports the error kind `signature`. Put the older bridging release on a web server
that the machine reaches: `update.json` and `update.json.sig` in `ORIGIN-CHANNEL/`, and
all its files in `ORIGIN-VERSION/`. In Arca, approve the step `follow` with that server
as the source, then stage and restart as usual, and follow the default source again
after the confirmation.

These keys are not the Secure Boot keys, and those matter as much. The build signs the
boot image, its PCR policy and `/usr` with the key `DB-1-R1` of the CA. The firmware
accepts a boot image only with a certificate it holds, and the TPM opens the data
volumes only for the key they were sealed for, which is the one of the first image.

- **Never lose the private key `DB-1-R1`** (`certs/secureboot-DB-1-R1.key`) of the CA
  that built the first image. The certificates of the CA are not enough. Keep two
  offline copies as well as the one on the build machine, which has no passphrase
  because the build cannot type one. Without the key no installed machine with a TPM can
  be updated remotely again.
- **`DB-2-R1` is no replacement yet.** The firmware accepts it, but the TPM of an
  installed machine does not, and `stage` refuses such a release. First a release signed
  with `DB-1-R1` has to enrol `DB-2-R1` on every machine, as a second TPM entry of each
  volume that is bound to the PCR 7 value the new certificate will cause, and to bring
  a helper that accepts the new signer. No build does this today. The TPM side was only
  tried with a software TPM.

`loader.conf` sets no `default`. systemd-boot 257 never matches a `default`
pattern against an entry that has tries left, so with one the old version would
start again after every update. `stage` also removes that line from an ESP that
still has it.

Arca finds a release at `SOURCE/ORIGIN-CHANNEL/update.json`, with the signature
beside it, and its files in `SOURCE/ORIGIN-VERSION/`. The slashes of the origin
are dashes there, such as `arca-os2-tpm2-required-stable`. The default source is
this repository's release downloads. `release-assets.sh TREE VERSION
testing|stable OUT` lays out a published version in this way and prints the
upload commands. It uploads nothing. An image without the Arca release that
reads this feed has the root step but looks for nothing.

Images built before `os-update` existed cannot take a remote update. They have no
root step that Arca may run, `/usr` is read-only and signed, and their
`loader.conf` keeps a new version from starting. Such a machine needs the
[rescue media](#rescue-media) once.

Run `scripts/arca-os2/test/validate-os2.sh` locally and in the builder. As
root it also syntax-checks the perimeter with `nft -c` and exercises it in
throwaway network namespaces with `perimeter-netns.sh`. For
the boot rehearsal, build versions A and B with `--rehearsal` and a greater
version C with `--rehearsal-fail`, all using the test CA. Run
`scripts/arca-os2/vm-test.sh A B C OVMF_CODE.secboot.fd OVMF_VARS.fd UPDATE_KEY.pem`
with matching OVMF images, QEMU, swtpm, usable KVM and nested virtualization.
`UPDATE_KEY.pem` is one of the two test Ed25519 keys the three builds trust. The
script uses a sparse disposable 40 GiB disk by default and a second NVMe disk. It requires
both storage pools, and each version to unlock the TPM volumes. Images built with
`no-tpm2-opt-in` run without a TPM and must report unencrypted volumes instead. It also
requires a Firecracker jailer guest to reach init on the engine
volume. The updates run as the `arca` user through `os-update`. A bad signature, a
wrong digest, an older version, a cut stream and a second update at once must be
refused without a change to the disk.

C is staged and then B in its place, without a restart in between. A plain restart must
start A again. B is then approved, confirmed, rolled back to A and staged again. Before B
starts for the second time, one health check of A is made to fail, and B must be
confirmed with the same fault. C fails in two rounds of three tries, each in another way,
and B must run again after each round:

| Round | Try 1 | Try 2 | Try 3 |
| --- | --- | --- | --- |
| 1 | The kernel panics. | A file system does not mount, so the start ends in emergency mode. | The network card does not come up. |
| 2 | Arca does not answer. | The start never finishes. | No paired machine connects. |

At every boot the owner's files and the data partitions must be what they were.
The harness reports only test checkpoints from the serial log.

Run `python3 scripts/arca-os2/vm-install.py IMAGE_DIR OVMF_CODE_4M.fd OVMF_VARS_4M.fd NEW_VM_DIR`
with a bare-metal build that uses both opt-in profiles. It writes the image onto a used
drive of a VM without a TPM, seeds a static address and a used data drive, and checks
the node from inside and over the wire: first boot, a hard power-off, a boot without
the data drive and its return. Two SATA disks and a USB stick must come out
unchanged. `--installer` installs from a USB medium with `arca-installer`
instead and unplugs it when asked. The image itself is not modified.

For authorized production work later, supply `--ca prod --prod-fingerprints
FILE` with an independently trusted pin file. The CA is read from
`ARCA_PROD_CA_DIR`, by default `/srv/arca-prod-ca`:

| File | Needed for |
| --- | --- |
| `files/`, `FINGERPRINTS`, `certs/secureboot-DB-1-R1.key` | Every build |
| `certs/update-E1.key`, `certs/update-E1.crt` | `publish-build.sh` |

The [production Secure Boot guide](../doc/reference/arca-secure-boot.md) explains how to
make and keep the CA, its end date and the vendor certificates. The injector runs from a
scratch workspace in memory and the build records the CA mode and Update CA digest in
`ca.info`, which is included in `SHA256SUMS`.
