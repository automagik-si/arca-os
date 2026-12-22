#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Add a small initrd with settings to a unified kernel image. Its signature no longer fits and is removed."""
from pathlib import Path
import struct
import sys

SECTION = 40


def align(value: int, to: int) -> int:
    return (value + to - 1) // to * to


def main(source: str, extra: str, target: str) -> None:
    data = bytearray(Path(source).read_bytes())
    pe, = struct.unpack_from("<I", data, 0x3C)
    if data[:2] != b"MZ" or data[pe:pe + 4] != b"PE\0\0":
        raise ValueError("not a PE image")
    count, = struct.unpack_from("<H", data, pe + 6)
    optional = pe + 24
    if struct.unpack_from("<H", data, optional)[0] != 0x20B:
        raise ValueError("not a 64-bit image")
    table = optional + struct.unpack_from("<H", data, pe + 20)[0]
    headers = [bytes(data[table + SECTION * i:table + SECTION * (i + 1)]) for i in range(count)]
    names = [header[:8].rstrip(b"\0") for header in headers]
    # The microcode is the first part of what the kernel unpacks, and the smallest section that takes more files.
    if names.count(b".ucode") != 1:
        raise ValueError("the boot image has no single .ucode section")
    old = headers.pop(names.index(b".ucode"))
    size, _, raw, offset = struct.unpack_from("<IIII", old, 8)
    content = bytes(data[offset:offset + min(size, raw)])
    content += bytes(-len(content) % 4) + Path(extra).read_bytes()

    memory, file = struct.unpack_from("<II", data, optional + 32)
    end = max(address + length for length, address in (struct.unpack_from("<II", h, 8) for h in headers + [old]))
    address = align(end, memory)
    signature = optional + 112 + 8 * 4
    start, length = struct.unpack_from("<II", data, signature)
    if start:
        if start + length != len(data):
            raise ValueError("unexpected data after the signature")
        del data[start:]
        struct.pack_into("<II", data, signature, 0, 0)
    data += bytes(align(len(data), file) - len(data))
    new = old[:8] + struct.pack("<IIII", len(content), address, align(len(content), file), len(data)) + old[24:]
    for i, header in enumerate([*headers, new]):
        data[table + SECTION * i:table + SECTION * (i + 1)] = header
    struct.pack_into("<I", data, optional + 56, align(address + len(content), memory))
    struct.pack_into("<I", data, optional + 64, 0)
    data += content + bytes(align(len(content), file) - len(content))
    Path(target).write_bytes(data)


if __name__ == "__main__":
    main(*sys.argv[1:])
