#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Runs storage-pools against simulated drives: real files, wipefs, cmp and dd; lsblk, repart and LVM are fakes.
set -euo pipefail
export PATH=$PATH:/usr/sbin:/sbin

repo=$(cd "$(dirname "$0")/../../.." && pwd)
lib=$repo/os2/mkosi.extra/usr/lib/arca-os2
tmp=$(mktemp -d)
trap 'python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$tmp"' EXIT
stub=$tmp/bin
dev=$tmp/dev
mkdir -p "$stub" "$tmp/lib"

for name in storage-pools drives; do
    sed -E -e "s,/dev/(disk|mapper|console|tty0),$dev/\1,g; s,/run/arca-os,$tmp/run/arca-os,g" \
        -e "s|/var/lib/arca-os2|$tmp/state|g; s|/etc/arca-os|$tmp/etc|g; s|=/usr/lib/arca-os2|=$lib|" \
        -e "s,/usr/lib/systemd/systemd-cryptsetup,systemd-cryptsetup,; s,\[ -b ,[ -e ,g; s,--kill-after=10 180,--kill-after=1 40," \
        "$lib/$name" >"$tmp/lib/$name"
done
# Every storage-pools process reads this file first, so POOL_PID names exactly the process a simulated power loss ends.
printf 'export POOL_PID=$$\nboot_message() { echo "$*" >&2; }\n' >"$tmp/lib/boot-message"
chmod +x "$tmp/lib/storage-pools"

cat >"$stub/fake" <<'PY'
#!/usr/bin/env python3
import glob, json, os, re, signal, subprocess, sys, time, uuid
from pathlib import Path

tool, args = os.path.basename(sys.argv[0]), sys.argv[1:]
root = Path(os.environ["WORLD"])
world = json.loads((root / "world.json").read_text())
dev = str(root / "dev")
drives, parts = world["drives"], world["parts"]
line = " ".join(args)
with open(root / "calls", "a") as log:
    log.write(f"{tool} {line}\n")

def end_pool():
    "Never the parent process: when the pool is gone already, that is the user's systemd and SIGKILL ends the whole session."
    pid = int(os.environ["POOL_PID"])
    try:
        pool = os.pidfd_open(pid)
        command = Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")
    except (ProcessLookupError, FileNotFoundError):
        sys.exit("the pool ended before its power loss")
    if os.fsencode(root / "lib/storage-pools") not in command:
        sys.exit(f"process {pid} is not the pool of this test")
    signal.pidfd_send_signal(pool, signal.SIGKILL)

def crash(point):
    if world.get("crash") == point:
        world["crash"] = ""
        save()
        end_pool()
        sys.exit(1)

def save():
    "In one step, because the time limit can end this process at any point."
    new = root / f"world.{os.getpid()}"
    new.write_text(json.dumps(world))
    new.replace(root / "world.json")

def rows(target, d):
    "The devices lsblk lists: every drive or one device, with its children unless -d is given."
    names = [target] if target else sorted(drives)
    for name in names:
        yield name
        if not d:
            for child in sorted((p for p in parts if parts[p]["drive"] == name), key=lambda p: parts[p]["n"]):
                yield from rows(child, d)
            for child in [m for m, part in world["maps"].items() if part == name] + [v for v, pv in world["active"].items() if pv == name]:
                yield from rows(child, d)

def cell(name, column):
    drive, part = drives.get(name), parts.get(name)
    kind = "disk" if drive else "part" if part else "crypt" if name in world["maps"] else "lvm"
    return str({
        "NAME": name, "TYPE": kind, "SERIAL": drive and drive["serial"], "TRAN": drive and drive.get("tran", "nvme"),
        "MOUNTPOINTS": "", "PARTN": part and part["n"], "PARTLABEL": part and part["label"], "PARTUUID": part and part["uuid"],
        "PKNAME": part and part["drive"], "FSTYPE": "LVM2_member" if name in drives | parts and vg_on(name) else "",
    }[column] or "")

def vg_on(device):
    with open(os.path.realpath(device), "rb") as f:
        marker = re.match(rb"LVM2 (\S+) (\S+) (\d)", f.read(200))
    return [x.decode() for x in marker.groups()] if marker else None

def write_vg(device, name, ident, pool):
    with open(os.path.realpath(device), "r+b") as f:
        f.write(f"LVM2 {name} {ident} {pool} ".encode())

if tool == "lsblk":
    flags, columns, target = args[0], args[1].split(","), args[2] if len(args) > 2 else None
    if target and target not in drives | parts | world["maps"]:
        sys.exit(32)
    for name in rows(target, "d" in flags):
        print(" ".join(cell(name, c) for c in columns))
elif tool == "systemd-repart":
    crash("before-repart")
    drive = args[-1]
    definitions = re.search(r"--definitions=(\S+)", line)[1]
    text = "".join(Path(p).read_text() for p in sorted(glob.glob(definitions + "/**/*.conf", recursive=True)))
    if "--empty=require" in args and subprocess.run(["wipefs", "--noheadings", drive], capture_output=True).stdout:
        sys.exit(77)
    for old in [p for p in parts if parts[p]["drive"] == drive]:
        del parts[old]
    subprocess.run(["sfdisk", "-q", "--wipe", "always", drive], input=b"label: gpt\n,\n", check=True)
    part = drive + "p1"
    Path(part).write_bytes(b"\0" * (4 << 20))
    parts[part] = {"drive": drive, "n": 1, "label": "arca-pool1", "uuid": re.search(r"^UUID=(.*)", text, re.M)[1],
                   "luks": "Encrypt=off" not in text}
    save()
    crash("after-repart")
elif tool == "cryptsetup":
    if args[0] == "isLuks":
        sys.exit(not parts[args[1]].get("luks"))
    print('{"tokens":{"0":{"type":"systemd-tpm2"}}}')
elif tool == "systemd-cryptsetup":
    mapper = f"{dev}/mapper/{args[1]}"
    os.symlink(args[2], mapper)
    world["maps"][mapper] = args[2]
    save()
elif tool == "systemd-cryptenroll":
    print("SECRET-RECOVERY-KEY")
elif tool == "lvm":
    verb = args.pop(0)
    if "--devices" in args:
        at = args.index("--devices")
        devices = [args[at + 1]]
        if world.get("hang") == devices[0]:
            time.sleep(60)
        if world.get("dead") == devices[0]:
            sys.exit(5)
    else:
        devices = [d for d in drives | parts if d not in world["maps"].values()] + list(world["maps"])
    found = {d: vg_on(d) for d in devices if vg_on(d)}
    name = args[-1].split("/")[0]
    mine = [d for d in found if found[d][0] == name]
    if verb == "vgcreate":
        if mine:
            sys.exit(5)
        write_vg(devices[0], args[-2], uuid.uuid4().hex, 0)
        crash("vgcreate")
    elif verb == "pvs":
        print(" ", found[devices[0]][0] if found else "")
    elif verb == "vgs" and name == "vg_name":
        for vg in found.values():
            print(" ", vg[0])
    elif not mine:
        sys.exit(5)
    elif verb == "lvcreate":
        write_vg(mine[0], name, found[mine[0]][1], 1)
        world["active"][f"{dev}/mapper/{name}-pool"] = mine[0]
        save()
        crash("lvcreate")
    elif verb == "lvchange" and "-ay" in args:
        world["active"][f"{dev}/mapper/{name}-pool"] = mine[0]
        save()
    elif verb == "vgchange":
        world["active"].pop(f"{dev}/mapper/{name}-pool", None)
        save()
    elif verb in ("vgs", "lvs"):
        print(" ", {"vg_free_count": "20000", "vg_uuid": found[mine[0]][1], "lv_size": "83000000000",
                    "segtype,lv_active,lv_health_status": f"thin-pool|active|{world.get('health', '')}"}[args[args.index("-o") + 1]])
PY
chmod +x "$stub/fake"
for name in lsblk systemd-repart cryptsetup systemd-cryptsetup systemd-cryptenroll lvm; do ln -s fake "$stub/$name"; done
printf '#!/bin/sh\nexit 0\n' | tee "$stub/udevadm" >"$stub/sync"
printf '#!/bin/sh\nexec stat -c %%s "$2"\n' >"$stub/blockdev"
chmod +x "$stub/udevadm" "$stub/sync" "$stub/blockdev"

world() { python3 - "$tmp/world.json" "$1" <<'PY'
import json, sys
from pathlib import Path
path = Path(sys.argv[1])
world = json.loads(path.read_text())
drives, parts = world["drives"], world["parts"]
exec(sys.argv[2])
path.write_text(json.dumps(world))
PY
}
system=$dev/nvme0n1
data=$dev/nvme1n1
spare=$dev/nvme2n1
# A freshly provisioned node: the system drive with its empty pool partition, a blank data drive and a blank spare.
fresh() {
    python3 -c 'import shutil,sys; [shutil.rmtree(p, ignore_errors=True) for p in sys.argv[1:]]' \
        "$dev" "$tmp/run" "$tmp/state" "$tmp/etc"
    mkdir -p "$dev/mapper" "$dev/disk/by-id" "$tmp/run/arca-os2" "$tmp/state/storage" "$tmp/etc"
    truncate -s 64M "$system" "$data" "$spare"
    truncate -s 4M "${system}p11"
    ln -s "$data" "$dev/disk/by-id/nvme-Model_DATA0001"
    printf '%s\n' "$system" >"$tmp/run/arca-os2/disk"
    printf 'volume_root=%s\n' "${1:-none-opt-in}" >"$tmp/run/arca-os2/posture"
    printf '{"drives":{},"parts":{},"maps":{},"active":{}}' >"$tmp/world.json"
    world "
drives.update({'$system': {'serial': 'SYSTEM001'}, '$data': {'serial': 'DATA0001'}, '$spare': {'serial': 'SPARE001'}})
parts['${system}p11'] = {'drive': '$system', 'n': 11, 'label': 'arca-pool0', 'uuid': '11111111-2222-4333-8444-555555555555', 'luks': '${1:-}' != ''}"
}
reboot() {
    rm -f "$dev/mapper/"*
    printf 'volume_root=%s\n' "$(sed -n 's/^volume_root=//p' "$tmp/run/arca-os2/posture")" >"$tmp/run/arca-os2/posture"
    world 'world["maps"] = {}; world["active"] = {}'
}
seed() { printf '%s\n' "$@" >"$tmp/etc/storage.conf"; }
start() {
    : >"$tmp/calls"
    WORLD=$tmp PATH="$stub:$PATH" "$tmp/lib/storage-pools" >"$tmp/log" 2>&1 || { cat "$tmp/log" >&2; exit 1; }
    [[ $(stat -c %a "$tmp/run/arca-os/storage-pools.json") == 644 ]]
}
# expect FILTER: the report satisfies the jq filter.
expect() { jq -e "$1" "$tmp/run/arca-os/storage-pools.json" >/dev/null || {
    printf 'line %s: report does not satisfy %s\n' "${BASH_LINENO[0]}" "$1" >&2
    cat "$tmp/run/arca-os/storage-pools.json" "$tmp/log" "$tmp/calls" >&2
    exit 1
}; }
good0='(.pools[0] | .vg == "vg_nvme0" and .thinPool == "thin0" and .serial == "SYSTEM001" and .sizeBytes == 83000000000 and (has("error") | not))'
good1='(.pools[1] | .vg == "vg_nvme1" and .thinPool == "thin1" and .serial == "DATA0001" and .sizeBytes == 83000000000 and (has("error") | not))'
# The data pool is refused with the given reason, no byte of the drives changes, and pool0 still works.
refused() {
    local before
    before=$(cat "$data" "$spare" | sha256sum)
    start
    expect "$good0 and (.pools[1].error | contains(\"$1\"))"
    [[ $(cat "$data" "$spare" | sha256sum) == "$before" ]] || { printf 'a refused drive was written: %s\n' "$1" >&2; exit 1; }
    if grep -q '^systemd-repart' "$tmp/calls"; then exit 1; fi
}
no_creation() { if grep -Eq '^(systemd-repart|lvm (vgcreate|lvcreate))' "$tmp/calls"; then cat "$tmp/calls" >&2; exit 1; fi; }

# A single-drive node, and its next boot, which only activates.
fresh
start
expect ".schema == 1 and (.pools | length) == 1 and $good0 and .pools[0].encrypted == false"
grep -Fxq 'volume_arca-pool0=none-opt-in' "$tmp/run/arca-os2/posture"
reboot
start
expect "(.pools | length) == 1 and $good0"
no_creation
# A disk installed before pools existed reports none.
fresh
world "parts.clear()"
start
expect '. == {schema: 1, pools: []}'
# Data nobody recorded is never taken for an empty pool.
fresh
printf 'x' | dd of="${system}p11" bs=1 seek=4096 conv=notrunc status=none
start
expect '.pools[0].error | contains("data this node did not write")'
no_creation

# A blank data drive named by serial or by-id link.
for name in DATA0001 "$dev/disk/by-id/nvme-Model_DATA0001"; do
    fresh
    seed "data=$name"
    start
    expect "$good0 and $good1"
    grep -q '^systemd-repart .*--empty=require' "$tmp/calls"
    reboot
    start
    expect "$good0 and $good1"
    no_creation
done
[[ $(cat "$spare" | tr -d '\000' | wc -c) == 0 ]]

# Existing content needs consent for exactly that drive, and a used consent never applies again.
printf 'label: gpt\n,\n' >"$tmp/table"
fresh
sfdisk -q "$data" <"$tmp/table"
seed data=DATA0001
refused 'add erase=DATA0001'
seed "data=$dev/disk/by-id/nvme-Model_DATA0001" erase=SPARE001
refused 'erase= names SPARE001'
seed data=DATA0001 erase=DATA0001
start
expect "$good1"
grep -q '^systemd-repart .*--empty=force' "$tmp/calls"
if grep -q erase "$tmp/etc/storage.conf"; then exit 1; fi
reboot
start
expect "$good1"
no_creation
# DRBD metadata sits at the end of a drive, where wipefs reports nothing.
fresh
printf 'x' | dd of="$data" bs=1 seek=67104768 conv=notrunc status=none
seed data=DATA0001
refused 'is not blank'
# An active volume group on a drive given up with consent is switched off first.
fresh
seed data=DATA0001 erase=DATA0001
printf 'LVM2 old 00 1 ' | dd of="$data" conv=notrunc status=none
world "world['active']['$dev/mapper/old-pool'] = '$data'"
start
expect "$good1"

# Names that do not single out one spare NVMe drive.
fresh
seed data=SYSTEM001
refused 'names the system drive'
seed data=MISSING1
refused 'no drive matches MISSING1'
seed data=nvme1n1
refused 'invalid storage.conf'
seed data=DATA0001
world "drives['$spare']['serial'] = 'DATA0001'"
refused 'several drives report the serial DATA0001'
fresh
seed data=DATA0001
world "drives['$data']['tran'] = 'sata'"
refused 'is not an NVMe drive'

# A simulated power loss ends the pool of this test and no other process.
fresh
world "world['crash'] = 'before-repart'"
sleep 60 &
bystander=$!
if WORLD=$tmp POOL_PID=$bystander "$stub/systemd-repart" "$data" 2>"$tmp/log"; then exit 1; fi
grep -q 'is not the pool of this test' "$tmp/log"
kill "$bystander"

# Power loss at any step of either pool ends in a working pool, and never in a second erase.
for point in before-repart after-repart vgcreate lvcreate; do
    for consent in '' erase=DATA0001; do
        fresh
        [[ -z $consent ]] || sfdisk -q "$data" <"$tmp/table"
        start
        seed data=DATA0001 $consent
        world "world['crash'] = '$point'"
        start
        expect "$good0 and .pools[1].error == \"preparation did not finish\""
        reboot
        start
        expect "$good0 and $good1"
    done
done
for point in vgcreate lvcreate; do
    fresh
    world "world['crash'] = '$point'"
    start
    expect '.pools[0].error == "preparation did not finish"'
    reboot
    start
    expect "$good0"
done
# Without consent, a drive that gained content after the interruption is left alone.
fresh
start
seed data=DATA0001
world "world['crash'] = 'before-repart'"
start
sfdisk -q "$data" <"$tmp/table"
reboot
refused 'changed since its preparation was interrupted'

# finished: a node with both pools, then switched off.
finished() {
    fresh
    seed data=DATA0001
    start
    expect "$good0 and $good1"
    reboot
}
finished
world "world['dead'] = '${data}p1'"
start
expect "$good0 and (.pools[1] | .serial == \"DATA0001\" and has(\"error\"))"
no_creation
world "world['dead'] = ''; world['hang'] = '${data}p1'"
start
expect "$good0 and .pools[1].error == \"preparation did not finish\""
world "world['hang'] = ''; del drives['$data']; del parts['${data}p1']"
refused 'no drive matches DATA0001'
expect '.pools[1] | .serial == "DATA0001" and .sizeBytes == 83000000000'
# The replacement needs its own name in storage.conf and starts clean.
seed data=SPARE001
start
expect "$good0 and (.pools[1] | .serial == \"SPARE001\" and (has(\"error\") | not))"
[[ -s $tmp/state/storage/pool1.DATA0001 ]]
finished
seed data=SPARE001
refused 'the pool on drive DATA0001 is still attached'
# A finished pool whose partition vanished is a loss to look into, not a blank drive to fill, even with consent.
for consent in '' erase=DATA0001; do
    finished
    wipefs -qaf "$data"
    world "del parts['${data}p1']"
    seed data=DATA0001 $consent
    refused 'the pool partition is missing from drive DATA0001'
done
finished
world "parts['${spare}p1'] = dict(parts['${data}p1'], drive='$spare')"
cp "${data}p1" "${spare}p1"
refused 'several drives carry this pool partition'
finished
rm "$tmp/etc/storage.conf"
refused 'no longer names the data drive'
finished
printf 'phase=ready\npartuuid=*\n' >"$tmp/state/storage/pool1"
refused 'unreadable pool record'
finished
printf 'LVM2 vg_nvme1 ffff 1 ' | dd of="${data}p1" conv=notrunc status=none
refused 'does not hold the recorded vg_nvme1'
finished
printf 'LVM2 vg_nvme1 ffff 1 ' | dd of="$spare" conv=notrunc status=none
refused 'several volume groups are named vg_nvme1'
finished
world "world['health'] = 'metadata_read_only'"
start
expect '[.pools[].error | contains("unhealthy: thin-pool|active|metadata_read_only")] == [true, true]'
no_creation

# With TPM encryption both pools are sealed and reported so; a plain pool on such a host is refused.
fresh luks2-tpm2
seed data=DATA0001
start
expect "$good0 and $good1 and ([.pools[].encrypted] == [true, true])"
[[ $(grep -c '^volume_arca-pool[01]=luks2-tpm2$' "$tmp/run/arca-os2/posture") == 2 ]]
if grep -q SECRET-RECOVERY-KEY "$tmp/log"; then printf 'the recovery key reached the journal\n' >&2; exit 1; fi
reboot
start
expect "$good0 and $good1"
no_creation
fresh luks2-tpm2
world "parts['${system}p11']['luks'] = False"
start
expect '.pools[0].error | contains("not encrypted")'
no_creation
fresh
world "parts['${system}p11']['luks'] = True"
start
expect '.pools[0].error | contains("the pool is encrypted")'
no_creation
fresh
: >"$tmp/run/arca-os2/posture"
start
expect '.pools[0].error | contains("unknown")'
no_creation

printf '%s\n' 'Storage pool tests passed'
