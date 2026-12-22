#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Print which keys a unified kernel image was built with: prod, test, or nothing if it does not say."""
from pathlib import Path
import subprocess
import sys

from microcode import pe_sections

NAME = b"usr/lib/arca-os2/ca-mode"


def frame_end(data: bytes, pos: int) -> int:
    """Where the zstd frame at pos ends. ukify puts zeros between two of them, at which zstd stops."""
    if data[pos:pos + 4] != b"\x28\xb5\x2f\xfd":
        raise ValueError("not a zstd frame")
    flags = data[pos + 4]
    single = flags >> 5 & 1
    pos += 5 + (not single) + (0, 1, 2, 4)[flags & 3] + (single, 2, 4, 8)[flags >> 6]
    last = 0
    while not last:
        block = int.from_bytes(data[pos:pos + 3], "little")
        last, kind, size = block & 1, block >> 1 & 3, block >> 3
        pos += 3 + (1 if kind == 1 else size)
        if pos > len(data):
            raise ValueError("a zstd frame is cut")
    return pos + 4 * (flags >> 2 & 1)


def files(data: bytes) -> dict[bytes, bytes]:
    """The files of the archives in one frame. A later one replaces an earlier one, as in the kernel."""
    found, pos = {}, 0
    while pos + 110 <= len(data):
        if data[pos] == 0:
            pos += 4
            continue
        if data[pos:pos + 6] != b"070701":
            raise ValueError("not a newc archive")
        size, length = (int(data[pos + 6 + 8 * field:pos + 14 + 8 * field], 16) for field in (6, 11))
        start = (pos + 110 + length + 3) & ~3
        found[data[pos + 110:pos + 109 + length].removeprefix(b"./")] = data[start:start + size]
        pos = (start + size + 3) & ~3
    return found


def main(image: str) -> None:
    packed = pe_sections(Path(image).read_bytes())[".initrd"]
    mode, pos = b"", 0
    while pos < len(packed):
        if packed[pos] == 0:
            pos += 1
            continue
        end = frame_end(packed, pos)
        part = subprocess.run(["zstd", "-dc"], input=packed[pos:end], stdout=subprocess.PIPE, check=True).stdout
        mode, pos = files(part).get(NAME, mode), end
    print(mode.decode("ascii", "replace").strip())


if __name__ == "__main__":
    main(*sys.argv[1:])
