# SPDX-License-Identifier: Apache-2.0
"""Fail on an ordering cycle in the boot transaction systemd would build for the given targets."""
import os
from pathlib import Path
import re
import sys

# usage: unit-order.py ROOT GOAL... [--expect UNIT...]
args = sys.argv[1:]
expect = args[args.index("--expect") + 1:] if "--expect" in args else []
root, *goals = args[:args.index("--expect")] if expect else args
unit_dir = Path(root) / "usr/lib/systemd/system"
PULLS = ("Requires", "Wants", "BindsTo", "Requisite")
ORDER = ("After", "Before")


def read(path, deps):
    section = None
    lines = path.read_text(errors="replace").replace("\\\n", " ").splitlines()
    for line in lines:
        line = line.strip()
        if not line or line[0] in "#;":
            continue
        if line.startswith("["):
            section = line
            continue
        key, _, value = line.partition("=")
        key = key.strip()
        if section == "[Unit]" and key in PULLS + ORDER + ("RequiresMountsFor", "DefaultDependencies"):
            if key == "DefaultDependencies":
                deps[key] = value.strip().lower() not in ("no", "false", "0")
            elif not value.strip():
                deps[key] = []
            else:
                deps.setdefault(key, []).extend(value.split())


def escape(path):
    path = path.strip("/")
    if not path:
        return "-.mount"
    return re.sub(r"[^A-Za-z0-9:_./]", lambda m: "\\x%02x" % ord(m.group()), path).replace("/", "-") + ".mount"


cache = {}


def load(name):
    if name in cache:
        return cache[name]
    path = unit_dir / name
    if not path.exists() and "@" in name:
        path = unit_dir / re.sub(r"@[^.]*\.", "@.", name)
    if not path.is_file() or os.path.realpath(path) == "/dev/null":
        cache[name] = None
        return None
    deps = {"DefaultDependencies": True}
    read(path, deps)
    for drop in sorted(unit_dir.glob(f"{name}.d/*.conf")):
        read(drop, deps)
    for kind, key in ((".wants", "Wants"), (".requires", "Requires")):
        folder = unit_dir / f"{name}{kind}"
        if folder.is_dir():
            deps.setdefault(key, []).extend(entry.name for entry in folder.iterdir())
    for target in deps.pop("RequiresMountsFor", []):
        parts = Path(target).parts
        for depth in range(2, len(parts) + 1):
            mount = escape(str(Path(*parts[:depth])))
            if (unit_dir / mount).is_file():
                deps.setdefault("Requires", []).append(mount)
                deps.setdefault("After", []).append(mount)
    suffix = name.rsplit(".", 1)[-1]
    if deps["DefaultDependencies"]:
        if suffix in ("service", "socket", "timer", "path"):
            deps.setdefault("Requires", []).append("sysinit.target")
            deps.setdefault("After", []).append("sysinit.target")
        if suffix == "service":
            deps["After"].append("basic.target")
        elif suffix in ("socket", "timer", "path"):
            deps.setdefault("Before", []).append(f"{suffix}s.target")
        elif suffix == "mount":
            deps.setdefault("After", []).append("local-fs-pre.target")
            deps.setdefault("Before", []).append("local-fs.target")
    cache[name] = deps
    return deps


# Everything the goals pull in, as systemd's transaction would.
jobs, pending = set(), list(goals)
while pending:
    name = pending.pop()
    if name in jobs or load(name) is None:
        continue
    jobs.add(name)
    pending.extend(dep for key in PULLS for dep in cache[name].get(key, []))
missing = sorted(set(expect) - jobs)
if missing:
    raise SystemExit("not in the boot transaction: " + " ".join(missing))
edges = {name: set() for name in jobs}
for name in jobs:
    deps = cache[name]
    for dep in deps.get("After", []):
        if dep in jobs:
            edges[dep].add(name)
    for dep in deps.get("Before", []):
        if dep in jobs:
            edges[name].add(dep)
    # A target starts after the units it pulls in, unless either side opted out or it is already ordered first.
    if name.endswith(".target") and deps["DefaultDependencies"]:
        for dep in deps.get("Wants", []) + deps.get("Requires", []):
            if dep not in jobs or dep == name or not cache[dep]["DefaultDependencies"]:
                continue
            if name in cache[dep].get("After", []) or dep in deps.get("Before", []):
                continue
            edges[dep].add(name)

state, stack = {}, []


def visit(node):
    state[node] = 1
    stack.append(node)
    for nxt in sorted(edges[node]):
        if state.get(nxt) == 1:
            cycle = stack[stack.index(nxt):] + [nxt]
            raise SystemExit("ordering cycle: " + " -> ".join(cycle))
        if nxt not in state:
            visit(nxt)
    stack.pop()
    state[node] = 2


sys.setrecursionlimit(10000)
for node in sorted(edges):
    if node not in state:
        visit(node)
print(f"{len(jobs)} units ordered without a cycle")
