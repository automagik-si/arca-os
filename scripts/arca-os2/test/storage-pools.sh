#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Runs storage-pools against simulated drives: real files, wipefs, cmp and dd; lsblk, repart and LVM are fakes.
set -euo pipefail
export PATH=$PATH:/usr/sbin:/sbin

repo=$(cd "$(dirname "$0")/../../.." && pwd)
lib=$repo/os2/mkosi.extra/usr/lib/arca-os2
top=$(readlink -f "$(mktemp -d)")
trap 'wait; python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$top"' EXIT
stub=$top/bin
mkdir "$stub"
export SIGNAL_OWN=$repo/scripts/arca-os2/test/signal-own.py

# The simulated power loss never reaches a process of someone else. Signals are only recorded here: `ours` runs the
# script, by the look of its command line; its parent, this shell, does not, and neither does process 1.
python3 -IS - "$SIGNAL_OWN" "$top/script" <<'PY'
import os, runpy, signal, sys
helper, script = sys.argv[1:]
ours, parent = os.getpid(), os.getppid()
sent = []
def record(*args): sent.append(args)
signal.pidfd_send_signal = os.kill = os.killpg = record
os.pidfd_open = lambda pid: pid
def run(*pids):
    sent.clear()
    sys.argv = [helper, "KILL", script, *map(str, pids)]
    try:
        runpy.run_path(helper, run_name="__main__")
    except SystemExit as refusal:
        assert "nothing was signalled" in refusal.code, refusal.code
        return None
    return list(sent)
assert run(ours) == [(ours, signal.SIGKILL)], sent
for pids in ([parent], [1], [0], [-1], [ours, parent], [parent, ours], [ours, 1], [2**22 + 1]):
    assert run(*pids) is None and not sent, (pids, sent)
PY

# A node of its own: the scripts with their paths moved below $tmp. No fsync: on a busy disk one can take a minute.
node() {
    local name
    tmp=$(mktemp -d -p "$top")
    dev=$tmp/dev
    system=$dev/nvme0n1
    data=$dev/nvme1n1
    spare=$dev/nvme2n1
    mkdir "$tmp/lib"
    for name in storage-pools drives; do
        sed -E -e "s,/dev/(disk|mapper|console|tty0),$dev/\1,g; s,/run/arca-os,$tmp/run/arca-os,g" \
            -e "s|/var/lib/arca-os2|$tmp/state|g; s|/etc/arca-os|$tmp/etc|g; s|=/usr/lib/arca-os2|=$lib|" \
            -e "s,/usr/lib/systemd/systemd-cryptsetup,systemd-cryptsetup,; s,\[ -b ,[ -e ,g; s,/usr/lib/os-release,$tmp/os-release,; s,/sys/firmware/efi/efivars,$tmp/efivars," \
            "$lib/$name" >"$tmp/lib/$name"
    done
    # Every storage-pools process reads this file first, so these are exactly the processes a simulated power loss ends.
    printf '%s\n' 'if [ $# -eq 0 ]; then export SERVICE_PID=$$; else export POOL_PID=$$; fi' \
        'boot_message() { echo "$*" >&2; }' >"$tmp/lib/boot-message"
    chmod +x "$tmp/lib/storage-pools"
}
# aside FUNCTION ARGUMENT...: runs these cases beside the others, on a node of their own, at most 8 at a time.
aside() {
    while [[ $(jobs -rp | wc -l) -ge 8 ]]; do wait -n; done
    (node; "$@") <&0 &
    beside+=($!)
}

cat >"$stub/fake" <<'PY'
#!/usr/bin/env -S python3 -IS
import glob, json, os, re, signal, sys
from pathlib import Path

tool, args = os.path.basename(sys.argv[0]), sys.argv[1:]
root = Path(os.environ["WORLD"])
world = json.loads((root / "world.json").read_text())
dev = str(root / "dev")
drives, parts = world["drives"], world["parts"]
line = " ".join(args)
with open(root / "calls", "a") as log:
    log.write(f"{tool} {line}\n")

def stop(name, *pids):
    "Signal processes of this node; exits if one of them is not."
    import subprocess
    if subprocess.run([sys.executable, "-IS", os.environ["SIGNAL_OWN"], name, str(root / "lib/storage-pools"), *map(str, pids)]).returncode:
        (root / "refused").touch()
        sys.exit(1)

def crash(point):
    "A power loss: the pool's script and the service that started it end at once."
    if world.get("crash") == point:
        world["crash"] = ""
        save()
        stop("KILL", *(os.environ[name] for name in ("POOL_PID", "SERVICE_PID") if name in os.environ))
        sys.exit(1)

def hang():
    "A drive that never answers: the time limit, which leads this process group, runs out now instead of in 3 minutes."
    stop("ALRM", os.getpgrp())
    signal.pause()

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
    kind = world.get("types", {}).get(name) or ("disk" if drive else "part" if part else "crypt" if name in world["maps"] else "lvm")
    return str({
        "NAME": name, "TYPE": kind, "SERIAL": drive and drive["serial"], "TRAN": drive and drive.get("tran", "nvme"),
        "RM": drive and drive.get("rm", "0"), "MOUNTPOINTS": world.get("mounts", {}).get(name), "PARTN": part and part["n"], "PARTLABEL": part and part["label"], "PARTUUID": part and part["uuid"],
        "PKNAME": part and part["drive"], "FSTYPE": "LVM2_member" if name in drives | parts and vg_on(name) else "",
    }[column] or "")

def vg_on(device):
    with open(os.path.realpath(device), "rb") as f:
        marker = re.match(rb"LVM2 (\S+) (\S+) (\d)(?: (\S+) (\S+))? ", f.read(200))
    # The digit: 0 no volumes, 1 a thin pool, 2 others, 3 and 4 what a cut lvcreate leaves. The group "-" is a label without
    # one, and [unknown] a label that says it is in use while its group was never written.
    return [(x or b"-").decode() for x in marker.groups()] if marker else None

def write_vg(device, *marker):
    label = " ".join(["LVM2", *map(str, marker), ""]).encode().ljust(200, b"\0")
    if device in world["maps"]:
        with open(world["maps"][device], "r+b") as f:
            f.seek(HEADER)
            f.write(crypt(label))
    with open(device, "r+b") as f:
        f.write(label)

# An opened volume is a file of its own, unlike its partition: other bytes, behind a header that ends within a MiB.
HEADER = int(os.environ["HEADER"])
def crypt(data):
    return data.translate(bytes(n ^ 0x5a for n in range(256)))

# What LVM 2.03.31 took from storage-pools in a VM. It refuses other options, some that its help text lists, so try a
# new one against the real LVM before it goes in here.
READ = "--devices --noheadings --nosuffix --units --separator -o"
OPTIONS = {
    "pvs": READ, "vgs": READ, "lvs": READ + " -a", "lvchange": "--devices -ay", "lvremove": "--devices --yes",
    "vgchange": "--devices -an --deltag", "pvcreate": "--devices --yes -ff --norestorefile --uuid",
    "vgcreate": "--devices --yes --setautoactivation --physicalextentsize --addtag",
    "lvcreate": "--devices --yes --type --name --extents --poolmetadatasize --poolmetadataspare --chunksize --zero --config",
}

if tool == "lsblk" and args[1] == "NAME,TYPE,SERIAL" and world.get("renamed") and (root / "state/storage/pool1").exists():
    data = next(d for d in drives if drives[d]["serial"] == world["renamed"])
    print("\n".join(f"{d}{'x' if d == data else ''} disk {drives[d]['serial']}" for d in sorted(drives)))
elif tool == "lsblk":
    flags, columns, target = args[0], args[1].split(","), args[2] if len(args) > 2 else None
    if target and target not in drives | parts | world["maps"]:
        sys.exit(32)
    for name in rows(target, "d" in flags):
        print(" ".join(cell(name, c) for c in columns))
elif tool == "systemd-repart":
    crash("before-repart")
    drive = args[-1]
    if world.get("repart") == "fails":
        sys.exit(1)
    definitions = re.search(r"--definitions=(\S+)", line)[1]
    text = "".join(Path(p).read_text() for p in sorted(glob.glob(definitions + "/**/*.conf", recursive=True)))
    import subprocess
    if "--empty=require" in args and subprocess.run(["wipefs", "--noheadings", drive], capture_output=True).stdout:
        sys.exit(77)
    for old in [p for p in parts if parts[p]["drive"] == drive]:
        del parts[old]
    subprocess.run(["cp", "--sparse=always", root.parent / "used", drive], check=True)
    part = drive + "p1"
    # Without TRIM only the header and the MiB that repart copies are new.
    luks = "Encrypt=off" not in text
    # Any other sealing would let an update or a policy file of this system lock the owner out of the pool.
    if [a for a in args if a.startswith("--tpm2")] != luks * ["--tpm2-device=auto", "--tpm2-pcrs=7", "--tpm2-public-key=/run/systemd/tpm2-pcr-public-key.pem",
                                                             "--tpm2-public-key-pcrs=11", "--tpm2-pcrlock="]:
        sys.exit("the pool would not be sealed like the system volumes")
    mark = b"\0" * (1 << 20)
    Path(part).write_bytes((b"LUKS".ljust(HEADER, b"\0") + crypt(mark) if luks else mark) + (b"old!" if world.get("no-trim") else b"\0" * 4) * (3 << 18))
    parts[part] = {"drive": drive, "n": 1, "label": "arca-pool1", "uuid": re.search(r"^UUID=(.*)", text, re.M)[1],
                   "luks": luks}
    save()
    with open(root / "erased", "a") as log:
        log.write(drive + "\n")
    crash("after-repart")
elif tool == "cryptsetup":
    if args[0] == "isLuks":
        sys.exit(not parts.get(args[1], {}).get("luks"))
    if args[:1] == ["luksDump"] and len(args) == 2:
        print(f"LUKS header information\nKeyslots area:\t16744448 [bytes]\n\nData segments:\n  0: crypt\n\toffset: {HEADER} [bytes]\n"
              "\tlength: (whole device)\n\nKeyslots:\n  1: luks2\n\tArea offset:32768 [bytes]\n\tArea length:258048 [bytes]")
        sys.exit()
    print('{"tokens":{"0":{"type":"systemd-tpm2"}}}')
elif tool == "count-sync":
    world["syncs"] = world.get("syncs", 0) + 1
    save()
    crash(f"sync-{world['syncs']}")
elif tool == "systemd-cryptsetup":
    if world.get("sealed") == args[2]:
        sys.exit(1)
    mapper = f"{dev}/mapper/{args[1]}"
    Path(mapper).write_bytes(crypt(Path(args[2]).read_bytes()[HEADER:]))
    world["maps"][mapper] = args[2]
    save()
elif tool == "systemd-cryptenroll":
    print("SECRET-RECOVERY-KEY")
elif tool == "lvm":
    verb = args.pop(0)
    refused = [arg for arg in args if arg.startswith("-") and arg not in OPTIONS[verb].split()]
    if refused:
        print(f"  Option {refused[0]} is unsupported by {verb}.", file=sys.stderr)
        sys.exit(3)
    if "--devices" in args:
        at = args.index("--devices")
        devices = [args[at + 1]]
        if world.get("hang") == devices[0]:
            hang()
        if world.get("dead") == devices[0]:
            sys.exit(5)
    else:
        devices = [d for d in drives | parts if d not in world["maps"].values()] + list(world["maps"])
    found = {d: vg_on(d) for d in devices if vg_on(d)}
    name = args[-1].split("/")[0]
    if verb == "vgchange" and not re.fullmatch(r"[a-zA-Z0-9+_.-]+", name):
        sys.exit(3)
    mine = [d for d in found if found[d][0] == name]
    if verb == "pvcreate":
        if found and (found[devices[0]][0] not in ("-", "[unknown]") or "-ff" not in args):
            sys.exit(5)
        write_vg(devices[0], "-", "-", 0, args[args.index("--uuid") + 1], "-")
        crash("pvcreate " + os.path.basename(devices[0]))
    elif verb == "vgcreate":
        name, old = args[-2], found.get(devices[0])
        if any(found[d][0] == name for d in found) or not old or old[0] != "-":
            sys.exit(5)
        if world.get("crash") == "half vgcreate " + name:
            write_vg(devices[0], "[unknown]", "-", 0, old[3], "-")
            crash(world["crash"])
        write_vg(devices[0], name, os.urandom(16).hex(), 0, old[3], args[args.index("--addtag") + 1])
        crash("vgcreate " + name)
    elif verb == "pvs":
        _, _, _, uuid, tag = marker = found.get(devices[0]) or sys.exit(5)
        group = marker[0].replace("-", "") if marker[0] == "-" else marker[0]
        print(" ", {"vg_name": group, "pv_uuid,vg_name,vg_tags": f"{uuid}|{group}|{'' if tag == '-' else tag}"}[args[args.index("-o") + 1]])
    elif verb == "vgs" and name == "vg_name":
        for vg in found.values():
            if vg[0] not in ("-", "[unknown]"):
                print(" ", vg[0])
    elif not mine:
        sys.exit(5)
    elif verb == "lvcreate":
        _, ident, volumes, *rest = found[mine[0]]
        if volumes != "0":
            sys.exit(5)
        for part, left in ("half", 3), ("late", 4):
            if world.get("crash") == f"{part} lvcreate {name}":
                write_vg(mine[0], name, ident, left, *rest)
                crash(world["crash"])
        write_vg(mine[0], name, ident, 1, *rest)
        world["active"][f"{dev}/mapper/{name}-pool"] = mine[0]
        save()
        crash("lvcreate " + name)
    elif verb == "lvremove":
        _, ident, _, *rest = found[mine[0]]
        write_vg(mine[0], name, ident, 0, *rest)
        crash("lvremove " + name)
    elif verb == "vgchange" and "--deltag" in args:
        crash("untag " + name)
        write_vg(mine[0], *found[mine[0]][:4], "-")
    elif verb == "lvs" and "-a" in args:
        thin, spare = f"  thin{name[-1]}|", "  [lvol0_pmspare]|linear"
        print({"0": "", "1": f"{thin}thin-pool\n{spare}", "2": "  customer|linear", "3": "  lvol0|linear", "4": f"{thin}linear\n{spare}"}[found[mine[0]][2]])
    elif "/" in args[-1] and found[mine[0]][2] != "1":
        sys.exit(5)
    elif verb == "lvchange" and "-ay" in args:
        crash("activate " + name)
        world["active"][f"{dev}/mapper/{name}-pool"] = mine[0]
        save()
    elif verb == "vgchange" and world.get("busy") == name:
        sys.exit(5)
    elif verb == "vgchange":
        world["active"].pop(f"{dev}/mapper/{name}-pool", None)
        save()
    elif verb in ("vgs", "lvs"):
        print(" ", {"vg_free_count": "20000", "vg_tags": found[mine[0]][4].replace("-unfinished", "+unfinished").strip("-").replace("+", "-"), "vg_uuid": found[mine[0]][1], "lv_size": "83000000000",
                    "lv_size,data_percent,metadata_percent": "83000000000|12.50|3.07",
                    "segtype,lv_active,lv_health_status": f"thin-pool|active|{world.get('health', {}).get(mine[0], '')}"}[args[args.index("-o") + 1]])
PY
chmod +x "$stub/fake"
for name in lsblk systemd-repart cryptsetup systemd-cryptsetup systemd-cryptenroll lvm count-sync; do ln -s fake "$stub/$name"; done
printf '#!/bin/sh\nexit 0\n' >"$stub/udevadm"
printf '#!/bin/sh\nexec stat -c %%s "$2"\n' >"$stub/blockdev"
printf '#!/bin/sh\n[ ! -e "$WORLD/count-syncs" ] || exec count-sync\n' >"$stub/sync"
# The wait for a drive has three turns here, and a late drive shows up in the first.
printf '#!/bin/sh\necho 1 2 3\n' >"$stub/seq"
printf '#!/bin/sh\n[ ! -e "$WORLD/late.json" ] || mv "$WORLD/late.json" "$WORLD/world.json"\n' >"$stub/sleep"
chmod +x "$stub"/*
export HEADER=1572864

world() { python3 -IS - "$tmp/world.json" "$1" <<'PY'
import json, os, sys
from pathlib import Path
path = Path(sys.argv[1])
world = json.loads(path.read_text())
drives, parts = world["drives"], world["parts"]
dev = f"{path.parent}/dev"
system, data, spare = (f"{dev}/nvme{n}n1" for n in range(3))
def label(device, **changes):
    "Changes the simulated LVM label on a device."
    with open(device, "r+b") as f:
        fields = dict(zip(("vg", "id", "volumes", "pv", "tag"), f.read(200).split(b"\0")[0].decode().split()[1:]))
        f.seek(0)
        f.write(" ".join(["LVM2", *(fields | changes).values(), ""]).encode().ljust(200, b"\0"))
def encrypted(device):
    "What the initrd leaves of an encrypted pool partition: a header, the encrypted mark and zeros."
    parts[device]["luks"] = True
    Path(device).write_bytes(b"LUKS".ljust(int(os.environ["HEADER"]), b"\0") + b"\x5a" * (1 << 20) + b"\0" * (3 << 20))
def ext4(device):
    import subprocess
    subprocess.run(["mke2fs", "-qF", "-t", "ext4", device], check=True, stderr=-3)
def middle(device, at):
    "Data that begins only there, such as a file system whose start was cleared."
    with open(device, "r+b") as f:
        f.seek(at)
        f.write(b"x" * 100)
def vmfs(device):
    "Its signature is at 2 MiB, which no other check of a partition of this size reads."
    with open(device, "wb") as f:
        f.truncate(200 << 20)
        f.seek(2 << 20)
        f.write(b"\x5e\xf1\xab\x2f")
exec(sys.argv[2])
path.write_text(json.dumps(world))
PY
}
version() { printf 'IMAGE_VERSION=%s\n' "$1" >"$tmp/os-release"; }
# A freshly provisioned node: the system drive with its empty pool partition, a blank data drive and a blank spare.
fresh() {
    python3 -IS -c 'import shutil,sys; [shutil.rmtree(p, ignore_errors=True) for p in sys.argv[1:]]' \
        "$dev" "$tmp/run" "$tmp/state" "$tmp/etc" "$tmp/efivars"
    rm -f "$tmp/erased"
    version 202601010001
    mkdir -p "$dev/mapper" "$dev/disk/by-id" "$tmp/run/arca-os2" "$tmp/state/storage" "$tmp/etc"
    truncate -s 64M "$system" "$data" "$spare"
    truncate -s 4M "${system}p11"
    ln -s "$data" "$dev/disk/by-id/nvme-Model_DATA0001"
    printf '%s\n' "$system" >"$tmp/run/arca-os2/disk"
    printf 'volume_root=%s\n' "${1:-none-opt-in}" >"$tmp/run/arca-os2/posture"
    printf '{"drives":{},"parts":{},"maps":{},"active":{}}' >"$tmp/world.json"
    world "
drives.update({'$system': {'serial': 'SYSTEM001'}, '$data': {'serial': 'DATA0001'}, '$spare': {'serial': 'SPARE001'}})
parts['${system}p11'] = {'drive': '$system', 'n': 11, 'label': 'arca-pool0', 'uuid': '11111111-2222-4333-8444-555555555555'}
if '${1:-}' == 'luks2-tpm2': encrypted('${system}p11')"
}
reboot() {
    rm -f "$dev/mapper/"*
    printf 'volume_root=%s\n' "$(sed -n 's/^volume_root=//p' "$tmp/run/arca-os2/posture")" >"$tmp/run/arca-os2/posture"
    world 'world["maps"] = {}; world["active"] = {}'
}
seed() { printf '%s\n' "$@" >"$tmp/etc/storage.conf"; }
boot() {
    : >"$tmp/calls"
    WORLD=$tmp PATH="$stub:$PATH" "$tmp/lib/storage-pools" >"$tmp/log" 2>&1
}
# A consent is never copied into a record, and every boot that ends leaves a report and no consent, whatever it erased.
start() {
    boot && [[ ! -e $tmp/refused ]] || { cat "$tmp/log" >&2; exit 1; }
    [[ $(stat -c %a "$tmp/run/arca-os/storage-pools.json") == 644 ]]
    local attached
    mapfile -t attached < <(jq -r '.parts | keys[]' "$tmp/world.json")
    if grep -qaEs '^LVM2 .* arca-unfinished ' "${attached[@]}" /dev/null && jq -e 'all(.pools[]; has("error") | not)' "$tmp/run/arca-os/storage-pools.json" >/dev/null; then
        printf 'a pool in use is marked as unfinished\n' >&2; cat "$tmp/log" "$tmp/calls" >&2; exit 1
    fi
    if grep -s 'erase=' "$tmp/etc/storage.conf" "$tmp/state/storage/"*; then printf 'the consent outlived its boot\n' >&2; cat "$tmp/log" >&2; exit 1; fi
}
# power_loss POINT: the boot ends there; false if it never came to that point.
power_loss() {
    local status=0
    world "world['crash'] = '$1'"
    [[ $1 != sync-* ]] || : >"$tmp/count-syncs"
    { boot; } 2>/dev/null || status=$?
    rm -f "$tmp/count-syncs"
    if grep -s 'erase=' "$tmp/state/storage/"*; then printf 'the consent is in a record\n' >&2; return 1; fi
    [[ $status == 137 ]] || { printf 'no power loss at %s: exit %s\n' "$1" "$status" >&2; cat "$tmp/log" >&2; return 1; }
}
# expect FILTER: the report satisfies the jq filter.
expect() { jq -e "$1" "$tmp/run/arca-os/storage-pools.json" >/dev/null || {
    printf 'line %s: report does not satisfy %s\n' "${BASH_LINENO[0]}" "$1" >&2
    cat "$tmp/run/arca-os/storage-pools.json" "$tmp/log" "$tmp/calls" >&2
    exit 1
}; }
good0='(.pools[0] | .vg == "vg_nvme0" and .thinPool == "thin0" and .serial == "SYSTEM001" and .sizeBytes == 83000000000 and .dataPercent == 12.5 and .metadataPercent == 3.07 and (has("error") | not))'
good1='(.pools[1] | .vg == "vg_nvme1" and .thinPool == "thin1" and .serial == "DATA0001" and .sizeBytes == 83000000000 and .dataPercent == 12.5 and .metadataPercent == 3.07 and (has("error") | not))'
# The data pool is refused with the given reason, no byte of the drives changes, and pool0 still works.
refused() {
    local before
    before=$(cat "$data"* "$spare"* | sha256sum)
    start
    expect "$good0 and (.pools[1].error | contains(\"$1\"))"
    [[ $(cat "$data"* "$spare"* | sha256sum) == "$before" ]] || { printf 'a refused drive was written: %s\n' "$1" >&2; exit 1; }
    if grep -q '^systemd-repart' "$tmp/calls"; then exit 1; fi
}
no_creation() { if grep -Eq '^(systemd-repart|lvm (vgcreate|lvcreate))' "$tmp/calls"; then cat "$tmp/calls" >&2; exit 1; fi; }

# finished: a node with both pools, then switched off. Later calls bring back that same state.
finished() {
    local kept=$tmp/finished${1:-}
    if [[ ! -d $kept ]]; then
        fresh "$@"
        seed data=DATA0001
        start
        expect "$good0 and $good1"
        reboot
        mkdir "$kept"
        cp -a --sparse=always "$dev" "$tmp"/{run,state,etc,world.json,erased,os-release} "$kept/"
        return
    fi
    python3 -IS -c 'import shutil,sys; [shutil.rmtree(p) for p in sys.argv[1:]]' "$dev" "$tmp/run" "$tmp/state" "$tmp/etc"
    cp -a --sparse=always "$kept/." "$tmp/"
}

# Power loss at any step ends in a working pool after exactly one erase, and no consent is left.
interrupted() {
    fresh "${3:-none-opt-in}"
    [[ -z $2 ]] || cp "$top/used" "$data"
    seed data=DATA0001 $2
    power_loss "$1"
    expect '.pools[1].error == "preparation did not finish"'
    reboot
    start
    expect "$good0 and $good1"
    [[ $(wc -l <"$tmp/erased") == 1 ]]
}
# What an unfinished pool partition holds counts more than the record: only a blank one, or our volume group without
# any volume, is filled. Everything else needs a new consent.
inside() {
    local change reason loss encryption
    while IFS='|' read -r encryption loss reason change; do
        fresh $encryption
        seed data=DATA0001
        power_loss "$loss"
        reboot
        world "$change"
        for _ in 1 2; do
            refused "$reason"
            expect '.pools[1].error | endswith("; nothing was changed; add erase=DATA0001 to storage.conf to erase it")'
            reboot
        done
        world 'world["health"] = {}'
        seed data=DATA0001 erase=DATA0001
        start
        expect "$good0 and $good1"
        [[ $(wc -l <"$tmp/erased") == 2 ]]
    done
}
# Another drive with the same volume group stops the creation, and the partition stays as it is from then on.
taken() {
    fresh
    printf 'LVM2 vg_nvme1 ffff 1 ' | dd of="$spare" conv=notrunc status=none
    seed data=DATA0001
    start
    expect "$good0 and (.pools[1].error | contains(\"another drive already carries a volume group vg_nvme1; nothing was changed\"))"
    reboot
    mke2fs -qF -t ext4 "${data}p1" 2>/dev/null
    refused 'holds data this node did not write; nothing was changed; add erase=DATA0001'
    reboot
    world 'del drives[spare]'
    refused 'holds data this node did not write; nothing was changed; add erase=DATA0001'
}
# A pool that was whole before its record said so is kept with what it holds by then; the system pool likewise.
whole() {
    local before skip=201
    [[ ${1:-} != luks2-tpm2 ]] || skip=$((HEADER + 201))
    fresh "$@"
    seed data=DATA0001
    power_loss 'lvcreate vg_nvme1'
    reboot
    printf 'customer volumes' | dd of="${data}p1" bs=1 seek=2000000 conv=notrunc status=none
    before=$(tail -qc +$skip "$data"* | sha256sum)
    for _ in 1 2; do
        start
        expect "$good0 and $good1"
        [[ $(tail -qc +$skip "$data"* | sha256sum) == "$before" ]]
        no_creation
        reboot
    done
    fresh "$@"
    power_loss 'lvcreate vg_nvme0'
    reboot
    printf 'customer volumes' | dd of="${system}p11" bs=1 seek=2000000 conv=notrunc status=none
    before=$(tail -qc +$skip "$system"* | sha256sum)
    start
    expect "$good0"
    [[ $(tail -qc +$skip "$system"* | sha256sum) == "$before" ]]
    no_creation
}
# The system pool has no consent at all: other content is refused at every boot.
system_inside() {
    local change before
    while IFS= read -r change; do
        fresh
        power_loss 'vgcreate vg_nvme0'
        reboot
        world "$change"
        before=$(cat "$system"* | sha256sum)
        for _ in 1 2; do
            start
            expect '.pools[0].error | contains("nothing was changed")'
            [[ $(cat "$system"* | sha256sum) == "$before" ]]
            reboot
        done
    done
}
# On a drive without TRIM a new partition still shows old bytes. They are cleared once, right after the erase, so that
# later ones count as data. Only a power loss between the two leaves a partition that needs the consent again.
leftovers() {
    fresh "${2:-none-opt-in}"
    cp "$top/used" "$data"
    world 'world["no-trim"] = True'
    seed data=DATA0001 erase=DATA0001
    if [[ -n $1 ]]; then
        power_loss "$1"
        reboot
        refused 'holds data this node did not write; nothing was changed; add erase=DATA0001'
        reboot
        seed data=DATA0001 erase=DATA0001
    fi
    start
    expect "$good0 and $good1"
    reboot
    start
    expect "$good0 and $good1"
}
# taken_back POINT: whatever moment the power failed at, a consent the owner takes out of storage.conf is gone.
taken_back() {
    fresh
    cp "$top/used" "$data"
    seed data=DATA0001 erase=DATA0001
    power_loss "$1"
    reboot
    # The owner may take out the line alone, without the remark above it.
    grep -qx erase=DATA0001 "$tmp/etc/storage.conf"
    sed -i /^erase=/d "$tmp/etc/storage.conf"
    for _ in 1 2; do refused 'add erase=DATA0001'; reboot; done
    [[ ! -e $tmp/erased ]]
}
# A consent that a power loss left behind does not give up what the partition it made holds now.
left_behind() {
    fresh
    cp "$top/used" "$data"
    seed data=DATA0001 erase=DATA0001
    power_loss after-repart
    reboot
    grep -qx erase=DATA0001 "$tmp/etc/storage.conf"
    mke2fs -qF -t ext4 "${data}p1" 2>/dev/null
    for _ in 1 2; do refused 'nothing was changed; add erase=DATA0001'; reboot; done
}
# A storage.conf that cannot be changed would give the same consent again and again, so it gives none.
fixed_config() {
    [[ $EUID != 0 ]] || return 0
    fresh
    cp "$top/used" "$data"
    seed data=DATA0001 erase=DATA0001
    if [[ -n $1 ]]; then power_loss "$1"; reboot; fi
    for _ in 1 2; do
        chmod 500 "$tmp/etc"
        boot || true
        chmod 700 "$tmp/etc"
        expect "$good0 and (.pools[1].error | contains(\"add erase=DATA0001\"))"
        [[ ! -e $tmp/erased ]]
        reboot
    done
}
# The drive must still answer to its kernel name when the partition table is written.
renamed() {
    fresh
    seed data=DATA0001
    world 'world["renamed"] = "DATA0001"'
    refused 'changed its kernel name'
}
# later KIND: the drive gained data after a preparation that never made a partition.
later() {
    case $1 in
        known) cp "$top/used" "$data" ;;
        volume) printf 'LVM2 new 00 1 ' | dd of="$data" conv=notrunc status=none ;;
        unknown) printf 'x' | dd of="$data" bs=1 seek=4096 conv=notrunc status=none ;;
    esac
}
# A preparation that failed leaves nothing behind that could erase the drive later, with or without a consent.
unprepared() {
    fresh
    [[ -z $1 ]] || cp "$top/used" "$data"
    seed data=DATA0001 $1
    world 'world["repart"] = "fails"'
    start
    expect "$good0 and (.pools[1].error | contains(\"systemd-repart failed\"))"
    world 'world["repart"] = ""'
    later "$2"
    for _ in 1 2; do
        reboot
        refused 'add erase=DATA0001'
    done
    [[ ! -e $tmp/erased ]]
    # The owner can still give the consent, or name another drive.
    if [[ $2 == known ]]; then
        world 'del drives[data]'
        seed data=SPARE001
        start
        expect "$good0 and (.pools[1] | .serial == \"SPARE001\" and (has(\"error\") | not))"
    else
        seed data=DATA0001 erase=DATA0001
        start
        expect "$good0 and $good1"
    fi
}
# After a power loss the consent counts for the next boot only, wherever that one ends, unless the owner gives it again.
once_more() {
    fresh
    cp "$top/used" "$data"
    seed data=DATA0001 erase=DATA0001
    power_loss before-repart
    reboot
    if [[ $2 == again ]]; then seed data=DATA0001 erase=DATA0001; fi
    power_loss "$1"
    reboot
    if [[ $2 == again ]]; then
        start
        expect "$good0 and $good1"
    else
        refused 'add erase=DATA0001'
    fi
}
# A new pool that is still attached is not given up for another drive.
attached() {
    fresh
    seed data=DATA0001
    power_loss after-repart
    reboot
    seed data=SPARE001
    refused 'the pool partition is not on drive SPARE001'
}
# A drive that dies during its preparation does not block its replacement, and its consent does not pass on.
died() {
    fresh
    cp "$top/used" "$data"
    [[ -z $1 ]] || cp "$top/used" "$spare"
    seed data=DATA0001 erase=DATA0001
    power_loss "$2"
    world 'del drives[data]; parts.pop(data + "p1", None)'
    reboot
    seed data=SPARE001
    if [[ -n $1 ]]; then
        refused 'add erase=SPARE001'
    else
        start
        expect "$good0 and (.pools[1] | .serial == \"SPARE001\" and (has(\"error\") | not))"
    fi
}
# The erase is over once the partition exists: a drive that comes back with other content is judged as a new one.
changed() {
    fresh
    [[ -z $1 ]] || cp "$top/used" "$data"
    seed data=DATA0001 $1
    power_loss 'vgcreate vg_nvme1'
    world 'del parts[data + "p1"]'
    truncate -s 0 "$data"
    truncate -s 64M "$data"
    printf 'x' | dd of="$data" bs=1 seek=4096 conv=notrunc status=none
    reboot
    refused 'is not blank; add erase=DATA0001'
}
# A consent that met a missing or refused drive is gone when the drive is fine again; `start` checks that after every boot.
spent() {
    local change reason
    fresh
    cp "$top/used" "$data"
    printf 'LVM2 old 00 1 ' | dd of="$data" conv=notrunc status=none
    cp "$tmp/world.json" "$tmp/plain.json"
    while IFS='|' read -r reason change; do
        cp "$tmp/plain.json" "$tmp/world.json"
        world "$change"
        seed data=DATA0001 erase=DATA0001
        refused "$reason"
    done <<'CASES'
no drive matches|del drives[data]
preparation did not finish|world["hang"] = data
volume group old is in use|world["busy"] = "old"
is a USB or removable drive|drives[data]["tran"] = "usb"
is a USB or removable drive|drives[data]["rm"] = "1"
is in use|world["mounts"] = {data: "/mnt"}
is in use|Path(data + "p1").touch(); parts[data + "p1"] = {"drive": data, "n": 1, "label": "old", "uuid": "0"}; world["mounts"] = {data + "p1": "/mnt"}
is in use|Path(data + "p1").touch(); parts[data + "p1"] = {"drive": data, "n": 1, "label": "old", "uuid": "0"}; world["mounts"] = {data + "p1": "[SWAP]"}
is in use|Path(dev + "/mapper/x").touch(); world["maps"][dev + "/mapper/x"] = data
is in use|Path(dev + "/drbd0").touch(); world["maps"][dev + "/drbd0"] = data; world["types"] = {dev + "/drbd0": "disk"}
CASES
    cp "$tmp/plain.json" "$tmp/world.json"
    refused 'add erase=DATA0001'
}
# fits TRANSPORT: any fixed drive will do; RAID controllers report no transport.
fits() {
    fresh
    world "drives[data]['tran'] = '$1'"
    seed data=DATA0001
    start
    expect "$good0 and $good1"
}
# A new system drive has no record of the pool that the data drive still holds.
lose_system() {
    rm -r "$tmp/state/storage"
    truncate -s 0 "${system}p11"
    truncate -s 4M "${system}p11"
    world 'if parts[system + "p11"].get("luks"): encrypted(system + "p11")'
}
kept() {
    local before
    finished "$@"
    before=$(sha256sum "$data"*)
    lose_system
    for _ in 1 2; do
        start
        expect "$good0 and $good1"
        [[ $(sha256sum "$data"*) == "$before" && $(wc -l <"$tmp/erased") == 1 ]]
        reboot
    done
    no_creation
    grep -qx phase=ready "$tmp/state/storage/pool1"
    # Only the owner's word gives the pool up.
    lose_system
    seed data=DATA0001 erase=DATA0001
    start
    expect "$good0 and $good1"
    [[ $(sha256sum "$data"*) != "$before" && $(wc -l <"$tmp/erased") == 2 ]]
}
# A found pool that is not whole or does not open stays as it is.
unfit() {
    local change reason encryption
    while IFS='|' read -r encryption reason change; do
        finished $encryption
        lose_system
        world "$change"
        refused "$reason"
        [[ ! -e $tmp/state/storage/pool1 ]]
    done
}
# A drive that was replaced and comes back is a found pool too.
returned() {
    finished
    world 'world["away"] = drives.pop(data), parts.pop(data + "p1")'
    seed data=SPARE001
    start
    world 'drives[data], parts[data + "p1"] = world.pop("away"); del drives[spare], parts[spare + "p1"]'
    seed data=DATA0001
    start
    expect "$good0 and $good1"
}
# blamed POOL...: boot-ok refuses this version for exactly these pools.
blamed() {
    [[ $(find "$tmp/run/arca-os2/pools" -name regression -printf '%h\n' | sed 's,.*/,,' | sort | xargs) == "$*" ]] ||
        { printf 'line %s: expected blame for: %s\n' "${BASH_LINENO[0]}" "$*" >&2; find "$tmp/run/arca-os2/pools" "$tmp/state" >&2; exit 1; }
}
# fails CHANGE POOL...: with the change, the version fails to open a pool and is blamed for the given ones.
fails() {
    world "$1"
    start
    expect 'any(.pools[]; has("error"))'
    blamed "${@:2}"
    reboot
}
# The boot loader names the counter of a version that is still on trial.
settled() { mkdir -p "$tmp/efivars" && rm -f "$tmp/efivars/LoaderBootCountPath-"* && : >"$tmp/efivars/LoaderInfo-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f"; }
on_trial() { settled && : >"$tmp/efivars/LoaderBootCountPath-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f"; }
versions() {
    finished
    blamed
    # The drive dies. The next version is blamed once; then the old one fails too, and the pool is at fault.
    fails 'world["dead"] = data + "p1"'
    version 202601010002
    fails '' pool1
    fails '' pool1
    version 202601010001
    fails ''
    version 202601010002
    fails ''
    world 'world["dead"] = ""'
    start
    blamed
    reboot
    # A version is blamed at every try until it opens the pool once itself, also when it does not see the drive.
    version 202601010003
    fails 'world["hang"] = data + "p1"; world["p11"] = parts.pop(system + "p11")' pool0 pool1
    fails 'world["hang"] = ""; parts[system + "p11"] = world.pop("p11"); world["away"] = drives.pop(data), parts.pop(data + "p1")' pool1
    # The old version opens it again, and then fails once in passing: that does not clear the new one.
    version 202601010002
    world 'drives[data], parts[data + "p1"] = world.pop("away")'
    start
    expect "$good0 and $good1"
    blamed
    reboot
    fails 'world["dead"] = data + "p1"'
    version 202601010003
    fails '' pool1
    world 'world["dead"] = ""'
    start
    expect "$good0 and $good1"
    blamed
    reboot
    fails 'world["dead"] = data + "p1"'
    # A version opens the pool, goes back for another reason, and the drive dies before the old version is up again.
    # Once the settled old version has failed after a refusal, the pool is at fault, whichever version opened it.
    version 202601010002
    world 'world["dead"] = ""'
    start
    reboot
    version 202601010003
    start
    reboot
    settled
    version 202601010002
    fails 'world["dead"] = data + "p1"' pool1
    on_trial
    version 202601010004
    fails '' pool1
    fails '' pool1
    # Going back to the old version and forward again costs no second refusal.
    settled
    version 202601010002
    fails ''
    on_trial
    version 202601010004
    fails ''
    rm -r "$tmp/efivars"
    # A replacement drive whose preparation fails never held a pool that another version could open.
    version 202601010002
    world 'world["dead"] = ""'
    start
    reboot
    version 202601010003
    seed data=SPARE001
    fails 'del drives[data], parts[data + "p1"]; world["hang"] = spare + "p1"'
    grep -qx phase=creating "$tmp/state/storage/pool1"
}

# A drive with an old partition table.
truncate -s 64M "$top/used"
printf 'label: gpt\n,\n' | sfdisk -q "$top/used"
# These groups run while the cases below take their turns.
groups() {
    trap wait EXIT
    beside=()
    for point in before-repart after-repart 'pvcreate nvme1n1p1' 'half vgcreate vg_nvme1' 'vgcreate vg_nvme1' \
        'half lvcreate vg_nvme1' 'late lvcreate vg_nvme1' 'lvcreate vg_nvme1' 'untag vg_nvme1'; do
        aside interrupted "$point" ''
        aside interrupted "$point" erase=DATA0001
        aside interrupted "${point/nvme1n1p1/arca-pool1}" erase=DATA0001 luks2-tpm2
    done
    # Each record and each change of storage.conf syncs twice: one change comes first, then 4 for pool0 and 7 for
    # pool1, whose new partition is cleared with one more.
    for n in {1..13}; do aside interrupted "sync-$n" erase=DATA0001; done
    for point in sync-{3..8} 'activate vg_nvme0' before-repart; do aside taken_back "$point"; done
    aside left_behind
    aside fixed_config ''
    aside fixed_config before-repart
    aside renamed
    aside taken
    aside whole
    aside whole luks2-tpm2
    aside leftovers ''
    aside leftovers after-repart
    aside leftovers '' luks2-tpm2
    aside leftovers after-repart luks2-tpm2
    aside inside <<'CASES'
|after-repart|holds data this node did not write|ext4(data + "p1")
|vgcreate vg_nvme1|holds data this node did not write|ext4(data + "p1")
|vgcreate vg_nvme1|holds data this node did not write|Path(data + "p1").write_bytes(b"LVM2 other 00 1 ".ljust(4 << 20, b"\0"))
|lvcreate vg_nvme1|vg_nvme1 has no pool thin1 and is not one this node began|label(data + "p1", volumes="2")
|after-repart|holds data this node did not write|middle(data + "p1", 2 << 20)
CASES
    aside inside <<'CASES'
|half lvcreate vg_nvme1|vg_nvme1 has no pool thin1 and is not one this node began|label(data + "p1", tag="-")
|half lvcreate vg_nvme1|vg_nvme1 has no pool thin1 and is not one this node began|label(data + "p1", pv="other")
|late lvcreate vg_nvme1|vg_nvme1 has no pool thin1 and is not one this node began|label(data + "p1", tag="-")
|vgcreate vg_nvme1|vg_nvme1 has no pool thin1 and is not one this node began|label(data + "p1", tag="-")
|pvcreate nvme1n1p1|holds data this node did not write|label(data + "p1", pv="other")
|half vgcreate vg_nvme1|holds data this node did not write|label(data + "p1", pv="other")
CASES
    aside inside <<'CASES'
|lvcreate vg_nvme1|vg_nvme1/thin1 is unhealthy: thin-pool|world["health"] = {data + "p1": "failed"}
|after-repart|holds data this node did not write|Path(data + "p1").write_bytes(b"\0" * 4096 + b"x" + b"\0" * ((4 << 20) - 4097))
|after-repart|holds data this node did not write|Path(data + "p1").write_bytes(b"\0" * ((4 << 20) - 1) + b"x")
|after-repart|holds data this node did not write|vmfs(data + "p1")
luks2-tpm2|after-repart|holds data this node did not write|middle(data + "p1", int(os.environ["HEADER"]))
luks2-tpm2|after-repart|holds data this node did not write|middle(data + "p1", 4 << 20)
luks2-tpm2|vgcreate vg_nvme1|the pool is not encrypted but the system volumes are|parts[data + "p1"]["luks"] = False
CASES
    aside system_inside <<'CASES'
ext4(system + "p11")
Path(system + "p11").write_bytes(b"\0" * (4 << 20)); middle(system + "p11", 2 << 20)
label(system + "p11", volumes="2")
Path(system + "p11").write_bytes(b"LVM2 other 00 1 ".ljust(4 << 20, b"\0"))
CASES
    for consent in '' erase=DATA0001; do
        aside changed "$consent"
        for content in known volume unknown; do aside unprepared "$consent" "$content"; done
    done
    for point in before-repart 'activate vg_nvme0'; do
        for word in '' again; do aside once_more "$point" "$word"; done
    done
    aside attached
    for point in before-repart after-repart 'vgcreate vg_nvme1'; do
        for content in '' used; do aside died "$content" "$point"; done
    done
    aside spent
    for transport in sata sas ''; do aside fits "$transport"; done
    aside kept
    aside kept luks2-tpm2
    aside returned
    aside unfit <<'CASES'
luks2-tpm2|could not unlock the pool; nothing was changed; add erase=DATA0001|world["sealed"] = data + "p1"
|the pool is encrypted but the system volumes are not; nothing was changed|parts[data + "p1"]["luks"] = True
|add erase=DATA0001|parts[data + "p1"]["label"] = "other"
|add erase=DATA0001|Path(data + "p2").touch(); parts[data + "p2"] = {"drive": data, "n": 2, "label": "arca-pool1", "uuid": "0"}
|is a USB or removable drive|drives[data]["tran"] = "usb"
CASES
    aside unfit <<'CASES'
|does not hold vg_nvme1; nothing was changed|Path(data + "p1").write_bytes(b"LVM2 other 00 1 ")
|could not activate vg_nvme1/thin1; nothing was changed|Path(data + "p1").write_bytes(b"LVM2 vg_nvme1 00 0 ")
|vg_nvme1/thin1 is unhealthy|world["health"] = {data + "p1": "failed"}
|several volume groups are named vg_nvme1|Path(spare).write_bytes(b"LVM2 vg_nvme1 00 1 ")
|several drives carry this pool partition|Path(spare + "p1").touch(); parts[spare + "p1"] = dict(parts[data + "p1"], drive=spare)
CASES
    aside versions
    for pid in "${beside[@]}"; do wait "$pid"; done
}
groups &
groups=$!

node
# A single-drive node, and its next boot, which only activates.
fresh
start
expect ".schema == 1 and (.pools | length) == 1 and $good0 and .pools[0].encrypted == false"
# Of 20000 extents, 39 each go to the metadata and its spare copy and 5% stay free.
grep -q '^lvm lvcreate .* --extents 18922 --poolmetadatasize 156m ' "$tmp/calls"
grep -Fxq 'volume_arca-pool0=none-opt-in' "$tmp/run/arca-os2/posture"
reboot
start
expect "(.pools | length) == 1 and $good0"
no_creation
# A disk made by an older image: partitions 1 to 10 with VMs on the last, no pool, no record and no storage.conf.
for profile in none-opt-in luks2-tpm2; do
    fresh "$profile"
    rm -r "$tmp/state" "${tmp:?}/etc" "${system}p11"
    world 'parts.clear(); parts.update({f"{system}p{n}": {"drive": system, "n": n, "label": "arca-engine" if n == 10 else "old", "uuid": str(n)} for n in range(1, 11)})'
    for n in {1..10}; do echo "content of $n" >"${system}p$n"; done
    before=$(cat "$system"* "$data" "$spare" | sha256sum)
    for image in 202601010002 202601010003; do
        version "$image"
        start
        expect '. == {schema: 1, pools: []}'
        [[ $(cat "$system"* "$data" "$spare" | sha256sum) == "$before" && -z $(ls "$tmp/state/storage") && -z $(ls "$tmp/run/arca-os2/pools") ]]
        if grep -v '^lsblk ' "$tmp/calls"; then printf 'a disk without a pool was touched\n' >&2; exit 1; fi
        reboot
    done
done
fresh
world "parts.clear()"
# Without the partition, storage.conf may still name a data drive; with only the system pool option it names none.
seed data=DATA0001
start
expect '[.pools[].vg] == ["vg_nvme1"]'
fresh
seed system-pool=yes
start
expect "(.pools | length) == 1 and $good0"
seed system-pool=yes data=DATA0001
start
expect "$good0 and $good1"
seed system-pool=yes
refused 'no longer names the data drive'
# Data nobody recorded is never taken for an empty pool, wherever it is.
for at in 4096 2000000 4194303; do
    fresh
    printf 'x' | dd of="${system}p11" bs=1 seek=$at conv=notrunc status=none
    start
    expect '.pools[0].error | contains("data this node did not write")'
    no_creation
done
# A RAID member can have its only mark near the end: version 1.0 metadata, 8 KiB before it.
fresh
world 'import struct; at = 8176; raid = bytearray(256); struct.pack_into("<II", raid, 0, 0xa92b4efc, 1); struct.pack_into("<Q", raid, 144, at); f = open(system + "p11", "r+b"); f.seek(at * 512); f.write(raid); f.close()'
[[ $(wipefs --noheadings -O TYPE "${system}p11") == linux_raid_member ]]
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
fresh
cp "$top/used" "$data"
seed data=DATA0001
refused 'add erase=DATA0001'
seed "data=$dev/disk/by-id/nvme-Model_DATA0001" erase=SPARE001
refused 'erase= names SPARE001'
seed data=DATA0001 erase=DATA0001
start
expect "$good1"
grep -q '^systemd-repart .*--empty=force' "$tmp/calls"
reboot
seed data=DATA0001 erase=DATA0001
start
expect "$good1"
no_creation
# DRBD metadata sits at the end of a drive, where wipefs reports nothing.
fresh
printf 'x' | dd of="$data" bs=1 seek=67104768 conv=notrunc status=none
seed data=DATA0001
refused 'is not blank'
# So does a mark within the last 16 MiB of a drive so large that no other check reads that place.
fresh
truncate -s 1G "$data"
printf 'x' | dd of="$data" bs=1M seek=1015 conv=notrunc status=none
seed data=DATA0001
refused 'is not blank; add erase=DATA0001'
# In the middle, 64 places are read.
fresh
world 'middle(data, 40 << 20)'
seed data=DATA0001
refused 'is not blank; add erase=DATA0001'
# So does the label of a volume group that was never finished.
fresh
printf 'LVM2 [unknown] - 0 other - ' | dd of="$data" conv=notrunc status=none
seed data=DATA0001 erase=DATA0001
start
expect "$good0 and $good1"
# An active volume group on a drive given up with consent is switched off first.
fresh
seed data=DATA0001 erase=DATA0001
printf 'LVM2 old 00 1 ' | dd of="$data" conv=notrunc status=none
world "world['active']['$dev/mapper/old-pool'] = '$data'"
start
expect "$good1"

# Names that do not single out one spare drive.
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
seed data=DATA0001 erase=DATA0001 force=yes
refused 'invalid storage.conf'
# A drive that shows up late is not missing, so its consent still counts.
fresh
cp "$top/used" "$data"
seed data=DATA0001 erase=DATA0001
cp "$tmp/world.json" "$tmp/late.json"
world 'del drives[data]'
start
expect "$good0 and $good1"

for point in 'pvcreate nvme0n1p11' 'half vgcreate vg_nvme0' 'vgcreate vg_nvme0' 'half lvcreate vg_nvme0' 'late lvcreate vg_nvme0' 'lvcreate vg_nvme0' 'untag vg_nvme0'; do
    fresh
    power_loss "$point"
    expect '.pools[0].error == "preparation did not finish"'
    reboot
    start
    expect "$good0"
done
# The power fails again while what an earlier boot left is removed.
fresh
for point in 'half lvcreate vg_nvme0' 'lvremove vg_nvme0' 'half lvcreate vg_nvme0' 'half lvcreate vg_nvme0'; do power_loss "$point"; reboot; done
start
expect "$good0"
# Without consent, a drive that gained content after the interruption is left alone.
fresh
start
seed data=DATA0001
power_loss before-repart
cp "$top/used" "$data"
reboot
refused 'add erase=DATA0001'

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
world 'world["health"] = {pool: "metadata_read_only" for pool in (system + "p11", data + "p1")}'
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

wait "$groups"
printf '%s\n' 'Storage pool tests passed'
