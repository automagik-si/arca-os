#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Exercise fc-images against a throwaway image, engine folder and settings.
set -euo pipefail

repo=$(cd "$(dirname "$0")/../../.." && pwd)
script=${ARCA_TEST_FC_IMAGES:-$repo/os2/mkosi.extra/usr/lib/arca-os2/fc-images}
tmp=$(mktemp -d)
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
src=$tmp/usr
images=$tmp/engine/images
files=(vmlinux workload.ext4 empty.ext4)
app=$images/$(printf '%064d' 7).v1.erofs

fail() { printf 'fc-images test: %s\n' "$*" >&2; exit 1; }
settings() { jq --arg images "$images" --arg jails "$1" '.images = $images | .jails = $jails' \
    "$repo/os2/mkosi.extra/usr/lib/arca-os2/firecracker.json" >"$tmp/firecracker.json"; }
sync_images() { ARCA_FC_IMAGES_SOURCE=$src ARCA_FC_IMAGES_SETTINGS=$tmp/firecracker.json sh "$script" >"$tmp/log" 2>&1; }
refuses() {
    ! sync_images || fail "accepted: $1"
    grep -Fq "$1" "$tmp/log" || { cat "$tmp/log" >&2; fail "expected: $1"; }
}
in_step() {
    local file
    for file in "${files[@]}"; do
        cmp "$src/$file" "$images/$file" || fail "$1: $file differs from the image"
        [[ $(stat -c '%F %a %u' "$images/$file") == "regular file 444 $(id -u)" ]] || fail "$1: wrong type, mode or owner on $file"
        ln "$images/$file" "$tmp/engine/jails/link" || fail "$1: $file cannot be linked into a jail"
        rm -f "$tmp/engine/jails/link"
    done
    [[ $(cat "$app") == app ]] || fail "$1: the app image did not survive"
    [[ $(find "$images" -mindepth 1 | wc -l) == 4 ]] || fail "$1: files were left behind"
}

mkdir -p "$src" "$images" "$tmp/engine/jails"
for file in "${files[@]}"; do printf 'version 1 of %s\n' "$file" >"$src/$file"; done
printf app >"$app"
settings "$tmp/engine/jails"
sync_images || { cat "$tmp/log" >&2; fail 'the first boot failed'; }
in_step 'first boot'

# A boot that finds everything in place rewrites nothing.
before=$(stat -c '%i %Y' "${files[@]/#/$images/}")
sync_images
[[ $(stat -c '%i %Y' "${files[@]/#/$images/}") == "$before" ]] || fail 'files in place were rewritten'

# An update or a rollback changes the image; same size, so only the content tells.
for version in 2 1; do
    for file in "${files[@]}"; do printf 'version %s of %s\n' "$version" "$file" >"$src/$file"; done
    sync_images
    in_step "change to version $version"
done

# Files altered or replaced on the volume, a jail's link to an old kernel.
ln "$images/vmlinux" "$tmp/engine/jails/old"
chmod 0644 "$images/vmlinux"
printf 'Version 1 of vmlinux\n' >"$images/vmlinux"
chmod 0444 "$images/vmlinux"
rm -f "$images/workload.ext4" "$images/empty.ext4"
install -m 0444 "$src/workload.ext4" "$tmp/linked"
ln -s "$tmp/linked" "$images/workload.ext4"
mkdir "$images/empty.ext4"
sync_images
in_step 'altered files'
[[ $(cat "$tmp/engine/jails/old") == 'Version 1 of vmlinux' ]] || fail 'the copy wrote through a jail link'
chmod 0666 "$images/vmlinux"
printf half >"$images/.empty.ext4.part"
sync_images
in_step 'writable kernel'

# A copy that fails, as on a full volume, leaves no bad file for the helper to boot.
mkdir "$tmp/bin"
printf '%s\n' '#!/bin/sh' 'for target; do :; done' 'echo half >"$target"' 'exit 1' >"$tmp/bin/cp"
chmod +x "$tmp/bin/cp"
for file in "${files[@]}"; do chmod 0644 "$images/$file"; done
printf 'altered\n' | tee "$images/vmlinux" >"$images/workload.ext4"
PATH=$tmp/bin:$PATH refuses 'cannot install vmlinux'
[[ $(ls -A "$images") == "${app##*/}" ]] || fail 'a failed copy left a boot file'
sync_images
in_step 'after a failed copy'

settings /proc
refuses 'are on different file systems'
settings "$tmp/engine/jails"
if [[ $(id -u) == 0 ]]; then
    # Root ignores modes, so use a read-only mount and a second file system.
    # shellcheck disable=SC2016
    env script="$script" tmp="$tmp" images="$images" ARCA_FC_IMAGES_SOURCE="$src" ARCA_FC_IMAGES_SETTINGS="$tmp/firecracker.json" \
        unshare -m sh -euc '
        mount --bind "$images" "$images"
        mount -o remount,bind,ro "$images"
        ! sh "$script" 2>"$tmp/log"
        grep -Fq "is read-only" "$tmp/log"
        umount "$images"
        mount -t tmpfs none "$images"
        ! sh "$script" 2>"$tmp/log"
        grep -Fq "are on different file systems" "$tmp/log"' || { cat "$tmp/log" >&2; fail 'accepted a read-only or separate mount'; }
else
    chmod 0555 "$images"
    refuses 'is read-only'
    chmod 0755 "$images"
fi
mv "$images" "$tmp/engine/elsewhere"
ln -s elsewhere "$images"
refuses 'is not a folder'
