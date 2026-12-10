#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Check that a UKI or initrd carries early-loadable Intel and AMD microcode."""
from pathlib import Path
import struct
import sys

INTEL = "kernel/x86/microcode/GenuineIntel.bin"
AMD = "kernel/x86/microcode/AuthenticAMD.bin"
AMD_MAGIC = 0x00414D44


def pe_sections(data: bytes) -> dict[str, bytes]:
    if data[:2] != b"MZ":
        raise ValueError("not a PE image")
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    if data[pe:pe + 4] != b"PE\0\0":
        raise ValueError("missing PE signature")
    count, = struct.unpack_from("<H", data, pe + 6)
    optional, = struct.unpack_from("<H", data, pe + 20)
    table = pe + 24 + optional
    sections = {}
    for index in range(count):
        entry = table + 40 * index
        name = data[entry:entry + 8].rstrip(b"\0").decode("ascii", "replace")
        virtual, _, raw, offset = struct.unpack_from("<IIII", data, entry + 8)
        length = min(virtual, raw) if virtual else raw
        sections[name] = data[offset:offset + length]
    return sections


def early_cpio(data: bytes) -> dict[str, bytes]:
    """Parse the uncompressed newc archives the kernel scans at the start of the initrd."""
    files, pos = {}, 0
    while pos + 110 <= len(data) and data[pos:pos + 6] in (b"070701", b"070702"):
        fields = [int(data[pos + 6 + 8 * i:pos + 14 + 8 * i], 16) for i in range(13)]
        size, namesize = fields[6], fields[11]
        name_end = pos + 110 + namesize
        name = data[pos + 110:name_end - 1].decode("utf-8", "replace").removeprefix("./")
        start = (name_end + 3) & ~3
        pos = (start + size + 3) & ~3
        if pos > len(data) + 3:
            raise ValueError(f"truncated cpio member {name}")
        if name == "TRAILER!!!":
            while pos < len(data) and data[pos] == 0:
                pos += 1
            continue
        files[name] = data[start:start + size]
    return files


def check_intel_extended(blob: bytes, pos: int, datasize: int, totalsize: int) -> None:
    ext, size = pos + 48 + datasize, totalsize - 48 - datasize
    if not size:
        return
    if size < 20:
        raise ValueError(f"truncated Intel extended signature table at byte {pos}")
    count, _ = struct.unpack_from("<II", blob, ext)
    if size != 20 + 12 * count:
        raise ValueError(f"invalid Intel extended signature table at byte {pos}")
    if sum(struct.unpack_from(f"<{size // 4}I", blob, ext)) & 0xFFFFFFFF:
        raise ValueError(f"Intel extended signature checksum mismatch at byte {pos}")
    sig, cksum, pf = (struct.unpack_from("<I", blob, pos + offset)[0] for offset in (12, 16, 24))
    for index in range(count):
        entry = struct.unpack_from("<III", blob, ext + 20 + 12 * index)
        if (sig + pf + cksum - sum(entry)) & 0xFFFFFFFF:
            raise ValueError(f"Intel extended signature {index} mismatch at byte {pos}")


def check_intel(blob: bytes) -> int:
    count, pos = 0, 0
    while pos < len(blob):
        if len(blob) - pos < 48:
            raise ValueError("truncated Intel microcode header")
        hdrver, _, _, _, _, loader, _, datasize, totalsize = struct.unpack_from("<9I", blob, pos)
        datasize = datasize or 2000
        totalsize = totalsize or 2048
        if hdrver != 1 or loader != 1 or totalsize < datasize + 48 or totalsize % 4 or pos + totalsize > len(blob):
            raise ValueError(f"invalid Intel microcode update at byte {pos}")
        if sum(struct.unpack_from(f"<{(datasize + 48) // 4}I", blob, pos)) & 0xFFFFFFFF:
            raise ValueError(f"Intel microcode checksum mismatch at byte {pos}")
        check_intel_extended(blob, pos, datasize, totalsize)
        count, pos = count + 1, pos + totalsize
    if not count:
        raise ValueError("empty Intel microcode")
    return count


def check_amd(blob: bytes) -> int:
    count, pos = 0, 0
    while pos < len(blob):
        if len(blob) - pos < 12:
            raise ValueError("truncated AMD microcode container")
        magic, kind, size = struct.unpack_from("<III", blob, pos)
        if magic != AMD_MAGIC or kind != 0 or not size or pos + 12 + size > len(blob):
            raise ValueError(f"invalid AMD microcode container at byte {pos}")
        pos += 12 + size
        while pos < len(blob) and struct.unpack_from("<I", blob, pos)[0] != AMD_MAGIC:
            if len(blob) - pos < 8:
                raise ValueError("truncated AMD microcode patch")
            kind, size = struct.unpack_from("<II", blob, pos)
            if kind != 1 or not size or pos + 8 + size > len(blob):
                raise ValueError(f"invalid AMD microcode patch at byte {pos}")
            count, pos = count + 1, pos + 8 + size
    if not count:
        raise ValueError("empty AMD microcode")
    return count


def audit(path: Path) -> str:
    data = path.read_bytes()
    if data[:2] == b"MZ":
        sections = pe_sections(data)
        source = ".ucode" if ".ucode" in sections else ".initrd"
        data = sections.get(source, b"")
    else:
        source = "initrd"
    files = early_cpio(data)
    for name in (INTEL, AMD):
        if not files.get(name):
            raise ValueError(f"{source} lacks an uncompressed early {name}")
    return f"{source}: {check_intel(files[INTEL])} Intel updates, {check_amd(files[AMD])} AMD patches"


if __name__ == "__main__":
    try:
        print(audit(Path(sys.argv[1])))
    except (IndexError, OSError, ValueError, struct.error) as error:
        raise SystemExit(f"Arca OS 2 microcode: {error}") from error
