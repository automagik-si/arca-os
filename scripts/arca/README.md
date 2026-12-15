# Arca OS build scripts

Arca OS is [IncusOS](https://github.com/lxc/incus-os) with two additions:

- a kernel with Android binder built in (`CONFIG_ANDROID_BINDER_IPC=y`, `CONFIG_ANDROID_BINDERFS=y`), so Android
  containers can run on the host;
- `arca`, a native IncusOS application that talks to the local Incus socket.

Everything else is upstream. The fork is a thin patch stack on branch `arca`, rebased onto each upstream tag. Arca-owned
files live under `scripts/arca/`, `kernel/` and `mkosi.images/arca/`, so upstream files change as little as possible.

## The builder

The build needs root, loop devices and about 130 GB of scratch space, so it runs in a dedicated Debian 13 VM, the
builder, in its own Incus project. Nothing in these scripts needs root on the Incus host.

```sh
# On the Incus host: project arcaos-dev, VM arcaos-builder (8 vCPU, 16 GiB, 200 GiB root).
scripts/arca/dev-vm.sh create --pool <storage-pool> --network <bridge>
scripts/arca/dev-vm.sh status
scripts/arca/dev-vm.sh stop
scripts/arca/dev-vm.sh destroy        # deletes the project's instances, images and profiles, then the project
```

`dev-vm.sh` only acts on projects whose name starts with `arcaos-` (`--project arcaos-<name>`); any other project is
refused with exit 2. An existing project must also have its own images and profiles (`features.images=true` and
`features.profiles=true`); otherwise its image and profile calls would reach the default project's, so `create`,
`destroy` and `vm-test.sh` refuse it with exit 2. `create` adds a `root` disk on the given pool and an `eth0` NIC on the given bridge to the
project's `default` profile, launches `images:debian/13` as a VM, and runs `provision-builder.sh` in it. It does not
start the builder when the host has less than 20 GiB of `MemAvailable`.

`provision-builder.sh` (run as root on Debian 13, idempotent) installs the toolchain:

| Tool | Pin |
|---|---|
| mkosi | `v27.1`, through pipx, at `/usr/local/bin/mkosi` |
| Go | newest `1.27.x` from go.dev, sha256-checked, at `/usr/local/go` (`GO_VERSION=go1.27.N` pins it) |
| Rust | rustup, toolchain `1.97.1` with `x86_64-unknown-linux-musl`, shared under `/usr/local/rustup` |
| rclone | `v1.76.0`, official linux-amd64 archive with pinned sha256, at `/usr/local/bin/rclone` |
| Debian packages | upstream's image-build list, Zabbly's kernel-build list, and `efitools`, `equivs`, `reprepro`, `musl-tools`, `shellcheck` and friends |

It ends with one version line per tool.

## Running things in the builder

```sh
scripts/arca/in-builder.sh <worktree> -- <command...>
```

`in-builder.sh` refuses a dirty worktree (exit 2). It ships the worktree's `HEAD` with `git bundle`, checks it out
clean at `/srv/work/<worktree name>` in the VM, and runs the command there as root, returning its exit code. Build
outputs persist under `/srv/artifacts/` in the VM. Defaults: `--project arcaos-dev --vm arcaos-builder`. The worktree's
`git config user.name` and `user.email`, when both are set, become the VM checkout's identity (sent on stdin, never
printed), so `kernel/build-kernel.sh` can take its Debian `Maintainer` from them; `--maintainer '<name> <email>'`
overrides that, and with neither the kernel build is refused.

## The persistent test CA

A build embeds a test CA: the update CA (which signs the update index a node checks), the Secure Boot keys and the
signing certificate for the UKI and the `usr`-verity image. Upstream's `make` generates a fresh CA whenever `./certs/`
is absent, and `in-builder.sh`'s `git clean -ffdx` makes it absent on every run. A fresh CA each build would orphan
every node already installed: it could no longer verify a later build's signed index or `usr`-verity signature, and
could never be sent a verifiable update again.

So the CA is generated once and kept outside any checkout, and copied into each checkout before the build:

```sh
# Once, in the builder, from the top of a checkout. Stores the CA at
# /srv/arca-test-ca (ARCA_TEST_CA_DIR overrides it). Then copy it off the
# builder and keep it safe; losing every copy orphans every installed node.
scripts/arca/provision-test-ca.sh
```

`build.sh` runs `inject-test-ca.sh` before `make`: it copies the stored CA into the checkout's `certs/` and
`incus-osd/certs/files/`, recreates the `mkosi.crt`/`mkosi.key` symlinks, and verifies the update CA and Secure Boot
signing certificate against the fingerprints pinned in the CA set's `FINGERPRINTS`. A build **refuses** when the CA set
is missing or a fingerprint does not match, rather than falling back to a throwaway CA. `inject-test-ca.sh --check`
verifies the CA set without touching a checkout.

For production Secure Boot, use `inject-prod-ca.sh --check --expect-fingerprints <file>`
to verify the offline bundle, then build with `build.sh --ca prod --prod-fingerprints <file>`.
See the [production Secure Boot guide](../../doc/reference/arca-secure-boot.md) for provisioning and signing.

## Building and booting

```sh
scripts/arca/in-builder.sh "$PWD" -- scripts/arca/build.sh          # or build.sh --iso
scripts/arca/vm-test.sh --project arcaos-dev --vm arcaos-stock --from-builder arcaos-builder --stop-builder \
  --seed-apps incus,debug --provider debug --checks stock

# With the binder kernel and the arca sysext:
scripts/arca/in-builder.sh "$PWD" -- scripts/arca/build.sh --local-kernel /srv/artifacts/kernel/latest
scripts/arca/vm-test.sh --project arcaos-dev --vm arcaos-tracer --from-builder arcaos-builder --stop-builder \
  --seed-apps incus,arca,debug --provider debug --checks tracer
```

`build.sh` always runs `build-arca.sh` first, which builds `arca` at the tag in `arca.version` and refuses a tag that
no longer points to the commit in `arca.commit`. `arca.SHA256SUMS` is the release's published `SHA256SUMS` for that
tag; check a downloaded release binary against it, for example in an Arca OS 2 artifact bundle. With `--local-kernel <dir>`, the kernel build's debs go into
`mkosi.packages/` (mkosi's local repository) for that build only, and its `BUILDINFO` goes beside the image as
`kernel.BUILDINFO`.

`build.sh` runs upstream's `make build` (after injecting the persistent test CA, so `make` never generates one) and copies the
image, the `.efi`, the `usr` images, every sysext, the manifests and the tree's `test/metadata.tar.xz` to
`/srv/artifacts/os/<version>/`, with `/srv/artifacts/os/latest` pointing at the newest. `vm-test.sh` takes the image,
its metadata and the expected ImageId from there, not from the checkout it runs in, and never accepts the builder's
name as `--vm`.

### Leaving the builder clean

A build leaves a checkout of about 18 GB at `/srv/work/<name>` and about 7 GB of artifacts per version, and the builder's
disk only gives space back to the host's storage pool when it is trimmed. `build-image.sh` is the entry point that
builds and then leaves the builder clean:

```sh
scripts/arca/build-image.sh "$PWD"                     # same arguments as build.sh after the worktree
scripts/arca/build-image.sh "$PWD" --iso --keep-artifacts 3
scripts/arca/build-image.sh "$PWD" --dry-run           # builds nothing, prints the cleanup plan
```

It runs `in-builder.sh <worktree> -- build.sh <args>` and then `clean-builder.sh` inside the builder (sent to
`bash -s`, so nothing is left there), all under the builder lock. After a successful build it removes the work tree
(`--keep-tree` keeps it, for example for `tracer-installer.sh`), keeps the newest 2 versions under
`/srv/artifacts/os` (`--keep-artifacts N`, 1 to 9999), never the version just built nor the one `latest` points at,
leaves autopublish's builds (those with `autopublish.json`, which include the stable build the canary installs from)
to autopublish's own retention, and runs `fstrim -v /`. After a failed build it keeps the work tree for debugging,
prunes no artifact, still trims, and exits with the build's code. It prints what it kept and removed, the bytes freed in the builder, and the storage pool's free
space before and after.

Removing the work tree also drops its `.cache/`, the cache `make build` gives mkosi (`mkosi --cache-dir .cache/`), so
the next build of that worktree fetches its packages again and is a little slower. That is the price of a pool that
does not fill. `clean-builder.sh` can
also be run on its own in the builder (`--work-tree <name>`, `--keep-artifacts N`, `--no-prune`, `--dry-run`); it
refuses a name or path outside `/srv/work`, and a second run removes nothing. `scripts/arca/test/build-clean.sh`
tests both scripts on temp directories, with `fstrim` and `incus` stubbed.

`vm-test.sh` follows upstream's end-to-end job: it injects a seed (`applications.json`, `provider.json`) into a copy of
the image, imports it, boots a VM (4 vCPU, 8 GiB, 50 GiB root, vTPM, Secure Boot keys enrolled by the image itself),
pushes the seeded applications for the `debug` provider, and waits for incus-osd to list them. Then it prints one
`PASS <check>` or `FAIL <check>` line per check and exits 1 on any FAIL. The `stock` checks are `boot`, `app-listed`,
`secureboot`, `os-id` and `mode`. The `tracer` checks add `kernel`, `binder-fs`, `binder-major`, `binderfs-mount`,
`arca-active`, `arca-call`, `zfs` and `kernel-pkg`; `arca-call` needs `arca call watch_report` to exit 0 and name
the project `default`, and `zfs` needs the module to load with lockdown `integrity` or `confidentiality`. The kernel
release can end in `+`, which `apt-get` reads as an
install modifier and a regular expression as a repeat, so `vm-test.sh` compares it as a fixed string only. It refuses
to start the VM when the host has less than 12 GiB of `MemAvailable`
(after stopping the builder, with `--stop-builder`). Large files are staged under `~/.cache/arca-os/vm-test`
(`ARCA_VM_TEST_DIR` overrides it), not under `/tmp`.

## A test installer

`tracer-installer.sh` writes a test-signed build as one USB installer image, plus the update tree that the installed
system fetches `incus` and `arca` from. It runs in the builder right after `build.sh`, in the same checkout, before
anything cleans it, because it signs with the checkout's test update key (the injected persistent one). `--server-url` is required: it is
the URL the tree will be served at, and it goes into the image's seed. `--apps` overrides the applications installed
from the tree (default `incus,arca`). `--target-id` writes `target.id` into the seed's `install.json`, so the installer
picks the one disk whose `/dev/disk/by-id` name contains that value instead of requiring exactly one disk.

```sh
# In the builder, after build.sh, in the same /srv/work/<name> checkout (not through in-builder.sh, which cleans it):
scripts/arca/tracer-installer.sh --server-url http://<address>:<port> --client-cert - --force-install < client.crt
# On the Incus host, an install rehearsal from those files (<address> is this host's address on the VM's network):
scripts/arca/vm-test.sh --project arcaos-dev --vm arcaos-installer --install-media <dir> --checks tracer
```

It writes, in one directory:

- `<ImageId>_<version>-installer.img`, the image with an install seed: applications `incus` and `arca` (or those named
  by `--apps`), provider `images` at that `server_url`, channel `stable` with updates checked `never` and no automatic
  reboot, `force_install` only with `--force-install`, and with `--client-cert` that certificate trusted by Incus. It
  installs onto the one disk it finds and refuses when it finds several; with `--target-id`, it installs onto the one
  disk whose `/dev/disk/by-id` name contains that value, and refuses when none or several match.
- `updates/`, a static tree in the layout incus-osd's `images` provider reads, made by the build's own
  `image-publisher`: `index.json` and `index.sjson`, and `<version>/` with `update.json`, `update.sjson`, and
  `<arch>/<app>.raw.gz` for every installed application, in channel `stable`. Both `.sjson` files are signed with the
  persistent test update key, which the image trusts, so plain `http` is enough. The tree holds no OS files, so the OS is never
  updated from it. The script reads it back the way incus-osd will: both signatures, one release, and exactly those
  applications, each unpacking to the built sysext.
- `seed/`, `RELEASE`, `OSNAME`, `base.manifest`, `kernel.BUILDINFO` and `SHA256SUMS`, which covers the image and every
  file under `updates/`.

On its first boot the installed system has no primary application, so incus-osd checks the server once even though
updates are checked `never`, and installs those applications. After that it does not check again on its own. The
target's firmware must be in Secure Boot Setup Mode, because the first boot enrolls the build's test keys.

With `--install-media <dir>`, `vm-test.sh` rehearses this. The seed's `server_url` must be `http://<address>:<port>`,
with `<address>` this host's address on the network of the project's default `eth0` and `<port>` (1024 or above) free
on every address; otherwise it refuses with exit 2. It boots an empty VM from a copy of the image as a USB disk, waits
for the install, stops the VM and detaches the disk, serves `updates/` on that address with a throwaway
`python3 -m http.server`, and boots the installed system without asking it for an update check. Besides the `tracer`
checks it checks `installed`, `media-removed`, `apps-from-server` (the server answered the VM's `GET` of `index.sjson`
and of each application's `.raw.gz` with 200) and `updates-off` (check frequency `never`, no automatic reboot, provider
`images` at the seed's URL). It always stops the server on exit. On any exit before the install disk is detached, it
also stops the VM and detaches the disk.

### Pinning an image to one disk

`set-target.sh` pins an existing installer image to one disk, by its `/dev/disk/by-id` name, for a machine where more
than one disk is present:

```sh
scripts/arca/set-target.sh <by-id name> [image dir]
```

It rewrites `seed/install.json`'s `target.id`, preserving `force_install` and the other options, packs the seed files
again (including `incus.json` and `network.json` when present), writes `seed/seed.tar` into the image at sector
4196352, reads it back, and rewrites and checks `SHA256SUMS`. The image directory defaults to the current directory. It
refuses a name with whitespace or `/`, and any name containing `ADATA`, `Samsung`, `990`, `Expansion`, `Seagate` or
`Flash_Disk` (case-insensitive): those disks this image must never install onto. A name that matches no disk makes the
installer refuse, not guess.

### Installing a laptop

Serve `updates/` at the `--server-url` the image was built with, from a machine on the laptop's network, until the
laptop has installed both applications. Any static file server works. With Python, from the installer directory:

```sh
sha256sum -c SHA256SUMS
python3 -m http.server --bind <address> --directory updates <port>
```

Write the image to a stick with `make-usb.sh`, on Linux or macOS, from the installer directory. It lists the USB
sticks (never the system disk), asks which one to use and for its name to be typed back, since the whole stick is
erased. It then checks the image against `SHA256SUMS`, writes it with a progress bar, reads the stick back and
prints the steps for booting the installer:

```sh
scripts/arca/make-usb.sh                 # the newest *-installer.img in the current directory
scripts/arca/make-usb.sh --list          # only list the sticks
scripts/arca/make-usb.sh --dry-run IMG   # every step except the write
```

Then boot the laptop from the stick.

When it asks for the install media to be removed, remove the stick. The laptop reboots into the installed system,
which downloads `incus` and `arca` from the server and installs them. Stop the server once both are listed. If the
server could not be reached during that boot, every later boot tries again until a primary application is installed.

## Releasing updates to nodes

Once a build exists at `/srv/artifacts/os/<version>/`, publish it into the update tree that nodes check. The tree uses
the layout and the signed `index.sjson`/`update.sjson` that incus-osd's `images` provider reads; both are signed with
the persistent update key, so any node installed from a build with the same CA verifies them over plain `http`.

```sh
# On the build host. Publishes the OS (UKI + usr images) and the incus and arca
# applications, and copies the tree to a local directory to serve.
scripts/arca/publish-update.sh --version <version> --serve-dir <dir> --channel stable

# Serve that directory to the node's network. Any static file server works; the
# LAN address and port are chosen here, at serve time, not baked into anything:
python3 -m http.server --bind <lan-address> --directory <dir> <port>
```

A node whose provider `server_url` is `http://<lan-address>:<port>` and whose update check frequency is a real interval
then finds and applies the newest build in its channel on its own. Republishing a later `--version` into the same tree
adds it; the node moves to it at its next check (and reboots if `auto_reboot` is set). Each release carries the OS
(UKI and `usr` images) and the applications named by `--apps` (default `incus,arca`).

New sticks that should keep themselves current are written with `tracer-installer.sh --auto-updates`, which seeds the
update policy as check-frequency `1h` and `auto_reboot true` (the default is `never`/`false`, for a one-off test
stick). Valid check frequencies are `never` or any positive Go duration (`30m`, `1h`, `24h`).

`publish-build.sh` is the builder-side half that `publish-update.sh` runs through `in-builder.sh`; it signs and
verifies the tree inside the builder. Keep the served tree and the persistent CA backed up together.

### Uploading the published tree

After `publish-update.sh` has produced the local tree, `upload-tree.sh` can mirror it to an S3-compatible bucket with
rclone. No real bucket exists yet. Keep the configuration outside the checkout and use a dedicated bucket or prefix:
files absent from the local tree are removed there. The source must be a complete, finished tree. Upload public update
certificates only, never signing keys. Run it on the build host, as the user whose timer runs `autopublish.sh`, on the
served copy: a tree owned by another user and the builder's `/srv/artifacts` tree are refused. An upload is refused
while an automatic publishing run (`~/.cache/arca-autopublish.lock`) or another upload
(`~/.cache/arca-upload-tree.lock`) holds its lock, and it holds both itself; `publish-update.sh` takes the upload lock
and refuses during an upload. It reads a hard-link snapshot taken next to the tree, and refuses when `index.sjson`
does not carry `index.json` or `index.json` lists a file that is missing from it or has another size. A signal stops
rclone before the snapshot is removed; a snapshot left by a killed upload is removed by a later run after a day; files
rewritten in place are not protected, so do not edit the tree by hand during an upload.

```sh
scripts/arca/upload-tree.sh --tree <dir> --config <external-config> --dry-run
scripts/arca/upload-tree.sh --tree <dir> --config <external-config>
```

The external config contains unquoted `key=value` lines: required `bucket`, `endpoint` (an HTTPS origin without
credentials or a path; plain HTTP only for the loopback hosts `127.0.0.1`, `localhost` and `[::1]`), `region`
(`auto` for R2), and `prefix` (relative path without a trailing slash). `prefix` is required and may not be empty;
the whole bucket becomes the mirror only with `mirror_bucket_root=yes` and no `prefix`.
Blank lines and lines beginning with `#` are allowed. Credentials come only from exported `RCLONE_S3_ACCESS_KEY_ID`
and `RCLONE_S3_SECRET_ACCESS_KEY`; `RCLONE_S3_SESSION_TOKEN` is optional. Never put credentials in the config,
command line, or checkout. The script ignores ambient rclone configuration, filters and logging settings.

Releases and public keys are copied and verified first, then the root `index.json` and `index.sjson` are copied.
Every remote file is read back and compared before stale files are removed; a final check requires an exact mirror.
Failures exit nonzero and show rclone's error lines with credential values blanked; failed readback leaves stale
files in place. Dry runs list changes without writing. Every run logs the full destination bucket/prefix.
Configure static HTTP(S) serving separately at the bucket/prefix, then point the node's `images` provider
`server_url` at that public tree URL; the S3 upload endpoint is not the serving URL. Signing and tree layout stay
unchanged. `scripts/arca/test/upload-tree.sh` proves this with `rclone serve s3` on loopback with the provisioned rclone 1.76.0
(Python 3 and ShellCheck also required), without a real bucket or image build. The proof refuses other rclone
versions and never downloads tools. `provision-builder.sh` installs the checksum-pinned release through
`provision-rclone.sh`, which `dev-vm.sh` pushes into the VM next to it (`scripts/arca/test/provision-push.sh` checks
that without a VM); existing builders can run that helper alone as root to update only rclone.

### Automatic publishing

`autopublish.sh` runs this on its own: when the publish branch moves, it builds the new commit, publishes it into the
`testing` channel with release notes, proves it on a canary VM installed from the current `stable` release
(`canary.sh`), and then promotes the same signed release to `stable` (`release-tree.sh`), or marks it failed with the
reason. `autopublish.sh --dry-run` prints the plan. `scripts/arca/units/` holds a user timer that runs it every 30
minutes, and `scripts/arca/test/autopublish.sh` tests its decisions with stubs
(`scripts/arca/test/publish-guards.sh` tests the publishing checks). See
[doc/reference/arca-publishing.md](../../doc/reference/arca-publishing.md).

## Migrating a node without reinstalling

A node installed from a build whose CA no longer exists cannot verify any signed update, so it can never be updated
through the normal path. `migrate-node.sh` moves such a node onto a persistent-CA build **without reinstalling** and
without the keyboard, through the node's own Incus (which this host's client certificate administers): a privileged
container on the node enters the node's namespaces and runs `arca-node-migrate` there. The helper lives in the
`incus-osd` module and reuses incus-osd's own update-apply code (`secureboot.UpdatePCR4Binding`, `systemd-sysupdate`);
it only supports a Secure-Boot-disabled node and refuses otherwise. The node then reboots into the new build and
updates itself normally.

```sh
# Build the one-shot helper (static) with the host's Go toolchain:
(cd incus-osd && CGO_ENABLED=0 go build -trimpath -o ~/.cache/arca-os/arca-node-migrate ./internal/arca/nodemigrate)

# Check everything first; this changes nothing on the node:
scripts/arca/migrate-node.sh --remote <node-remote> --version <12-digit> \
    --tree ~/.cache/arca-os/updates --server-url http://<lan-address>:<port> --check

# Then migrate (the same arguments, without --check):
scripts/arca/migrate-node.sh --remote <node-remote> --version <12-digit> \
    --tree ~/.cache/arca-os/updates --server-url http://<lan-address>:<port> --check-frequency 1h
```

`--tree` is the served tree `publish-update.sh` wrote; the build's files (UKI, the three `usr` images and every
application the node runs) are checked against its `update.json`. `--check` runs the host-side preflight, then pushes
the build into the container and runs `arca-node-migrate --check` on the node: it validates the TPM event log against
the TPM, checks that rehashing the ESP's boot binaries reproduces the measured PCR4, predicts the PCR4 of the new boot
loader and UKI, checks free space in the container, under `/var/lib` and on the ESP, and tests (then restores) the
systemd-boot one-shot variable. Nothing else is written.

**What changes on the node.** In incus-osd's apply order: the OS files are staged in `/var/lib/updates` and the
applications as version `<version>` under `/var/lib/incus-os-extensions`; the ESP's systemd-boot
(`EFI/systemd/systemd-bootx64.efi` and `EFI/BOOT/BOOTX64.EFI`) is replaced, atomically, with the new build's signed
binary, because PCR4 measures it and the new UKI's stub refuses a boot loader its CA did not sign; the new UKI's PCR11
signing key is put where `systemd-cryptenroll` reads it; the LUKS volumes are re-sealed with the recovery key files to
PCR 4+7+12+15 (the new boot loader and UKI, the unchanged PCR7, PCR12, an empty PCR15) and to the new key's PCR11
policy; `systemd-sysupdate` writes the partitions and the UKI; the next boot is selected by writing
`LoaderEntryOneShot` to efivarfs (bootctl refuses from a container). The reboot goes through
`POST /os/1.0/system/:reboot` with `{"next_boot_version":"newest"}`; the handler needs a JSON object body.

**Failures.** The helper runs detached from the session that starts it (a dropped connection does not stop it), logs
to `/root/migrate.out` in the container and, on the node, to `/run/arca-node-migrate.log` and the journal (identifier
`arca-node-migrate`, served by `GET /os/1.0/debug/log`; IncusOS's initrd removes unlisted files under `/var/log` at
boot, the journal persists), and the script polls it;
if the script itself is lost, `--resume` with the same arguments follows the run and finishes the steps after it. The
container is never deleted while the helper may still run. On any failure or interrupt after the ESP changed, the
helper rolls back every step even when one fails (staged applications and the new UKI removed, the boot loader and
the signing key restored, the next boot pointed at the running UKI) and re-seals the TPM last, to what is then on the
ESP. Exit 1 means the node boots its running build as before. Exit 3 prints **DO NOT REBOOT — rollback incomplete**
and keeps the container: fix what the output names before rebooting.

If the node still asks for its recovery passphrase on the new build's first boot, the re-seal did not take: type it
once, then `POST /os/1.0/system/security/:tpm-rebind` (`ForceUpdatePCRBindings`), which reseals from the now-running
system and reboots to an automatic unlock.

Always rehearse in a VM first (project `arcaos-dev`): reproduce the node's conditions, run `--check`, migrate, and
prove the new version boots, unlocks without the recovery key, and keeps its data, then publish a second build and
prove the node picks it up on its own.

## Component map

| Component | Files |
|---|---|
| Builder, toolchain, stock build and boot | `scripts/arca/{provision-builder,dev-vm,in-builder,build,vm-test}.sh` |
| A test-signed USB installer, and pinning its target disk | `scripts/arca/{tracer-installer,set-target}.sh` |
| Automatic updates and rollback on the node | `incus-osd/internal/update/arca_*.go`, `doc/reference/system/arca-updates.md`, `scripts/arca/test/updates-{build,vm}.sh` (VM proof) |
| Automatic publishing, canary and promotion | `scripts/arca/{autopublish,canary,release-tree,publish-update,publish-build}.sh`, `scripts/arca/units/`, `doc/reference/arca-publishing.md` |
| Binder kernel from Zabbly's tree | `kernel/`, `mkosi.sandbox/etc/apt/preferences.d/arca-kernel.pref` |
| `arca` as an IncusOS application | `incus-osd/internal/applications/app_arca*.go`, `mkosi.images/arca/`, `scripts/arca/{build-arca.sh,arca.version,arca.commit}` |
| Name, update URL, notice, patch-stack guard | `NOTICE`, `scripts/arca/PATCHES.md`, `scripts/arca/check-patch-stack.sh` |
| Always-on power profile ([POWER.md](POWER.md)) | `mkosi.images/base/mkosi.extra/usr/libexec/arca-power`, `mkosi.images/base/mkosi.extra/usr/lib/{systemd,udev}/**/arca-power*`, `scripts/arca/test/power.sh` |
| Signing keys | `scripts/arca/keys/` |
| Update server | `scripts/arca/r2/` |
| Kernel apt repository | `kernel/publish-apt.sh`, `.github/workflows/arca-kernel.yml` |
| CI runner | `scripts/arca/runner/` |
| Upstream sync, build and publish | `scripts/arca/ci/`, `.github/workflows/arca-{sync,build}.yml` |
| Installation | `scripts/arca/install/` |

Rows other than the first describe files that later changes add.
