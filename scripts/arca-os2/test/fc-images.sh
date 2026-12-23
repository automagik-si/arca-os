#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Exercise fc-images against a throwaway image, engine folder and settings.
set -euo pipefail

repo=$(cd "$(dirname "$0")/../../.." && pwd)
tmp=$(mktemp -d)
# A copy, so that the simulated power cut can tell this test's own process by its path.
script=$tmp/fc-images
cp "${ARCA_TEST_FC_IMAGES:-$repo/os2/mkosi.extra/usr/lib/arca-os2/fc-images}" "$script"
cp "$repo/os2/mkosi.extra/usr/lib/arca-os2/boot-message" "$tmp/"
export SIGNAL_OWN=$repo/scripts/arca-os2/test/signal-own.py CUT_SCRIPT=$script
trap 'chmod -R u+w "$tmp"; python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$tmp"' EXIT
src=$tmp/usr
images=$tmp/engine/images
files=(vmlinux workload.ext4 empty.ext4)
app=$images/$(printf '%064d' 7).v1.erofs

fail() { printf 'fc-images test: %s\n' "$*" >&2; exit 1; }
settings() { jq --arg images "$images" --arg jails "$1" '.images = $images | .jails = $jails' \
    "$repo/os2/mkosi.extra/usr/lib/arca-os2/firecracker.json" >"$tmp/firecracker.json"; }
trial_is() { printf '#!/bin/sh\necho %s\n' "'{\"trying\": $1}'" >"$tmp/os-update"; }
same_boot() { ARCA_FC_IMAGES_SOURCE=$src ARCA_FC_IMAGES_SETTINGS=$tmp/firecracker.json ARCA_FC_IMAGES_RUN=$tmp/run sh "$script" >"$tmp/log" 2>&1; }
sync_images() { PATH=${real_path:-$PATH} rm -rf "$tmp/run"; same_boot; }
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
    # The previous version's files stay under a name that the helper refuses.
    [[ $(find "$images" -mindepth 1 ! -name '.*.old' | wc -l) == 4 ]] || fail "$1: files were left behind"
}
image_is() { for file in "${files[@]}"; do printf 'version %s of %s\n' "$1" "$file" >"$src/$file"; done; }

# These stand in for a full volume, a copy that comes out short, and a power cut before step CUT.
real_path=$PATH
mkdir "$tmp/bin"
cat >"$tmp/bin/cp" <<'STUB'
#!/bin/sh
name=${0##*/}
for target; do :; done
step=$(($(cat "$STEPS") + 1))
echo "$step" >"$STEPS"
if [ "$step" = "${CUT:-}" ]; then PATH=$REAL_PATH exec python3 -IS "$SIGNAL_OWN" KILL "$CUT_SCRIPT" "$PPID"; fi
if [ "$name" = cp ]; then
    case "$target" in ${NO_SPACE:-none}) echo half >"$target"; exit 1 ;; esac
    if [ -n "${SHORT:-}" ]; then echo half >"$target"; exit 0; fi
fi
PATH=$REAL_PATH exec "$name" "$@"
STUB
chmod +x "$tmp/bin/cp"
for tool in mv rm ln chmod sync; do ln -s cp "$tmp/bin/$tool"; done
with_stubs() { echo 0 >"$tmp/steps"; STEPS=$tmp/steps REAL_PATH=$real_path PATH=$tmp/bin:$real_path "$@"; }

# Bind mounts of the settings file, without root.
cat >"$tmp/bin/umount" <<'STUB'
#!/bin/sh
case "${0##*/}" in
    findmnt) for target; do :; done; [ -e "$target.under" ] ;;
    mount) mv "$3" "$3.under"; cp "$2" "$3" ;;
    umount) mv "$1.under" "$1" ;;
esac
STUB
chmod +x "$tmp/bin/umount"
for tool in mount findmnt; do ln -s umount "$tmp/bin/$tool"; done
mounts() { mkdir -p "$tmp/mounts"; cp -P "$tmp/bin/"{mount,umount,findmnt} "$tmp/mounts/"; PATH=$tmp/mounts:$PATH "$@"; }

mkdir -p "$src" "$images" "$tmp/engine/jails"
trial_is false
chmod +x "$tmp/os-update"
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
    image_is "$version"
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

# On a full volume, with a jail that still holds the old kernel, a failed update leaves the old set as it was.
ln "$images/vmlinux" "$tmp/engine/jails/running"
before=$(stat -c '%i %Y' "${files[@]/#/$images/}")
for full in '*' '*workload*' '*empty*'; do
    image_is 3
    NO_SPACE=$full with_stubs refuses 'cannot install'
    [[ $(stat -c '%i %Y' "${files[@]/#/$images/}") == "$before" ]] || fail 'a failed update changed the old set'
    image_is 1
    NO_SPACE='*' with_stubs sync_images || fail 'the old version did not come back on a full volume'
    in_step 'fallback after a failed update'
done
image_is 3
SHORT=1 with_stubs refuses 'cannot install'
[[ $(stat -c '%i %Y' "${files[@]/#/$images/}") == "$before" ]] || fail 'a short copy was installed'

# After a finished update the previous version comes back without a copy.
sync_images
in_step 'update to version 3'
for version in 1 3 1; do
    image_is "$version"
    NO_SPACE='*' with_stubs sync_images || { cat "$tmp/log" >&2; fail "version $version needed space"; }
    in_step "return to version $version on a full volume"
done

# A power cut before any step, of an update that copies and of a return that only renames.
for update in copy rename; do
    cut=0
    while :; do
        cut=$((cut + 1))
        [[ $cut -lt 100 ]] || fail 'the update never finished'
        next=3 space=none
        if [[ $update == copy ]]; then next=1$cut; else space='*'; fi
        image_is "$next"
        if [[ $update == rename ]]; then
            sync_images
            image_is 1
            sync_images
            image_is 3
        fi
        # The shell reports the kill on stderr.
        if { CUT=$cut NO_SPACE=$space with_stubs sync_images; } 2>/dev/null; then break; fi
        [[ $(cat "$tmp/steps") == "$cut" ]] || { cat "$tmp/log" >&2; fail "$update: failed before the cut at step $cut"; }
        image_is 1
        NO_SPACE='*' with_stubs sync_images || { cat "$tmp/log" >&2; fail "$update: no fallback after a cut at step $cut"; }
        in_step "$update cut at step $cut"
    done
    [[ $cut -gt 6 ]] || fail "$update: only $cut steps were cut"
    in_step "$update finished"
    image_is 1
    sync_images
done

# A half copy from an earlier boot goes first, because it may hold the space that the new copy needs.
printf half >"$images/.vmlinux.part"
image_is 4
NO_SPACE='*' with_stubs refuses 'cannot install'
[[ -z $(find "$images" -name '*.part') ]] || fail 'a half copy was left'
printf half >"$images/.vmlinux.part"
CUT=3 with_stubs sync_images 2>/dev/null || :
[[ ! -e $images/.vmlinux.part ]] || fail 'the old half copy was not removed first'
image_is 1
sync_images
in_step 'half copy'

# An older version that comes back after a failed trial may read the same folder and cannot put its files back. So a trial
# with settings that are the machine's own leaves that folder alone, and changes it only once the version is confirmed.
for version in 5 1; do image_is "$version"; sync_images; done
own=$(cat "$tmp/firecracker.json")
before=$(stat -c '%n %i %Y' "$images"/*)
image_is 6
trial_is true
helper_reads() { jq -r .images "$tmp/firecracker.json"; }
for boot in first second; do
    [[ ! -e $tmp/firecracker.json.under ]] || mv "$tmp/firecracker.json.under" "$tmp/firecracker.json"
    mounts sync_images || { cat "$tmp/log" >&2; fail "the $boot trial failed"; }
    [[ $(stat -c '%n %i %Y' "$images"/*) == "$before" ]] || fail "the $boot trial changed the files of the installed version"
    [[ $(helper_reads) == "$images/.trial" && $(cat "$tmp/firecracker.json.under") == "$own" ]] || fail "the $boot trial does not use its own folder"
    for file in "${files[@]}"; do cmp "$src/$file" "$images/.trial/$file"; done
    [[ $(cat "$images/.trial/${app##*/}") == app && $(stat -c %a "$images/.trial") == $(stat -c %a "$images") ]] || fail 'the trial misses an app image'
done
printf new >"$images/.trial/new.erofs"
trial_is false
mounts same_boot || { cat "$tmp/log" >&2; fail 'the confirmed version failed'; }
[[ $(helper_reads) == "$images" && $(cat "$tmp/firecracker.json") == "$own" && ! -e $tmp/firecracker.json.under && ! -e $images/.trial ]] || fail 'the trial did not end'
[[ $(cat "$images/new.erofs") == new ]] || fail 'an app image of the trial is lost'
rm -f "$images/new.erofs"
in_step 'confirmed version'
# With the link to the settings of the image, an older version either has its files in /usr or puts them back itself.
trial_is true
mv "$tmp/firecracker.json" "$tmp/image.json"
ln -s image.json "$tmp/firecracker.json"
image_is 1
mounts sync_images
in_step 'trial with the settings of the image'
rm "$tmp/firecracker.json"
# A file of the machine that still names the folder in /usr of an older image, from which the helper cannot link.
jq --arg images "$src" '.images = $images' "$tmp/image.json" >"$tmp/firecracker.json"
trial_is false
mounts sync_images || { cat "$tmp/log" >&2; fail 'settings of an older image are not accepted'; }
[[ $(helper_reads) == "$images" ]] || fail 'the helper still reads the folder in /usr'
in_step 'settings of an older image'
rm "$tmp/firecracker.json.under"
mv "$tmp/image.json" "$tmp/firecracker.json"

# A read error in the second look at a good kernel fails the boot and never brings in the previous version.
mkdir "$tmp/bad-read"
cat >"$tmp/bad-read/cmp" <<'STUB'
#!/bin/sh
for target; do :; done
if [ "${target##*/}" = vmlinux ]; then
    echo look >>"$LOOKS"
    [ "$(grep -c '' "$LOOKS")" -lt 2 ] || exit 2
fi
PATH=$REAL_PATH exec cmp "$@"
STUB
chmod +x "$tmp/bad-read/cmp"
for version in 4 1; do image_is "$version"; sync_images; done
[[ -f $images/.vmlinux.old ]] || fail 'no previous version to test with'
LOOKS=$tmp/looks REAL_PATH=$real_path PATH=$tmp/bad-read:$real_path refuses 'differs from the running version'
in_step 'read error'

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
