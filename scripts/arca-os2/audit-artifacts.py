#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Check the signed initrd layout and firmware shared with EROFS /usr."""
import filecmp
from functools import cache
from pathlib import Path
import lzma
import mmap
import os
import re
import stat
import subprocess
import sys
import zlib


def check_initrd(uki, split, base, modules):
    if not filecmp.cmp(uki, split, shallow=False):
        raise ValueError("split initrd differs from the signed UKI .initrd section")
    with uki.open("rb") as section, mmap.mmap(section.fileno(), 0, access=mmap.ACCESS_READ) as payload:
        offset = 0
        for archive in (base, modules):
            data = archive.read_bytes()
            end = offset + len(data)
            # ukify pads each archive to a four-byte boundary.
            aligned = (end + 3) & ~3
            if not data or payload[offset:end] != data or payload[end:aligned] != bytes(aligned - end):
                raise ValueError(f"{archive.name} does not match the UKI initrd archive at byte {offset}")
            offset = aligned
        if offset != len(payload):
            raise ValueError("unexpected data after the UKI kernel-modules archive")


class Erofs:
    def __init__(self, image):
        self.image = image

    @cache
    def entries(self, directory):
        path = "/" + "/".join(directory)
        result = subprocess.run(["dump.erofs", "--ls", "--path=" + path, self.image], capture_output=True)
        if result.returncode or result.stderr or b"  FILENAME\n" not in result.stdout:
            raise ValueError(f"cannot list EROFS directory {path}")
        return set(re.findall(rb"^[ \t]*[0-9]+ +[0-7]  (.+)$", result.stdout, re.MULTILINE))

    @cache
    def kind(self, path):
        name = "/" + "/".join(path)
        result = subprocess.run(["dump.erofs", "--path=" + name, self.image], capture_output=True)
        encoded = os.fsencode(name)
        if not result.stdout and result.stderr.strip() == b"<E> erofs: read inode failed @ " + encoded:
            if os.fsencode(path[-1]) not in self.entries(path[:-1]):
                return None
        header = b"Path : " + encoded + b"\n"
        if result.returncode or result.stderr or not result.stdout.startswith(header):
            raise ValueError(f"cannot inspect EROFS inode {name}")
        size_line = result.stdout[len(header):].partition(b"\n")[0]
        match = re.fullmatch(rb"Size: \d+  On-disk size: \d+  (.+)", size_line)
        if not match:
            raise ValueError(f"cannot identify EROFS inode type for {name}")
        return {b"regular file": "file", b"directory": "dir", b"symlink file": "link"}.get(match[1], "other")

    def read(self, path):
        name = "/" + "/".join(path)
        result = subprocess.run(["dump.erofs", "--cat", "--path=" + name, self.image], capture_output=True)
        if result.returncode or result.stderr:
            raise ValueError(f"cannot read EROFS inode {name}")
        return result.stdout

    def readlink(self, path):
        return os.fsdecode(self.read(path))


class Initrd:
    def __init__(self, root):
        self.root = root

    def kind(self, path):
        try:
            mode = self.root.joinpath(*path).lstat().st_mode
        except FileNotFoundError:
            return None
        return {
            stat.S_IFREG: "file", stat.S_IFDIR: "dir", stat.S_IFLNK: "link"
        }.get(stat.S_IFMT(mode), "other")

    def read(self, path):
        return self.root.joinpath(*path).read_bytes()

    def readlink(self, path):
        return os.readlink(self.root.joinpath(*path))


def resolve(tree, parts):
    links_left = 40

    def walk(path, components):
        nonlocal links_left
        kind = "dir"
        for part in components:
            if kind != "dir":
                raise ValueError(f"/{'/'.join(path)} is not a directory")
            if part in ("", "."):
                continue
            if part == "..":
                if not path:
                    raise ValueError("firmware symlink escapes the image root")
                path = path[:-1]
                continue
            path += (part,)
            kind = tree.kind(path)
            if kind is None:
                return None
            if kind == "link":
                link = "/" + "/".join(path)
                if not links_left:
                    raise ValueError(f"too many firmware symlinks at {link}")
                links_left -= 1
                target = tree.readlink(path)
                if not target or "\0" in target:
                    raise ValueError(f"invalid firmware symlink {link}")
                resolved = walk(() if target.startswith("/") else path[:-1], target.split("/"))
                if resolved is None:
                    raise ValueError(f"dangling firmware symlink {link}")
                path, kind = resolved
        return path, kind

    return walk((), parts)


def zstd_frame_size(data, candidate):
    if len(data) < 5:
        raise ValueError(f"cannot decompress {candidate}: truncated Zstandard header")
    fhd = data[4]
    fcs_flag = (fhd >> 6) & 3
    single_segment = (fhd >> 5) & 1
    if fcs_flag == 0 and single_segment == 0:
        raise ValueError(f"cannot decompress {candidate}: unknown Zstandard frame content size")

    # RFC 8878: the window descriptor and dictionary ID precede the content size.
    start = 5 + (1 - single_segment) + (0, 1, 2, 4)[fhd & 3]
    size_bytes = 1 << fcs_flag
    offset = start + size_bytes
    size = int.from_bytes(data[start:offset], "little") + (256 if size_bytes == 2 else 0)
    # Require the last block and its optional checksum to end at EOF.
    while offset + 3 <= len(data):
        block = int.from_bytes(data[offset:offset + 3], "little")
        block_type = (block >> 1) & 3
        offset += 3 + (1 if block_type == 1 else block >> 3)
        if block & 1:
            if offset + (4 if fhd & 4 else 0) == len(data):
                return size
            break
    raise ValueError(f"cannot decompress {candidate}: expected a single Zstandard frame")


def decompress_xz(data, candidate):
    flags = data[6:8]
    if (len(data) < 12 or flags[0] or flags[1] & 0xf0
            or zlib.crc32(flags) != int.from_bytes(data[8:12], "little")):
        raise ValueError(f"cannot decompress {candidate}: invalid XZ stream header")
    if flags[1] not in (lzma.CHECK_NONE, lzma.CHECK_CRC32):
        raise ValueError(f"cannot decompress {candidate}: unsupported XZ integrity check")
    decoder = lzma.LZMADecompressor(format=lzma.FORMAT_XZ)
    try:
        decoded = decoder.decompress(data)
    except lzma.LZMAError as error:
        raise ValueError(f"cannot decompress {candidate}: {error}") from error
    if not decoder.eof or decoder.unused_data:
        raise ValueError(f"cannot decompress {candidate}: expected a single XZ stream ending at EOF")
    return decoded


def read_firmware(tree, prefix, blob):
    for suffix, decoder, magic in (
        ("", None, b""),
        (".zst", "zstd", b"\x28\xb5\x2f\xfd"),
        (".xz", "xz", b"\xfd7zXZ\x00"),
    ):
        candidate = prefix + blob + suffix
        resolved = resolve(tree, tuple(candidate.split("/")))
        if resolved is None:
            continue
        path, kind = resolved
        if kind != "file":
            raise ValueError(f"{candidate} does not resolve to a regular file")
        data = tree.read(path)
        if decoder and not data.startswith(magic):
            format_name = "Zstandard" if decoder == "zstd" else "XZ"
            raise ValueError(f"cannot decompress {candidate}: invalid {format_name} magic")
        if decoder == "xz":
            data = decompress_xz(data, candidate)
        elif decoder == "zstd":
            frame_size = zstd_frame_size(data, candidate)
            result = subprocess.run(["zstd", "--format=zstd", "-dc"], input=data, capture_output=True)
            if result.returncode:
                raise ValueError(f"cannot decompress {candidate}: {os.fsdecode(result.stderr).strip()}")
            data = result.stdout
            if frame_size != len(data):
                raise ValueError(f"cannot decompress {candidate}: Zstandard frame content size differs from decoded size")
        if not data:
            raise ValueError(f"empty firmware {candidate}")
        return candidate, data
    raise ValueError(f"missing firmware {prefix}{blob}")


def audit_firmware(tree, label, prefix, blob, driver):
    try:
        return read_firmware(tree, prefix, blob)
    except (OSError, ValueError) as error:
        raise ValueError(f"{label} firmware {blob} for {driver}: {error}") from error


def check_firmware(image, root, driver):
    erofs = Erofs(image)
    initrd = Initrd(root)
    for blob in sys.stdin.read().splitlines():
        if not blob:
            continue
        if blob.startswith("/") or ".." in blob.split("/"):
            raise ValueError(f"invalid firmware declaration {blob!r} for {driver}")
        erofs_name, erofs_data = audit_firmware(erofs, "EROFS /usr", "lib/firmware/", blob, driver)
        name, data = audit_firmware(initrd, "initrd", "usr/lib/firmware/", blob, driver)
        if erofs_data != data:
            raise ValueError(f"EROFS /usr and initrd firmware differ for {driver}: {blob}")
        print(f"  usr/{erofs_name} initrd:{name}")


if __name__ == "__main__":
    command, *args = sys.argv[1:]
    try:
        if command == "initrd":
            check_initrd(*map(Path, args))
        elif command == "firmware":
            check_firmware(Path(args[0]), Path(args[1]), args[2])
        else:
            raise ValueError(f"unknown artifact check {command}")
    except (OSError, ValueError) as error:
        raise SystemExit(f"arca-os2: {error}") from error
