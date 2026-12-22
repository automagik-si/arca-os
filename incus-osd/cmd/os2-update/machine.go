package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// machine says where the helper finds the image, the boot disk and its own storage.
type machine struct {
	image     string
	osRelease string
	cmdline   string
	disk      string
	esp       string
	loader    string
	efivars   string
	staging   string
	lock      string
	free      func(path string) (int64, error)
	held      *os.File
	sysupdate string
	systemctl string
}

func installed() *machine {
	return &machine{
		image:     "/usr/lib/arca-os2",
		osRelease: "/usr/lib/os-release",
		cmdline:   "/proc/cmdline",
		disk:      "/run/arca-os2/disk",
		esp:       "/boot/EFI/Linux",
		loader:    "/boot/loader/loader.conf",
		efivars:   "/sys/firmware/efi/efivars",
		staging:   "/var/lib/arca-os2/update",
		lock:      "/run/arca-os2/os-update.lock",
		sysupdate: "/usr/lib/systemd/systemd-sysupdate",
		systemctl: "/usr/bin/systemctl",
		free:      freeSpace,
	}
}

type partition struct {
	Node  string `json:"node"`
	Start int64  `json:"start"`
	Size  int64  `json:"size"`
	Type  string `json:"type"`
	UUID  string `json:"uuid"`
	Name  string `json:"name"`

	number int
	sector int64
}

func (p partition) bytes() int64 {
	return p.Size * p.sector
}

// slot is one of the two places an image can live, with the version its three labels agree on.
type slot struct {
	data      partition
	verity    partition
	signature partition
	version   string
}

func (s slot) partitions() []partition {
	return []partition{s.data, s.verity, s.signature}
}

// entry is a boot image on the ESP. systemd-boot keeps the tries left and done in the file name.
type entry struct {
	file    string
	version string
	counted bool
	left    int
	done    int
}

type state struct {
	disk     string
	table    []partition
	version  string
	running  slot
	inactive slot
	entries  []entry
}

var (
	entryPattern  = regexp.MustCompile(`^ArcaOS_([0-9]{12})(?:\+([0-9]{1,3})(?:-([0-9]{1,3}))?)?\.efi$`)
	labelPattern  = regexp.MustCompile(`^ArcaOS_([0-9]{12})$`)
	loaderDefault = regexp.MustCompile(`(?m)^[ \t]*default[ \t=].*\n?`)
	rootHash      = regexp.MustCompile(`(?:^|\s)usrhash=([0-9a-fA-F]{64})(?:\s|$)`)
	// The GPT types of the x86-64 /usr, its verity tree and its signature.
	slotTypes    = []string{"8484680c-9521-48c6-9c11-b0720656f69e", "77ff5f63-e7b6-4633-acf4-1565b864c0e6", "e7bb33fb-06cf-4e81-8273-e543b413e2e2"}
	slotSuffixes = []string{"", "-verity", "-verity-sig"}
)

func command(name string, args ...string) *exec.Cmd {
	return exec.CommandContext(context.Background(), name, args...) //nolint:gosec
}

// tryLock takes the update lock if nobody holds it. The writer inherits the descriptor, so the lock outlives a helper
// that is killed while the writer still works.
func (m *machine) tryLock() (*os.File, error) {
	file, err := os.OpenFile(m.lock, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}

	err = unix.Flock(int(file.Fd()), unix.LOCK_EX|unix.LOCK_NB)
	if err != nil {
		_ = file.Close()

		return nil, fail(kindBusy, "another update is running")
	}

	return file, nil
}

func unlock(file *os.File) {
	_ = unix.Flock(int(file.Fd()), unix.LOCK_UN)
	_ = file.Close()
}

// acquire makes sure one update runs at a time. It tries for a second, since a status read holds the lock for a moment.
func (m *machine) acquire() (func(), error) {
	var err error

	for range 10 {
		m.held, err = m.tryLock()
		if err == nil {
			return func() { unlock(m.held) }, nil
		}

		time.Sleep(100 * time.Millisecond)
	}

	return nil, err
}

func (m *machine) busy() bool {
	file, err := m.tryLock()
	if err != nil {
		return true
	}

	unlock(file)

	return false
}

func (m *machine) imageFile(name string) string {
	data, err := os.ReadFile(filepath.Join(m.image, name))
	if err != nil {
		return ""
	}

	return strings.TrimSpace(string(data))
}

// origin is the signed name of the only update tree this image follows.
func (m *machine) origin() string {
	return "arca-os2/" + m.imageFile("encryption-profile") + "/" + m.imageFile("secure-boot-profile")
}

func (m *machine) key() ([]byte, error) {
	return os.ReadFile(filepath.Join(m.image, "update-ed25519.pub"))
}

// table reads the partition table from the disk itself, since udev's copy can be older than the last label change.
func (*machine) table(disk string) ([]partition, error) {
	out, err := command("sfdisk", "--json", disk).Output()
	if err != nil {
		return nil, fail(kindState, "cannot read the partition table of the boot disk")
	}

	var dump struct {
		Table struct {
			Label      string      `json:"label"`
			SectorSize int64       `json:"sectorsize"`
			Partitions []partition `json:"partitions"`
		} `json:"partitiontable"`
	}

	err = json.Unmarshal(out, &dump)
	if err != nil || dump.Table.Label != "gpt" || dump.Table.SectorSize <= 0 {
		return nil, fail(kindState, "the boot disk has no usable partition table")
	}

	for i, p := range dump.Table.Partitions {
		number, err := strconv.Atoi(strings.TrimPrefix(strings.TrimPrefix(p.Node, disk), "p"))
		if err != nil {
			return nil, fail(kindState, "the boot disk has a partition without a number")
		}

		p.number = number
		p.sector = dump.Table.SectorSize
		p.Type = strings.ToLower(p.Type)
		p.UUID = strings.ToLower(p.UUID)
		dump.Table.Partitions[i] = p
	}

	return dump.Table.Partitions, nil
}

// slotAt collects the three partitions that start at number and refuses any other layout.
func slotAt(table []partition, number int) (slot, error) {
	found := [3]partition{}

	for _, p := range table {
		index := p.number - number
		if index < 0 || index > 2 {
			continue
		}

		if p.Type != slotTypes[index] {
			return slot{}, fail(kindState, "partition %d is not the one this image provisioned", p.number)
		}

		found[index] = p
	}

	for index, p := range found {
		if p.number == 0 {
			return slot{}, fail(kindState, "partition %d is missing", number+index)
		}
	}

	s := slot{data: found[0], verity: found[1], signature: found[2]}

	match := labelPattern.FindStringSubmatch(s.data.Name)
	if match != nil && s.verity.Name == s.data.Name+slotSuffixes[1] && s.signature.Name == s.data.Name+slotSuffixes[2] {
		s.version = match[1]
	}

	return s, nil
}

// read finds the running slot by the root hash the kernel booted with, never by a label.
func (m *machine) read() (*state, error) {
	disk, err := os.ReadFile(m.disk)
	if err != nil {
		return nil, fail(kindState, "this machine did not record its boot disk")
	}

	s := &state{disk: strings.TrimSpace(string(disk)), version: m.imageVersion()}
	if s.version == "" {
		return nil, fail(kindState, "the running image has no version")
	}

	s.table, err = m.table(s.disk)
	if err != nil {
		return nil, err
	}

	first, err := slotAt(s.table, 2)
	if err != nil {
		return nil, err
	}

	second, err := slotAt(s.table, 5)
	if err != nil {
		return nil, err
	}

	cmdline, err := os.ReadFile(m.cmdline)
	if err != nil {
		return nil, err
	}

	match := rootHash.FindStringSubmatch(string(cmdline))
	if match == nil {
		return nil, fail(kindState, "the running system does not say which slot it uses")
	}

	hash := strings.ToLower(match[1])

	switch {
	case first.holds(hash) && !second.holds(hash):
		s.running, s.inactive = first, second
	case second.holds(hash) && !first.holds(hash):
		s.running, s.inactive = second, first
	default:
		return nil, fail(kindState, "cannot tell which slot is running")
	}

	s.entries, err = m.entries()
	if err != nil {
		return nil, err
	}

	return s, nil
}

// holds compares a root hash with the partition UUIDs, which are its two halves.
func (s slot) holds(hash string) bool {
	uuid := strings.ReplaceAll(s.data.UUID, "-", "") + strings.ReplaceAll(s.verity.UUID, "-", "")

	return uuid == hash
}

func (m *machine) imageVersion() string {
	release, err := os.ReadFile(m.osRelease)
	if err != nil {
		return ""
	}

	for line := range strings.Lines(string(release)) {
		value, ok := strings.CutPrefix(strings.TrimSpace(line), "IMAGE_VERSION=")
		value = strings.Trim(value, `"'`)

		if ok && versionPattern.MatchString(value) {
			return value
		}
	}

	return ""
}

func (m *machine) entries() ([]entry, error) {
	files, err := os.ReadDir(m.esp)
	if err != nil {
		return nil, fail(kindState, "cannot read the boot images")
	}

	entries := []entry{}

	for _, file := range files {
		match := entryPattern.FindStringSubmatch(file.Name())
		if match == nil {
			continue
		}

		info, err := file.Info()
		if err != nil {
			return nil, fail(kindState, "cannot read the boot images")
		}

		// A power cut while FAT renames an image leaves it empty under its new name. systemd-boot skips it, so it does
		// not count here either, and the next update removes it.
		if info.Size() == 0 {
			continue
		}

		e := entry{file: file.Name(), version: match[1], counted: match[2] != ""}
		if e.counted {
			e.left, _ = strconv.Atoi(match[2])
			e.done, _ = strconv.Atoi("0" + match[3])
		}

		entries = append(entries, e)
	}

	return entries, nil
}

// entry returns the boot image of version, but only when there is exactly one.
func (s *state) entry(version string) *entry {
	var found *entry

	for i := range s.entries {
		if s.entries[i].version != version {
			continue
		}

		if found != nil {
			return nil
		}

		found = &s.entries[i]
	}

	return found
}

// spare returns the inactive slot's boot image when slot and image belong together.
func (s *state) spare() *entry {
	if s.inactive.version == "" || s.inactive.version == s.version {
		return nil
	}

	return s.entry(s.inactive.version)
}

// pending is the staged version the next restart boots.
func (s *state) pending() string {
	e := s.spare()
	if e == nil || e.version < s.version || (e.counted && e.left == 0) {
		return ""
	}

	return e.version
}

// previous is the older version a rollback can return to.
func (s *state) previous() string {
	e := s.spare()
	if e == nil || e.version > s.version || (e.counted && e.left == 0) {
		return ""
	}

	return e.version
}

// failed is the version that used up its tries. An owner's rollback leaves no tries done, so it is not a failure.
func (s *state) failed() string {
	for _, e := range s.entries {
		if e.version != s.version && e.counted && e.left == 0 && e.done > 0 {
			return e.version
		}
	}

	return ""
}

type report struct {
	Schema    int    `json:"schema"`
	Version   string `json:"version"`
	Origin    string `json:"origin"`
	Key       string `json:"key"`
	Trying    bool   `json:"trying"`
	TriesDone int    `json:"tries_done"`
	Pending   string `json:"pending,omitempty"`
	Previous  string `json:"previous,omitempty"`
	Failed    string `json:"failed,omitempty"`
	Busy      bool   `json:"busy"`
}

func (m *machine) report(s *state) report {
	key, _ := m.key()
	current := s.entry(s.version)

	r := report{
		Schema: 1, Version: s.version, Origin: m.origin(), Key: base64.StdEncoding.EncodeToString(key),
		Pending: s.pending(), Previous: s.previous(), Failed: s.failed(), Busy: m.busy(),
	}

	if current != nil {
		r.Trying, r.TriesDone = current.counted, current.done
	}

	return r
}
