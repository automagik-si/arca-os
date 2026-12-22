package main

import (
	"bytes"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"os/exec"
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

	m.damage, err = m.examine(table[0].Node)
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

// inspect proves that the installed version works on this machine and that the profile of this medium is the same. It
// returns the volumes that the TPM unlocks.
func (m *media) inspect(s *state) ([]partition, error) {
	modes := map[string]string{}

	for _, name := range []string{"security-mode", "secure-boot-mode"} {
		out, err := command(filepath.Join(m.image, name)).Output()
		modes[name] = strings.TrimSpace(string(out))

		if err != nil {
			return nil, fail(kindState, "the TPM or Secure Boot of this machine is not what this release needs")
		}
	}

	usr := filepath.Join(m.run, "usr")

	err := m.attach("erofs", s.running.data.Node, usr, false)
	if err != nil {
		return nil, fail(kindState, "the installed version %s cannot be read", s.version)
	}

	if versionIn(m.read1(filepath.Join(usr, "lib/os-release"))) != s.version {
		return nil, fail(kindState, "the boot image of version %s belongs to another version", s.version)
	}

	for file, missing := range map[string]string{"encryption-profile": "tpm2", "secure-boot-profile": "required"} {
		installed := m.read1(filepath.Join(usr, "lib/arca-os2", file))
		if installed == "" {
			installed = missing
		}

		if installed != m.imageFile(file) {
			return nil, fail(kindState, "the installed version has the profile %q and this medium %q: use the medium for that profile", installed, m.imageFile(file))
		}
	}

	err = m.detach(usr)
	if err != nil {
		return nil, err
	}

	_, tpm, _ := strings.Cut(modes["security-mode"], " ")
	sealed := []partition{}

	for _, p := range s.table[7:10] {
		tokens, encrypted := m.luksTokens(s.disk, p)

		switch {
		case encrypted && tpm != "true":
			return nil, fail(kindState, "%s is locked with a TPM that this machine does not have", p.Name)
		case !encrypted && tpm == "true":
			return nil, fail(kindState, "%s is not encrypted although this machine has a TPM, which no version starts with", p.Name)
		case encrypted && len(tokens) == 0:
			return nil, fail(kindState, "%s has no key in the TPM", p.Name)
		case encrypted:
			sealed = append(sealed, p)
		default:
		}
	}

	if len(sealed) > 0 {
		image, err := readImage(filepath.Join(m.esp, s.entry(s.version).file))
		if err != nil {
			return nil, err
		}

		for _, p := range sealed {
			err = m.unlocks(s.disk, p, image.policyKey)
			if err != nil {
				return nil, fail(kindState, "the installed version itself cannot unlock %s", p.Name)
			}
		}
	}

	m.sayf("Checking the installed version, which must be able to start again.")

	err = m.startable(s)
	if err != nil {
		return nil, err
	}

	return sealed, nil
}

// bootLoaders are the places from which firmware, or another boot loader, starts the one of the disk.
var bootLoaders = []string{"EFI/BOOT/BOOTX64.EFI", "EFI/systemd/systemd-bootx64.efi"}

// startable reads every byte that the installed version needs to start, since it is the way back.
func (m *media) startable(s *state) error {
	const lost = ", so there would be no way back"

	image := filepath.Join(m.esp, s.entry(s.version).file)

	err := undamaged(image)
	if err != nil {
		return fail(kindState, "the boot image of the installed version %s is damaged"+lost, s.version)
	}

	m.kept, err = digestOf(image)
	if err != nil {
		return err
	}

	needed := []string{"/EFI/Linux/" + filepath.Base(image)}

	for _, name := range bootLoaders {
		loader := filepath.Join(m.boot, name)

		_, err = os.Stat(loader)
		if errors.Is(err, os.ErrNotExist) {
			continue
		}

		err = undamaged(loader)
		if err != nil {
			return fail(kindState, "the boot loader %s on the disk is damaged"+lost, name)
		}

		needed = append(needed, "/"+name)
	}

	if len(needed) == 1 {
		return fail(kindState, "the disk has no boot loader"+lost)
	}

	if m.repairTouches(needed) {
		return fail(kindState, "the boot partition is damaged where it holds the installed version %s, and a repair could cost the way back", s.version)
	}

	err = m.intact(s.running)
	if err != nil {
		return fail(kindState, "the installed version %s is damaged"+lost, s.version)
	}

	return nil
}

// broken lists the files and folders, in lower case, that a repair of the boot partition would change. fsck.fat starts the
// line of each with its path, and joins two that share a block with "and".
func (m *media) broken() []string {
	names := []string{}

	for line := range strings.Lines(m.damage) {
		name := strings.TrimSpace(line)
		if strings.HasPrefix(name, "/") {
			names = append(names, strings.TrimSuffix(strings.ToLower(strings.TrimSpace(strings.TrimSuffix(name, " and"))), "/"))
		}
	}

	return names
}

// repairTouches says whether a repair would change one of these files or a folder that leads to it.
func (m *media) repairTouches(files []string) bool {
	return slices.ContainsFunc(m.broken(), func(name string) bool {
		return slices.ContainsFunc(files, func(file string) bool { return strings.HasPrefix(strings.ToLower(file)+"/", name+"/") })
	})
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

// unchanged says whether the boot image of the installed version is byte for byte what it was before the first write.
func (m *media) unchanged(s *state) bool {
	now, err := digestOf(filepath.Join(m.esp, "ArcaOS_"+s.version+".efi"))

	return err == nil && now == m.kept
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

// examine returns what fsck.fat finds on the boot partition, without changing it. Nothing is an intact one.
func (m *media) examine(node string) (string, error) {
	out, err := command(m.fsck, "-n", node).Output()

	var exit *exec.ExitError
	if errors.As(err, &exit) && exit.ExitCode() == 1 {
		return string(out), nil
	}

	if err != nil {
		return "", fail(kindState, "the boot partition cannot be checked")
	}

	return "", nil
}

// repair mends what examine found. An image before this one never does it, so a power cut would lock the media out.
func (m *media) repair() error {
	if m.damage == "" {
		return nil
	}

	err := m.detach(m.boot)
	if err != nil {
		return err
	}

	m.sayf("Repairing the boot partition, which was not closed properly.")

	var exit *exec.ExitError

	err = command(m.fsck, "-a", m.node).Run()
	if err != nil && (!errors.As(err, &exit) || exit.ExitCode() != 1) {
		return fail(kindState, "the boot partition cannot be repaired")
	}

	m.damage = ""

	return nil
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

func (m *media) attach(kind string, source string, target string, write bool) error {
	err := os.MkdirAll(target, 0o700)
	if err != nil {
		return err
	}

	err = m.mount(kind, source, target, write)
	if err != nil {
		return fmt.Errorf("cannot open %s: %w", source, err)
	}

	m.mounted = append(m.mounted, target)

	return nil
}

func (m *media) detach(target string) error {
	m.mounted = slices.DeleteFunc(m.mounted, func(t string) bool { return t == target })

	err := m.unmount(target)
	if err != nil {
		return fmt.Errorf("cannot close %s: %w", target, err)
	}

	return nil
}

func (m *media) close() error {
	var failed error

	for _, target := range slices.Clone(m.mounted) {
		err := m.detach(target)
		if err != nil {
			failed = err
		}
	}

	return failed
}

func mountVolume(kind string, source string, target string, write bool) error {
	options := "ro,nosuid,nodev,noexec"
	if write {
		options = "rw,nosuid,nodev,noexec"
	}

	if kind == "tmpfs" {
		options += ",mode=0700,size=80%"
	}

	out, err := command("mount", "-t", kind, "-o", options, source, target).CombinedOutput()
	if err != nil {
		return fmt.Errorf("%w: %s", err, bytes.TrimSpace(out))
	}

	return nil
}

func unmountVolume(target string) error {
	return command("umount", target).Run()
}
