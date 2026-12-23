package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"strings"
	"unicode/utf16"
)

// fatVolume reads a FAT32 volume in a file without a mount. It never writes, and a mistake in it cannot do harm: a repair goes
// on only if this finds the content that the kernel has read from the partition before.
type fatVolume struct {
	disk  io.ReaderAt
	table []byte
	block int64
	data  int64
	found func(name string, digest string)
}

func readFAT(volume string, found func(name string, digest string)) error {
	disk, err := os.Open(volume)
	if err != nil {
		return err
	}

	defer func() { _ = disk.Close() }()

	header := make([]byte, 512)

	_, err = disk.ReadAt(header, 0)
	if err != nil {
		return err
	}

	sector := int64(binary.LittleEndian.Uint16(header[11:]))
	table := int64(binary.LittleEndian.Uint16(header[14:])) * sector
	size := int64(binary.LittleEndian.Uint32(header[36:])) * sector
	v := fatVolume{disk: disk, block: int64(header[13]) * sector, data: table + int64(header[16])*size, found: found}

	if v.block == 0 || size > 1<<30 {
		return errors.New("the copy of the boot partition is no FAT32 volume")
	}

	v.table = make([]byte, size)

	_, err = disk.ReadAt(v.table, table)
	if err == nil {
		v.folder("", binary.LittleEndian.Uint32(header[44:]), 0)
	}

	return err
}

// chain returns the content of the blocks from first on, for size bytes at most.
func (v *fatVolume) chain(first uint32, size int64) io.Reader {
	var parts []io.Reader

	for block := int64(first & 0x0fffffff); size > 0 && block >= 2 && block*4+4 <= int64(len(v.table)); {
		parts = append(parts, io.NewSectionReader(v.disk, v.data+(block-2)*v.block, min(size, v.block)))
		size -= v.block
		block = int64(binary.LittleEndian.Uint32(v.table[block*4:]) & 0x0fffffff)
	}

	return io.MultiReader(parts...)
}

func (v *fatVolume) folder(path string, first uint32, depth int) {
	// A folder has 65536 entries at most.
	content, err := io.ReadAll(v.chain(first, 65536*32))
	if err != nil {
		return
	}

	// A long name begins with its last part, which has a mark. The parts count down to 1, and the short name follows with the sum
	// that is in each of them. Anything else is left of another name.
	long, part, sum := "", 0, byte(0)

	for ; len(content) >= 32 && content[0] != 0; content = content[32:] {
		record := content[:32]

		if record[0] != 0xe5 && record[11] == 0x0f {
			number := int(record[0] &^ 0x40)

			switch {
			case record[0]&0x40 != 0:
				long, part, sum = longName(record), number, record[13]
			case number == part-1 && record[13] == sum:
				long, part = longName(record)+long, number
			default:
				part = 0
			}

			continue
		}

		name := long
		if part != 1 || sum != shortSum(record[:11]) {
			name = strings.TrimSuffix(string(bytes.TrimSpace(record[:8]))+"."+string(bytes.TrimSpace(record[8:11])), ".")
		}

		part = 0
		start := uint32(binary.LittleEndian.Uint16(record[20:]))<<16 | uint32(binary.LittleEndian.Uint16(record[26:]))
		size := int64(binary.LittleEndian.Uint32(record[28:]))

		switch {
		case record[0] == 0xe5 || record[0] == '.' || record[11]&0x08 != 0:
		case record[11]&0x10 == 0:
			hash := sha256.New()

			n, err := io.Copy(hash, v.chain(start, size))
			if err == nil && n == size {
				v.found(path+name, hex.EncodeToString(hash.Sum(nil)))
			}
		case depth < 3 && (depth > 0 || strings.EqualFold(name, "EFI")):
			v.folder(path+name+"/", start, depth+1)
		default:
		}
	}
}

// shortSum is the sum of a short name that each part of its long name has.
func shortSum(name []byte) byte {
	sum := byte(0)
	for _, letter := range name {
		sum = sum>>1 | sum<<7
		sum += letter
	}

	return sum
}

func longName(record []byte) string {
	var letters []uint16

	for _, at := range []int{1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30} {
		letter := binary.LittleEndian.Uint16(record[at:])
		if letter == 0 {
			break
		}

		letters = append(letters, letter)
	}

	return string(utf16.Decode(letters))
}
