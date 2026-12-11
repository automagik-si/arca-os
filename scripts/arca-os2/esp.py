# SPDX-License-Identifier: Apache-2.0
"""Print one file from the EFI system partition of a GPT disk image, failing on anything unexpected."""
import struct
import sys

SECTOR = 512
ESP_TYPE = bytes.fromhex("28732ac11ff8d211ba4b00a0c93ec93b")


def fail(message):
    raise SystemExit(f"esp.py: {message}")


def esp_extent(disk):
    disk.seek(SECTOR)
    header = disk.read(92)
    if len(header) != 92 or header[:8] != b"EFI PART":
        fail("no GPT header")
    table_lba, count, size = struct.unpack_from("<QII", header, 72)
    if size < 128 or count > 1024:
        fail("implausible GPT partition table")
    disk.seek(table_lba * SECTOR)
    table = disk.read(count * size)
    extents = [struct.unpack_from("<QQ", table, i * size + 32) for i in range(count)
               if table[i * size:i * size + 16] == ESP_TYPE]
    if len(extents) != 1:
        fail(f"expected one ESP, found {len(extents)}")
    first, last = extents[0]
    return first * SECTOR, (last - first + 1) * SECTOR


def short_checksum(name):
    total = 0
    for byte in name:
        total = (((total & 1) << 7) + (total >> 1) + byte) & 0xFF
    return total


class Fat:
    def __init__(self, disk, offset, length):
        self.disk, self.offset, self.length = disk, offset, length
        boot = self.read(0, 512)
        if boot[510:] != b"\x55\xaa":
            fail("the ESP has no FAT boot sector")
        sector, per_cluster, reserved, fats, root_entries, total16, _, fat16 = struct.unpack_from("<HBHBHHBH", boot, 11)
        (total32,), (fat32,), (root_cluster,) = (struct.unpack_from("<I", boot, at) for at in (32, 36, 44))
        if sector not in (512, 1024, 2048, 4096) or not per_cluster or not fats:
            fail("the ESP has an invalid FAT boot sector")
        fat_size, total = fat16 or fat32, total16 or total32
        root_sectors = (root_entries * 32 + sector - 1) // sector
        self.fat = reserved * sector
        self.root = (reserved + fats * fat_size) * sector
        self.data = self.root + root_sectors * sector
        self.cluster = sector * per_cluster
        self.clusters = (total - reserved - fats * fat_size - root_sectors) // per_cluster
        self.bits = 12 if self.clusters < 4085 else 16 if self.clusters < 65525 else 32
        self.root_size = root_sectors * sector
        self.root_cluster = root_cluster if self.bits == 32 else None

    def read(self, start, size):
        if start < 0 or start + size > self.length:
            fail("FAT structure outside the ESP")
        self.disk.seek(self.offset + start)
        data = self.disk.read(size)
        if len(data) != size:
            fail("truncated ESP")
        return data

    def next(self, cluster):
        if self.bits == 12:
            value = struct.unpack("<H", self.read(self.fat + cluster + cluster // 2, 2))[0]
            value = value >> 4 if cluster & 1 else value & 0xFFF
            return None if value >= 0xFF8 else value
        if self.bits == 16:
            value = struct.unpack("<H", self.read(self.fat + 2 * cluster, 2))[0]
            return None if value >= 0xFFF8 else value
        value = struct.unpack("<I", self.read(self.fat + 4 * cluster, 4))[0] & 0x0FFFFFFF
        return None if value >= 0x0FFFFFF8 else value

    def chain(self, cluster):
        data, seen = bytearray(), set()
        while cluster is not None:
            if not 2 <= cluster < self.clusters + 2 or cluster in seen:
                fail("corrupt FAT cluster chain")
            seen.add(cluster)
            data += self.read(self.data + (cluster - 2) * self.cluster, self.cluster)
            cluster = self.next(cluster)
        return bytes(data)

    def entries(self, directory):
        # Like EDK II, a long name counts only as an unbroken N..1 chain whose checksum matches the short entry.
        parts, expect, checksum = [], 0, None
        for at in range(0, len(directory) - 31, 32):
            entry = directory[at:at + 32]
            if entry[0] == 0:
                return
            if entry[0] == 0xE5:
                parts, expect = [], 0
                continue
            attributes = entry[11]
            if attributes == 0x0F:
                order = entry[0] & 0x3F
                if entry[0] & 0x40 and 1 <= order <= 20:
                    parts, expect, checksum = [], order, entry[13]
                if not order or order != expect or entry[13] != checksum or entry[26:28] != b"\0\0":
                    parts, expect = [], 0
                    continue
                parts.insert(0, entry[1:11] + entry[14:26] + entry[28:32])
                expect -= 1
                continue
            if not attributes & 0x08:
                long_name = ""
                if parts and not expect and short_checksum(entry[:11]) == checksum:
                    long_name = b"".join(parts).decode("utf-16-le", "replace").split("\0")[0]
                base, ext = entry[:8].decode("latin-1").rstrip(), entry[8:11].decode("latin-1").rstrip()
                name = long_name or (f"{base}.{ext}" if ext else base)
                cluster = struct.unpack_from("<H", entry, 20)[0] << 16 | struct.unpack_from("<H", entry, 26)[0]
                yield name, bool(attributes & 0x10), cluster, struct.unpack_from("<I", entry, 28)[0]
            parts, expect = [], 0

    def cat(self, path):
        directory = self.chain(self.root_cluster) if self.root_cluster else self.read(self.root, self.root_size)
        *folders, leaf = path.strip("/").split("/")
        for wanted in folders:
            match = [e for e in self.entries(directory) if e[0].casefold() == wanted.casefold() and e[1]]
            if len(match) != 1:
                fail(f"{wanted} is not a single directory on the ESP")
            directory = self.chain(match[0][2])
        match = [e for e in self.entries(directory) if e[0].casefold() == leaf.casefold()]
        if len(match) != 1 or match[0][1]:
            fail(f"{path} is not a single file on the ESP")
        _, _, cluster, size = match[0]
        data = self.chain(cluster) if size else b""
        if len(data) < size:
            fail(f"{path} is truncated on the ESP")
        return data[:size]


def main():
    if len(sys.argv) != 3:
        fail("usage: esp.py DISK_IMAGE PATH")
    with open(sys.argv[1], "rb") as disk:
        sys.stdout.buffer.write(Fat(disk, *esp_extent(disk)).cat(sys.argv[2]))


main()
