#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/arca-os2/common.sh
source "$here/common.sh"
[[ $# == 3 ]] || die "usage: $0 ARTIFACT_DIR EXTRA_TREE SCRATCH"
src=$(realpath -e "$1")
pins=$here/../arca
tree=$2
work=$3
dest=$tree/usr/share/arca/firecracker
version=v1.18.0
archive_sha=1ac8eec866dd5eea14efecf6323e22b23eea24054545338a5b34bc5bca6623cd
release=$(cat "$pins/arca.version")
release_binary=arca-${release#v}-linux-x86_64
release_sha=$(awk -v name="$release_binary" '$2 == name || $2 == "*" name {print $1}' "$pins/arca.SHA256SUMS")
[[ $release_sha =~ ^[0-9a-f]{64}$ ]] || die 'missing or ambiguous pinned x86-64 Arca release digest'
files=(arca arca-fc-helper arca-fc-agent vmlinux workload.ext4 empty.ext4 ARCA_COMMIT)
for file in "${files[@]}" SHA256SUMS; do
    [[ -s $src/$file && ! -L $src/$file ]] || die "missing regular input $file"
done
# Use only digests for the named inputs, never arbitrary paths supplied by a manifest.
for file in "${files[@]}"; do
    sum=$(awk -v name="$file" '$2 == name || $2 == "*" name {print $1}' "$src/SHA256SUMS")
    [[ $sum =~ ^[0-9a-f]{64}$ ]] || die "missing or ambiguous SHA-256 for $file"
    [[ $file != arca || $sum == "$release_sha" ]] || die 'arca SHA-256 differs from the pinned x86-64 release'
    printf '%s  %s\n' "$sum" "$src/$file" | sha256sum -c --quiet -
done
commit=$(cat "$src/ARCA_COMMIT")
expected_commit=$(cat "$pins/arca.commit")
[[ $commit =~ ^[0-9a-f]{40}$ && $commit == "$expected_commit" ]] || die 'ARCA_COMMIT differs from the pinned Arca revision'
for file in arca arca-fc-helper arca-fc-agent vmlinux; do
    LC_ALL=C readelf -h "$src/$file" | grep -F 'Advanced Micro Devices X86-64' >/dev/null ||
        die "$file is not an x86-64 ELF"
done
for file in workload.ext4 empty.ext4; do
    [[ $(blkid -p -s TYPE -o value "$src/$file") = ext4 ]] || die "$file is not ext4"
done
# Check the packaged guest agent's bytes without mounting the workload image.
debugfs -R "dump /usr/local/sbin/arca-fc-agent $work/guest-agent" "$src/workload.ext4" >/dev/null 2>&1
cmp "$src/arca-fc-agent" "$work/guest-agent" || die 'workload.ext4 does not contain the pinned guest agent'
# What every app start needs from the guest. A guest without it boots, takes the agent's bytes and then runs no app.
grep -aqF 'cannot find valid erofs superblock' "$src/vmlinux" || die 'vmlinux has no EROFS, so it cannot mount an app image'
guest() { debugfs -R "$1" "$src/workload.ext4" 2>/dev/null; }
for file in /usr/bin/ip /usr/bin/dbus-daemon /usr/lib/x86_64-linux-gnu/libnss_systemd.so.2; do
    guest "stat $file" | grep -F 'Type: regular' >/dev/null || die "workload.ext4 has no $file, which the guest agent needs"
done
for database in passwd group; do
    guest 'cat /etc/nsswitch.conf' | grep -E "^$database:.*[[:space:]]systemd([[:space:]]|\$)" >/dev/null ||
        die "workload.ext4 does not look up $database in systemd, where an app's account is"
done
guest 'cat /etc/sysctl.d/60-arca-workload.conf' | grep -F 'net.ipv4.ip_unprivileged_port_start = 0' >/dev/null ||
    die 'workload.ext4 does not let an app listen on a port below 1024'

install -D -m0755 "$src/arca" "$tree/usr/local/bin/arca"
install -m0755 "$here/arca-witness" "$tree/usr/local/bin/arca-witness"
install -D -m0755 "$src/arca-fc-helper" "$tree/usr/local/sbin/arca-fc-helper"
install -d -m0755 "$dest"
for file in vmlinux workload.ext4 empty.ext4; do
    cp --reflink=auto --sparse=always "$src/$file" "$dest/"
    chmod 0644 "$dest/$file"
done
archive=firecracker-$version-x86_64.tgz
curl -fsSL --proto '=https' --retry 3 -o "$work/$archive" \
    "https://github.com/firecracker-microvm/firecracker/releases/download/$version/$archive"
printf '%s  %s\n' "$archive_sha" "$work/$archive" | sha256sum -c --quiet -
for program in firecracker jailer; do
    tar -xOzf "$work/$archive" "release-$version-x86_64/$program-$version-x86_64" > "$dest/$program"
    chmod 0755 "$dest/$program"
done
{
    printf 'arca_commit=%s\nfirecracker_version=%s\nfirecracker_archive_sha256=%s\n' "$commit" "$version" "$archive_sha"
    cd "$tree"
    sha256sum -- usr/local/bin/{arca,arca-witness} usr/local/sbin/arca-fc-helper \
        usr/share/arca/firecracker/{firecracker,jailer,vmlinux,workload.ext4,empty.ext4}
} > "$dest/artifacts.txt"
