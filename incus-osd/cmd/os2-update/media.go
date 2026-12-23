package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/netip"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// The boot loader puts the settings beside the boot image of the medium here, which happens on no installed disk.
const mediaSettings = "/.extra/credentials/arca-upgrade.cred"

// media upgrades an installed disk from a USB stick, a CD or a network start, in the initrd of a signed boot image. It
// writes with the code that a running machine uses, and only to the slot that is not in use and to the ESP.
type media struct {
	machine
	bootVolume

	settingsFile string
	sys          string
	dev          string
	transfers    string
	networks     string
	veritysetup  string
	udevadm      string
	screen       io.Writer
	answers      chan string
	// volumes lists the devices that can hold the release, less those of a disk. openMedium opens the release on them.
	volumes    func(disk string) []string
	openMedium func(version string, offset int64) (io.ReadCloser, error)
	// How long the list of disks must stay the same, how long to look for a disk or a server, and the time to stop.
	settleFor time.Duration
	giveUp    time.Duration
	countdown time.Duration

	// told is what the screen has shown, and faults what the installed version lacks already.
	told   bytes.Buffer
	faults []string
	// again is set when the disk already had this version, so a restart could lead back here for ever.
	again bool
}

func installedMedia() *media {
	m := &media{
		machine: *installed(), bootVolume: bootVolume{fsck: "/usr/sbin/fsck.fat", run: "/run/arca-os2/media", readCopy: readFAT, mount: mountVolume, unmount: unmountVolume},
		settingsFile: mediaSettings, sys: "/sys", dev: "/dev", transfers: "/usr/lib/sysupdate.d", networks: "/run/systemd/network",
		veritysetup: "/usr/sbin/veritysetup", udevadm: "/usr/bin/udevadm",
		screen: screens{"/dev/console", "/dev/tty0"}, answers: make(chan string),
		settleFor: 10 * time.Second, giveUp: 3 * time.Minute, countdown: 10 * time.Second,
	}
	m.volumes, m.openMedium = m.removable, m.fromMedium

	return m
}

// screens writes to every console of the machine. One that is missing must not stop an upgrade.
type screens []string

func (s screens) Write(text []byte) (int, error) {
	for _, path := range s {
		console, err := os.OpenFile(path, os.O_WRONLY, 0)
		if err == nil {
			_, _ = console.Write(text)
			_ = console.Close()
		}
	}

	return len(text), nil
}

func (m *media) sayf(format string, args ...any) {
	_, _ = fmt.Fprintf(io.MultiWriter(m.screen, &m.told), format+"\n", args...)
}

// quiet keeps the screen for this program. Kernel, audit and unit messages would push the result away.
func quiet() {
	const hideUnits = unix.Signal(34 + 21) // SIGRTMIN+21, see systemd(1).

	_ = os.WriteFile("/proc/sys/kernel/printk", []byte("1"), 0)
	_ = unix.Kill(1, hideUnits)
}

// report leaves what the screen shows on the boot partition too, for an owner who was not there to see it.
func (m *media) report() {
	if m.node == "" || m.broken {
		return
	}

	err := m.reopen(true)
	if err == nil {
		err = m.replace(filepath.Join(m.boot, "arca-upgrade.txt"), m.told.Bytes())
	}

	err = errors.Join(err, m.close())
	if err == nil {
		m.sayf("This text is also in arca-upgrade.txt on the boot partition.")
	}
}

// start runs once per start of the medium and always ends in a restart, since nobody may be there to press a key.
func (m *media) start() int {
	_, err := os.Stat("/etc/initrd-release")
	if err != nil {
		_, _ = fmt.Fprintln(os.Stderr, "os-update media runs only on rescue media")

		return 1
	}

	for _, console := range []string{"/dev/console", "/dev/tty0"} {
		go listen(console, m.answers)
	}

	quiet()
	m.sayf("\nARCA OS 2 UPGRADE\nNothing on the disks changes before all checks have passed.\n")

	action, wait := m.finish(m.upgrade())
	m.report()
	m.eject()
	m.sayf("Remove the medium. The machine does a %s in %s.", action, wait)
	time.Sleep(wait)

	err = command(m.systemctl, "--no-block", action).Run()
	if err != nil {
		_ = command(m.systemctl, "--force", "--force", action).Run()
	}

	return 0
}

// finish says how the start of the medium ended, and what the machine does after which time.
func (m *media) finish(err error) (string, time.Duration) {
	action, wait := "reboot", 30*time.Second

	want, unread := m.readSettings()
	if unread == nil && want.powerOff {
		action = "poweroff"
	}

	if err != nil {
		m.sayf("\nSTOPPED: %v.", err)

		// Time to read or to take a picture of the screen.
		wait = 2 * time.Minute
	}

	if m.again {
		action = "poweroff"

		m.sayf("The machine would start from this medium again and again, so it switches off. Remove the medium and switch it on.")
	}

	return action, wait
}

func listen(path string, answers chan<- string) {
	console, err := os.Open(path)
	if err != nil {
		return
	}

	lines := bufio.NewScanner(console)
	for lines.Scan() {
		answers <- strings.TrimSpace(lines.Text())
	}
}

type mediaRequest struct {
	request

	start    string
	disk     string
	network  bool
	powerOff bool
	testKeys bool
	release  string
	address  string
	gateway  string
	card     string
}

var (
	diskPattern    = regexp.MustCompile(`^/dev/disk/by-(?:id|path)/[A-Za-z0-9][A-Za-z0-9:._+-]*$`)
	addressPattern = regexp.MustCompile(`^http://(?:[0-9.]+|\[[0-9a-f:]+\])(?::[0-9]+)?/[A-Za-z0-9._/+-]+$`)
	cardPattern    = regexp.MustCompile(`^[0-9a-f]{2}(?::[0-9a-f]{2}){5}$`)
)

// readSettings accepts only settings it knows, so a typing error never turns into a default.
func (m *media) readSettings() (mediaRequest, error) {
	want := mediaRequest{start: "ask", network: true}

	data, err := os.ReadFile(m.settingsFile)
	if err != nil {
		return want, fail(kindInput, "this medium has no settings")
	}

	choice := func(value string, choices ...string) bool {
		return slices.Contains(choices, value)
	}
	seen := map[string]bool{}

	for number, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}

		key, value, _ := strings.Cut(line, "=")
		ok := !seen[key]
		seen[key] = true

		switch key {
		case "version":
			want.version, ok = value, ok && versionPattern.MatchString(value)
		case "channel":
			want.channel, ok = value, ok && channelPattern.MatchString(value)
		case "digest":
			want.digest, ok = value, ok && digestPattern.MatchString(value)
		case "start":
			want.start, ok = value, ok && choice(value, "ask", "auto", "check")
		case "disk":
			want.disk, ok = value, ok && diskPattern.MatchString(value)
		case "retry":
			want.retry, ok = value == "yes", ok && choice(value, "yes", "no")
		case "network":
			want.network, ok = value == "yes", ok && choice(value, "yes", "no")
		case "finish":
			want.powerOff, ok = value == "poweroff", ok && choice(value, "reboot", "poweroff")
		case "testkeys":
			want.testKeys, ok = value == "yes", ok && choice(value, "yes", "no")
		case "release":
			want.release, ok = value, ok && addressPattern.MatchString(value)
		case "address":
			_, err = netip.ParsePrefix(value)
			want.address, ok = value, ok && err == nil
		case "gateway":
			_, err = netip.ParseAddr(value)
			want.gateway, ok = value, ok && err == nil
		case "card":
			want.card, ok = strings.ToLower(value), ok && cardPattern.MatchString(strings.ToLower(value))
		default:
			ok = false
		}

		if !ok {
			return want, fail(kindInput, "line %d of the settings of this medium is not valid: %.80q", number+1, line)
		}
	}

	if want.version == "" || want.channel == "" || want.digest == "" {
		return want, fail(kindInput, "the settings of this medium need version, channel and digest")
	}

	if (want.address != "") != (want.gateway != "") || (want.address != "" && want.card == "") {
		return want, fail(kindInput, "the settings of this medium need address, gateway and card together")
	}

	return want, nil
}

// upgrade does everything that can be refused before the first write. The error says in one sentence what to do.
func (m *media) upgrade() (err error) {
	want, err := m.readSettings()
	if err != nil {
		return err
	}

	if m.imageFile("ca-mode") != "prod" {
		if !want.testKeys {
			return fail(kindInput, "this release is signed with test keys, which anybody may have: for a test machine make the media with testkeys=yes")
		}

		m.sayf("THIS RELEASE IS SIGNED WITH TEST KEYS. It does not belong on a machine that matters.")
	}

	defer func() {
		closed := m.close()
		if err == nil {
			err = closed
		}
	}()

	for _, dir := range []string{m.run, filepath.Join(m.run, "records")} {
		err = os.MkdirAll(dir, 0o700)
		if err != nil {
			return err
		}
	}

	m.lock = filepath.Join(m.run, "lock")

	unlock, err := m.acquire()
	if err != nil {
		return err
	}

	defer unlock()

	disk, err := m.findDisk(want.disk)
	if err != nil {
		return err
	}

	s, err := m.open(disk)
	if err != nil {
		return err
	}

	spare := s.spare()
	if s.version == want.version || spare != nil && spare.version == want.version && spare.left > 0 {
		m.sayf("Version %s is already installed on %s. Nothing was changed.", want.version, disk)
		m.again = want.start != "check"

		return nil
	}

	err = m.inspect(s)
	if err != nil {
		return err
	}

	m.show(s, want)

	h := m.history(s)
	h.learn(s)

	last := h.failure(want.version)
	if last != nil {
		m.sayf("Version %s was tried on this machine before and did not stay: %s.", want.version, last.Reason)
	}

	want.retry = want.retry && last != nil

	err = s.accepts(want.request, h)
	if err != nil {
		return err
	}

	err = m.agree(want.start)
	if err != nil || want.start == "check" {
		return err
	}

	err = m.receive(want, func(image string) error { return m.fits(s, want, image) })
	if err != nil {
		return err
	}

	return m.arm(s, want)
}

// agree waits for the owner, or for the time in which an owner can still switch the machine off.
func (m *media) agree(start string) error {
	switch start {
	case "check":
		m.sayf("Only a check was asked for. Nothing was changed.")
	case "auto":
		m.sayf("The upgrade starts in %s. Switch the machine off to stop it.", m.countdown)
		time.Sleep(m.countdown)
	default:
		m.sayf("Type UPGRADE and press Enter to go on. Anything else leaves the disk as it is.")

		if <-m.answers != "UPGRADE" {
			return fail(kindInput, "the upgrade was not confirmed and nothing was changed")
		}
	}

	return nil
}

func (m *media) show(s *state, want mediaRequest) {
	other := "is empty"
	if s.inactive.version != "" {
		other = "holds version " + s.inactive.version
	}

	m.sayf("Found on %s", m.describe(s.disk))
	m.sayf("  version %s in partitions %d to %d, which this machine starts today", s.version, s.running.data.number, s.running.data.number+2)
	m.sayf("  the other place for a version, partitions %d to %d, %s", s.inactive.data.number, s.inactive.data.number+2, other)
	m.sayf("Kept as they are")
	m.sayf("  version %s, which starts again if the new one does not work", s.version)

	for _, p := range s.table[7:] {
		m.sayf("  partition %d, %s, %d GiB", p.number, p.Name, p.bytes()>>30)
	}

	m.sayf("Written")
	m.sayf("  version %s to partitions %d to %d, and its boot image to the boot partition", want.version, s.inactive.data.number, s.inactive.data.number+2)

	for _, card := range m.cards() {
		m.sayf("Network card %s", card)
	}
}

// fits compares the checked release with this machine, and then opens the boot partition for writing.
func (m *media) fits(before *state, want mediaRequest, image string) error {
	release, err := readImage(image)
	if err != nil || release.version != want.version {
		return fail(kindMetadata, "the boot image of the release cannot be read")
	}

	parts, err := filepath.Glob(filepath.Join(m.staging, "ArcaOS_"+want.version+".usr-x86-64*.raw"))
	if err != nil {
		return err
	}

	ids := map[string]string{}

	for _, part := range parts {
		fields := strings.Split(filepath.Base(part), ".")
		if len(fields) == 4 {
			ids[fields[1]] = fields[2]
		}
	}

	if release.hash == "" || release.hash != ids["usr-x86-64"]+ids["usr-x86-64-verity"] {
		return fail(kindMetadata, "the boot image of the release belongs to another /usr")
	}

	repair := m.broken
	if repair {
		m.sayf("Repairing the boot partition.")

		err = m.detach(m.boot)
		if err != nil {
			return err
		}

		err = m.repair()
		if err != nil {
			return err
		}
	}

	err = m.reopen(true)
	if err != nil {
		return err
	}

	if !m.unchanged(m.boot, before.version) {
		return fail(kindState, "the boot files of the installed version %s are not what they were during the checks", before.version)
	}

	if repair {
		err = m.untwin(before.twins())
		if err != nil {
			return err
		}
	}

	now, err := m.read()
	if err != nil {
		return err
	}

	if repair {
		// The repair leaves one name for each image, and drops what nobody can read.
		before.entries = slices.DeleteFunc(before.entries, func(e entry) bool { return !slices.Contains(now.entries, e) })
	}

	if !reflect.DeepEqual(now, before) {
		return fail(kindState, "the disk changed during the checks: start the medium again")
	}

	m.sayf("The release is complete and fits this machine. Writing it to partitions %d to %d.", before.inactive.data.number, before.inactive.data.number+2)

	return nil
}

// arm reads the new slot back, tells the new version what to prove, and lets it start.
func (m *media) arm(before *state, want mediaRequest) error {
	after, err := m.read()
	if err != nil {
		return err
	}

	err = m.intact(after.inactive)
	if err != nil {
		_ = m.dropBootImages(before)

		return fail(kindInternal, "the new version reads back wrong from the disk and will not start; the installed one stays")
	}

	probes := []probe{}
	if want.network {
		probes = append(probes, probe{Kind: "network"})
	}

	record, err := json.Marshal(trial{attempt: attempt{Version: want.version, Digest: want.digest}, Probes: probes, Faults: m.faults})
	if err != nil {
		return err
	}

	// The new version reads there what it has to prove, since the media cannot reach the history on the root volume.
	err = m.replace(m.outsideFile(), record)
	if err != nil {
		return err
	}

	err = m.settle(after, want.version, fmt.Sprintf("ArcaOS_%s+%d-0.efi", want.version, tries))
	if err != nil {
		return err
	}

	// Read from the disk, not from memory.
	err = m.reopen(false)
	if err != nil {
		return err
	}

	if !m.unchanged(m.boot, before.version) {
		return fail(kindInternal, "version %s is written and starts next, but the boot files of version %s were damaged on the way: there may be no way back", want.version, before.version)
	}

	m.sayf("\nDONE. Version %s starts next. If it does not work after %d starts, version %s starts again.", want.version, tries, before.version)

	return nil
}

// receive stages the release from the medium or from the server that the settings name.
func (m *media) receive(want mediaRequest, fits func(image string) error) error {
	staging := filepath.Join(m.run, "staging")

	err := m.attach("tmpfs", "tmpfs", staging, true)
	if err != nil {
		return err
	}

	m.staging = staging
	in := &source{giveUp: m.giveUp, pause: m.pause, say: m.sayf}

	in.open = func(offset int64) (io.ReadCloser, error) { return m.openMedium(want.version, offset) }
	if want.release != "" {
		in.open = func(offset int64) (io.ReadCloser, error) { return fetch(want.release, offset) }

		m.sayf("Reading the release from %s.", want.release)

		err = m.connect(want)
		if err != nil {
			return err
		}
	}

	// Everything is in memory before the first write, so the medium may go away from then on.
	m.ready = func(image string) error {
		_ = in.Close()

		return fits(image)
	}

	err = m.stage(want.request, in)
	_ = in.Close()

	if in.failed != nil {
		return in.failed
	}

	return err
}

// definitions points the writer at a disk that is not the one the system runs from.
func (m *media) writeDefinitions(disk string, version string) error {
	files, err := filepath.Glob(filepath.Join(m.transfers, "*.transfer"))
	if err != nil {
		return err
	}

	m.definitions = filepath.Join(m.run, "transfers")

	err = os.MkdirAll(m.definitions, 0o700)
	if err != nil {
		return err
	}

	for _, file := range files {
		data, err := os.ReadFile(file)
		if err != nil {
			return err
		}

		for from, to := range map[string]string{
			"ProtectVersion=%A":             "ProtectVersion=" + version,
			"Path=/var/lib/arca-os2/update": "Path=" + filepath.Join(m.run, "staging"),
			"Path=auto":                     "Path=" + disk,
			"Path=/EFI/Linux":               "Path=" + m.esp,
		} {
			data = bytes.ReplaceAll(data, []byte("\n"+from+"\n"), []byte("\n"+to+"\n"))
		}

		data = bytes.ReplaceAll(data, []byte("\nPathRelativeTo=boot\n"), []byte("\n"))

		err = os.WriteFile(filepath.Join(m.definitions, filepath.Base(file)), data, 0o600)
		if err != nil {
			return err
		}
	}

	return nil
}
