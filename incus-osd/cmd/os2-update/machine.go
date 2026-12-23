package main

import (
	"context"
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
	boot      string
	esp       string
	loader    string
	efivars   string
	staging   string
	records   string
	lock      string
	held      *os.File
	sfdisk    string
	sysupdate string
	// definitions tells the writer about a disk that is not the one the system runs from.
	definitions string
	systemctl   string
	ip          string
	nft         string
	link        []string
	log         string
	health      string
	// trouble says what is wrong with the boot partition since the start of the machine.
	trouble string
	free    func(path string) (int64, error)
	flush   func(path string) error
	sync    func(node string) error
	forget  func(file *os.File, start int64, size int64)
	started func() time.Time
	knock   func(address string)
	place   func(path string) int
	// ready runs between the last check of a release and the first write.
	ready func(image string) error
	// How long a gateway may take to answer before a restart, how long a version on trial may take, and between two looks.
	patience time.Duration
	limit    time.Duration
	pause    time.Duration
}

// tries is how often a version may fail before systemd-boot returns to the other one.
const tries = 3

func installed() *machine {
	return &machine{
		image:     "/usr/lib/arca-os2",
		osRelease: "/usr/lib/os-release",
		cmdline:   "/proc/cmdline",
		disk:      "/run/arca-os2/disk",
		boot:      "/boot",
		esp:       "/boot/EFI/Linux",
		loader:    "/boot/loader/loader.conf",
		efivars:   "/sys/firmware/efi/efivars",
		staging:   "/var/lib/arca-os2/update",
		records:   "/var/lib/arca-os2",
		lock:      "/run/arca-os2/os-update.lock",
		sfdisk:    "/usr/sbin/sfdisk",
		sysupdate: "/usr/lib/systemd/systemd-sysupdate",
		systemctl: "/usr/bin/systemctl",
		ip:        "/usr/bin/ip",
		nft:       "/usr/sbin/nft",
		// Arca's own state is read as Arca's own user.
		link:     []string{"/usr/sbin/runuser", "-u", "arca", "--", "/usr/local/bin/arca", "link", "peers", "--config", "/etc/arca/node.json"},
		health:   "/usr/lib/arca-os2/boot-ok",
		log:      "/dev/kmsg",
		trouble:  "/run/arca-os2/boot-trouble",
		free:     freeSpace,
		flush:    syncVolume,
		sync:     syncDevice,
		forget:   dropCache,
		started:  bootTime,
		knock:    knock,
		place:    place,
		patience: 10 * time.Second,
		limit:    3 * time.Minute,
		pause:    2 * time.Second,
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

// entry is a boot image on the ESP. systemd-boot keeps the tries left and done in the file name:
// +0-0 is staged and waits for the owner's restart, +3-0 may start, +0-3 used up its tries, and +0 was set aside.
type entry struct {
	file    string
	version string
	counted bool
	fresh   bool
	left    int
	done    int
}

func (e entry) failed() bool {
	return e.counted && e.left == 0 && e.done > 0
}

type state struct {
	disk     string
	table    []partition
	version  string
	running  slot
	inactive slot
	entries  []entry
	trouble  string
}

var (
	// writingPattern is the name under which systemd-sysupdate writes a boot image, and the name that it gets when it is whole.
	writingPattern = regexp.MustCompile(`^\.#sysupdate(ArcaOS_([0-9]{12})\+0-0\.efi)[0-9a-f]{16}$`)
	entryPattern   = regexp.MustCompile(`^ArcaOS_([0-9]{12})(?:\+([0-9]{1,3})(?:-([0-9]{1,3}))?)?\.efi$`)
	labelPattern   = regexp.MustCompile(`^ArcaOS_([0-9]{12})$`)
	loaderDefault  = regexp.MustCompile(`(?m)^[ \t]*default[ \t=].*\n?`)
	rootHash       = regexp.MustCompile(`(?:^|\s)usrhash=([0-9a-fA-F]{64})(?:\s|$)`)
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

// table reads the partition table from the disk itself, since udev's copy can be older than the last label change.
func (m *machine) table(disk string) ([]partition, error) {
	out, err := command(m.sfdisk, "--json", disk).Output()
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

	trouble, _ := os.ReadFile(m.trouble)
	s.trouble = string(trouble)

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

	return versionIn(string(release))
}

func versionIn(release string) string {
	for line := range strings.Lines(release) {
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
		// not count here either.
		if info.Size() == 0 {
			continue
		}

		e := entry{file: file.Name(), version: match[1], counted: match[2] != ""}
		if e.counted {
			e.left, _ = strconv.Atoi(match[2])
			e.done, _ = strconv.Atoi("0" + match[3])
			e.fresh = match[3] != "" && e.done == 0
		}

		entries = append(entries, e)
	}

	return entries, nil
}

// entry returns the boot image of version. A power cut can leave it under two names, and then the confirmed one counts, or
// the one with the most tries.
func (s *state) entry(version string) *entry {
	var found *entry

	for i, e := range s.entries {
		if e.version == version && (found == nil || (found.counted && (!e.counted || e.left > found.left))) {
			found = &s.entries[i]
		}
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

// pending is the newer version whose boot image waits or may start.
func (s *state) pending() string {
	e := s.spare()
	if e == nil || e.version < s.version || (e.counted && e.left == 0 && !e.fresh) {
		return ""
	}

	return e.version
}

// previous is the older version a rollback can return to. It gets new tries even if an earlier rollback to it failed.
func (s *state) previous() string {
	e := s.spare()
	if e == nil || e.version > s.version {
		return ""
	}

	return e.version
}

// trying says whether the running version still has to prove itself. A version that systemd-boot fell back to does not:
// its boot image can carry a counter as well, but the restart that the owner approved named the other version.
func (s *state) trying(h *history) bool {
	current := s.entry(s.version)
	if current == nil || !current.counted {
		return false
	}

	// Without the record, three tries in all tell a trial from a version that was set aside with none.
	if h.Trial == nil {
		return s.previous() != "" && current.left+current.done == tries
	}

	return h.Trial.Version == s.version
}

type report struct {
	Schema        int       `json:"schema"`
	Version       string    `json:"version"`
	Origin        string    `json:"origin"`
	Keys          [][]byte  `json:"keys"`
	Trying        bool      `json:"trying"`
	TriesDone     int       `json:"tries_done"`
	Pending       string    `json:"pending,omitempty"`
	PendingDigest string    `json:"pending_digest,omitempty"`
	Previous      string    `json:"previous,omitempty"`
	Confirmed     string    `json:"confirmed,omitempty"`
	Failed        []attempt `json:"failed"`
	// Returned is the older version of a rollback that failed.
	Returned string `json:"returned,omitempty"`
	// Blocked says why no version can be staged now, and what to do.
	Blocked string `json:"blocked,omitempty"`
	Busy    bool   `json:"busy"`
}

func (m *machine) report(s *state) report {
	h := m.history(s)
	h.learn(s)
	h.forget(func(version string) bool { return version <= s.version || version == s.pending() })

	keys, _ := m.keys(h)
	r := report{
		Schema: 1, Version: s.version, Origin: m.origin(), Keys: keys, Trying: s.trying(h), Pending: h.waiting(s),
		Previous: s.previous(), Confirmed: h.Confirmed, Failed: append([]attempt{}, h.Failed...), Busy: m.busy(),
	}

	if r.Pending != "" {
		r.PendingDigest = h.Staged.Digest
	}

	current := s.entry(s.version)
	if current != nil {
		r.TriesDone = current.done
	}

	err := s.settled()
	if err != nil {
		r.Blocked = err.Error()
	}

	spare := s.spare()
	if spare != nil && spare.version < s.version && spare.failed() {
		r.Returned = spare.version
	}

	return r
}
