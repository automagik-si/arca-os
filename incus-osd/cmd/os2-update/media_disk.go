package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/foxboron/go-uefi/authenticode"

	"github.com/lxc/incus-os/incus-osd/internal/util"
)

const espType = "c12a7328-f81f-11d2-ba4b-00a0c93ec93b"

// owned are the partitions with the machine's data. The media never writes to them.
var owned = []struct{ name, kind string }{
	{"root", "4f68bce3-e8cd-4db1-96e7-fbcaf984b709"},
	{"arca-state", "0fc63daf-8483-4772-8e79-3d69d8477de4"},
	{"arca-engine", "0fc63daf-8483-4772-8e79-3d69d8477de4"},
}

var virtualDisks = regexp.MustCompile(`^(?:loop|ram|zram|dm-|md|sr|fd|nbd)`)

func (*media) read1(path string) string {
	data, _ := os.ReadFile(path)

	return strings.TrimSpace(string(data))
}

// disks lists the drives of the machine that are there now.
func (m *media) disks() []string {
	entries, _ := os.ReadDir(filepath.Join(m.sys, "block"))
	disks := []string{}

	for _, entry := range entries {
		dir := filepath.Join(m.sys, "block", entry.Name())
		size := m.read1(filepath.Join(dir, "size"))

		if virtualDisks.MatchString(entry.Name()) || size == "" || size == "0" || m.read1(filepath.Join(dir, "hidden")) == "1" {
			continue
		}

		disks = append(disks, filepath.Join(m.dev, entry.Name()))
	}

	return disks
}

// holdsArca says whether a table is one that the first start of an Arca OS 2 image made.
func holdsArca(table []partition) bool {
	system := slices.ContainsFunc(table, func(p partition) bool {
		return p.Type == slotTypes[0] && (strings.HasPrefix(p.Name, "usr-") || labelPattern.MatchString(p.Name))
	})
	last := slices.ContainsFunc(table, func(p partition) bool { return p.number > 4 })

	return system && last
}

// findDisk waits until the drivers have found their disks, and never chooses between two.
func (m *media) findDisk(name string) (string, error) {
	_ = command(m.udevadm, "settle", "--timeout=60").Run()

	named := ""
	if name != "" {
		named = filepath.Join(m.dev, strings.TrimPrefix(name, "/dev/"))
	}

	seen := []string{}
	since := time.Now()

	for until := time.Now().Add(m.giveUp); ; time.Sleep(m.pause) {
		found := []string{}

		disks := m.disks()
		if !slices.Equal(disks, seen) {
			seen, since = disks, time.Now()
		}

		for _, disk := range disks {
			table, err := m.table(disk)
			if err == nil && holdsArca(table) {
				found = append(found, disk)
			}
		}

		if named != "" {
			target, err := filepath.EvalSymlinks(named)
			if err == nil && slices.ContainsFunc(found, func(disk string) bool { return sameFile(disk, target) }) {
				return found[slices.IndexFunc(found, func(disk string) bool { return sameFile(disk, target) })], nil
			}
		} else if len(found) > 0 && time.Since(since) >= m.settleFor {
			if len(found) == 1 {
				return found[0], nil
			}

			for _, disk := range found {
				m.sayf("Installed on %s", m.describe(disk))
			}

			return "", fail(kindState, "more than one disk holds an installed Arca OS 2: name one in the settings with disk=/dev/disk/by-id/NAME")
		}

		if time.Now().Before(until) {
			continue
		}

		for _, disk := range disks {
			m.sayf("Disk %s", m.describe(disk))
		}

		if named != "" {
			return "", fail(kindState, "the disk %s is not there or holds no installed Arca OS 2", name)
		}

		return "", fail(kindState, "no disk of this machine holds an installed Arca OS 2")
	}
}

func sameFile(a string, b string) bool {
	one, err := os.Stat(a)
	if err != nil {
		return false
	}

	two, err := os.Stat(b)

	return err == nil && os.SameFile(one, two)
}

// describe names a disk so that its owner recognizes it, with the name the settings take.
func (m *media) describe(disk string) string {
	dir := filepath.Join(m.sys, "block", filepath.Base(disk))
	sectors, _ := strconv.ParseInt(m.read1(filepath.Join(dir, "size")), 10, 64)
	words := []string{disk + ",", strconv.FormatInt(sectors>>21, 10) + " GiB"}

	for _, name := range []string{"device/model", "device/serial"} {
		value := m.read1(filepath.Join(dir, name))
		if value != "" {
			words = append(words, value)
		}
	}

	links, _ := filepath.Glob(filepath.Join(m.dev, "disk/by-id/*"))
	for _, link := range links {
		if sameFile(link, disk) {
			words = append(words, "\n    /dev/disk/by-id/"+filepath.Base(link))
		}
	}

	return strings.Join(words, " ")
}

// checkLayout accepts exactly the partitions that an image makes. Those after the tenth belong to the owner, but none may
// look like a place for a version.
func checkLayout(table []partition) error {
	numbers := make([]string, 0, len(table))
	for _, p := range table {
		numbers = append(numbers, strconv.Itoa(p.number))
	}

	if len(table) < 10 || !strings.HasPrefix(strings.Join(numbers, " ")+" ", "1 2 3 4 5 6 7 8 9 10 ") {
		return fail(kindState, "the disk has the partitions %s and not 1 to 10", strings.Join(numbers, " "))
	}

	for i, p := range table[:10] {
		kind, names := espType, []string{"esp"}

		switch {
		case i >= 7:
			kind, names = owned[i-7].kind, []string{owned[i-7].name}
		case i >= 1:
			suffix := slotSuffixes[(i-1)%3]
			kind = slotTypes[(i-1)%3]
			names = []string{"_empty", "usr-" + string("ab"[(i-1)/3]) + suffix}

			if labelPattern.MatchString(strings.TrimSuffix(p.Name, suffix)) {
				names = append(names, p.Name)
			}
		default:
		}

		if p.Type != kind || !slices.Contains(names, p.Name) {
			return fail(kindState, "partition %d is named %.40q or has a type that Arca OS 2 did not give it", p.number, p.Name)
		}
	}

	for _, p := range table[10:] {
		if p.Type == espType || slices.Contains(slotTypes, p.Type) {
			return fail(kindState, "partition %d has a type that Arca OS 2 uses for the system", p.number)
		}
	}

	return nil
}

// open finds the version this disk starts today, which is the newest confirmed one, and makes it the running one for the
// code that updates a machine.
func (m *media) open(disk string) (*state, error) {
	table, err := m.table(disk)
	if err != nil {
		return nil, err
	}

	err = checkLayout(table)
	if err != nil {
		return nil, err
	}

	m.boot = filepath.Join(m.run, "esp")
	m.esp = filepath.Join(m.boot, "EFI/Linux")
	m.loader = filepath.Join(m.boot, "loader/loader.conf")
	m.records = filepath.Join(m.run, "records")
	m.disk, m.cmdline, m.osRelease = filepath.Join(m.run, "disk"), filepath.Join(m.run, "cmdline"), filepath.Join(m.run, "os-release")

	m.broken, err = m.examine(context.Background(), table[0].Node)
	if err != nil {
		return nil, err
	}

	err = m.attach("vfat", table[0].Node, m.boot, false)
	if err != nil {
		return nil, fail(kindState, "the boot partition of %s cannot be read", disk)
	}

	m.node = table[0].Node

	entries, err := m.entries()
	if err != nil {
		return nil, err
	}

	version := ""

	for _, e := range entries {
		if !e.counted {
			version = max(version, e.version)
		}
	}

	if version == "" {
		return nil, fail(kindState, "the boot partition of %s has no confirmed version that could be kept", disk)
	}

	image, err := readImage(filepath.Join(m.esp, "ArcaOS_"+version+".efi"))
	if err != nil || image.version != version || image.hash == "" {
		return nil, fail(kindState, "the boot image of the installed version %s cannot be read", version)
	}

	for path, content := range map[string]string{
		m.disk: disk + "\n", m.cmdline: "usrhash=" + image.hash + "\n", m.osRelease: "IMAGE_VERSION=" + version + "\n",
	} {
		err = os.WriteFile(path, []byte(content), 0o600)
		if err != nil {
			return nil, err
		}
	}

	err = m.writeDefinitions(disk, version)
	if err != nil {
		return nil, err
	}

	return m.read()
}

// inspect proves that the installed version works on this machine and that the profile of this medium is the same.
func (m *media) inspect(s *state) error {
	modes := map[string]string{}

	for _, name := range []string{"security-mode", "secure-boot-mode"} {
		out, err := command(filepath.Join(m.image, name)).Output()
		modes[name] = strings.TrimSpace(string(out))

		if err != nil {
			return fail(kindState, "the TPM or Secure Boot of this machine is not what this release needs")
		}
	}

	usr := filepath.Join(m.run, "usr")

	err := m.attach("erofs", s.running.data.Node, usr, false)
	if err != nil {
		return fail(kindState, "the installed version %s cannot be read", s.version)
	}

	if versionIn(m.read1(filepath.Join(usr, "lib/os-release"))) != s.version {
		return fail(kindState, "the boot image of version %s belongs to another version", s.version)
	}

	for file, missing := range map[string]string{"encryption-profile": "tpm2", "secure-boot-profile": "required"} {
		installed := m.read1(filepath.Join(usr, "lib/arca-os2", file))
		if installed == "" {
			installed = missing
		}

		if installed != m.imageFile(file) {
			return fail(kindState, "the installed version has the profile %q and this medium %q: use the medium for that profile", installed, m.imageFile(file))
		}
	}

	err = m.detach(usr)
	if err != nil {
		return err
	}

	image, err := readImage(filepath.Join(m.esp, s.entry(s.version).file))
	if err != nil {
		return err
	}

	_, tpm, _ := strings.Cut(modes["security-mode"], " ")

	for _, p := range s.table[7:10] {
		tokens, encrypted := m.luksTokens(s.disk, p)

		switch {
		case encrypted && tpm != "true":
			return fail(kindState, "%s is locked with a TPM that this machine does not have", p.Name)
		case !encrypted && tpm == "true":
			return fail(kindState, "%s is not encrypted although this machine has a TPM, which no version starts with", p.Name)
		case encrypted && len(tokens) == 0:
			return fail(kindState, "%s has no key in the TPM", p.Name)
		case encrypted && m.unlocks(s.disk, p, image.policyKey) != nil:
			return fail(kindState, "the installed version itself cannot unlock %s", p.Name)
		default:
		}
	}

	m.faults = m.oldFaults(s)
	m.sayf("Checking the installed version, which must be able to start again.")

	return m.startable(s)
}

// oldFaults are the health checks that the installed version may fail already, so that the new one is not refused for them.
// Nothing here can run those checks. The perimeter has no part in the virtual machines, so it is always on the list. Of what
// they need, only a loss that the disk shows is: for any other one the new version has to go back.
func (m *media) oldFaults(s *state) []string {
	faults := []string{"perimeter"}
	engine := s.table[9]
	header := make([]byte, 512)

	disk, err := os.Open(s.disk)
	if err != nil {
		return faults
	}

	defer func() { _ = disk.Close() }()

	_, err = disk.ReadAt(header, engine.Start*engine.sector)

	switch {
	case err != nil || bytes.HasPrefix(header, []byte("LUKS\xba\xbe")):
		return faults
	case !bytes.HasPrefix(header, []byte("XFSB")):
		faults = append(faults, "engine-mount")
	case binary.BigEndian.Uint32(header[212:])&4 == 0: // See sb_features_ro_compat in the XFS format.
		faults = append(faults, "engine-reflink")
	default:
		return faults
	}

	m.sayf("Partition %d is not as an image makes it, so the new version does not go back for that.", engine.number)

	return faults
}

// bootLoaders are the places from which firmware, or another boot loader, starts the one of the disk.
var bootLoaders = []string{"EFI/BOOT/BOOTX64.EFI", "EFI/systemd/systemd-bootx64.efi"}

// startable reads every byte that the installed version needs to start, since it is the way back.
func (m *media) startable(s *state) error {
	const lost = ", so there would be no way back"

	m.kept = m.bootFiles(m.boot, s.version)

	image := s.entry(s.version).file
	if undamaged(filepath.Join(m.esp, image)) != nil || m.kept["EFI/Linux/"+image] == "" {
		return fail(kindState, "the boot image of the installed version %s is damaged"+lost+
			". If the machine still starts from its disk, update it through Arca instead, which writes a new one", s.version)
	}

	loaders := 0

	for _, name := range bootLoaders {
		loader := filepath.Join(m.boot, name)

		_, err := os.Stat(loader)
		if errors.Is(err, os.ErrNotExist) {
			continue
		}

		if undamaged(loader) != nil || m.kept[name] == "" {
			return fail(kindState, "the boot loader %s on the disk is damaged"+lost, name)
		}

		loaders++
	}

	if loaders == 0 {
		return fail(kindState, "the disk has no boot loader"+lost)
	}

	err := m.intact(s.running)
	if err != nil {
		return fail(kindState, "the installed version %s is damaged"+lost, s.version)
	}

	if !m.broken {
		return nil
	}

	memory := filepath.Join(m.run, "copy")

	err = m.attach("tmpfs", "tmpfs", memory, true)
	if err != nil {
		return err
	}

	err = errors.Join(m.rehearse(context.Background(), filepath.Join(memory, "esp"), s.version), m.detach(memory))
	if err == nil {
		m.sayf("The boot partition is damaged. On a copy in memory the repair kept every file that starts this machine.")
	}

	return err
}

// undamaged proves that a boot file is as it was signed. The certificate comes from the file itself, so this finds damage
// and not a forger: whom to trust is up to the firmware and the TPM.
func undamaged(path string) error {
	file, err := os.Open(path)
	if err != nil {
		return err
	}

	defer func() { _ = file.Close() }()

	image, err := util.ParseAuthenticode(file)
	if err != nil {
		return err
	}

	signatures, err := image.Signatures()
	if err != nil {
		return err
	}

	for _, signed := range signatures {
		content, err := authenticode.ParseAuthenticode(signed.Certificate)
		if err != nil {
			return err
		}

		for _, cert := range content.Pkcs.Certs {
			ok, err := util.VerifyAuthenticode(image, cert)
			if err == nil && ok {
				return nil
			}
		}
	}

	return fmt.Errorf("no signature of %s fits its content", filepath.Base(path))
}

// intact compares every block of a slot with the root hash in its partition IDs.
func (m *media) intact(s slot) error {
	hash := strings.ReplaceAll(s.data.UUID+s.verity.UUID, "-", "")

	_, err := hex.DecodeString(hash)
	if err != nil {
		return err
	}

	return command(m.veritysetup, "verify", s.data.Node, s.verity.Node, hash).Run()
}

// reopen mounts the boot partition anew.
func (m *media) reopen(write bool) error {
	if slices.Contains(m.mounted, m.boot) {
		err := m.detach(m.boot)
		if err != nil {
			return err
		}
	}

	return m.attach("vfat", m.node, m.boot, write)
}
