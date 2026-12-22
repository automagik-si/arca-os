package main

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"
)

// Room left on the root volume and the ESP after an update is stored.
const (
	rootReserve = 256 << 20
	espReserve  = 16 << 20
)

// stage checks the whole release on its own copy, and only then touches the disk.
func (m *machine) stage(version string, retry bool, in io.Reader) error {
	s, err := m.read()
	if err != nil {
		return err
	}

	err = s.accepts(version, retry)
	if err != nil {
		return err
	}

	key, err := m.key()
	if err != nil {
		return err
	}

	err = m.empty()
	if err != nil {
		return err
	}

	defer func() { _ = m.empty() }()

	artifacts, err := readRelease(in, key, m.origin(), version, s.inactive)
	if err != nil {
		return err
	}

	need := int64(0)
	for _, a := range artifacts {
		need += a.size
	}

	// Refuse before reading half a gigabyte; the same check runs again before every block that is stored.
	err = m.room(need)
	if err != nil {
		return err
	}

	for _, a := range artifacts {
		err = a.receive(in, m.staging, m.room)
		if err != nil {
			return err
		}
	}

	return m.write(s, version)
}

// room keeps the reserve of the root volume free, so an update never fills it.
func (m *machine) room(need int64) error {
	free, err := m.free(m.staging)
	if err != nil {
		return err
	}

	if free < need+rootReserve {
		return fail(kindSpace, "the root volume has %d MiB free and the update needs at least %d MiB", free>>20, (need+rootReserve)>>20)
	}

	return nil
}

// accepts allows only a version newer than the running one, and a failed one only when the owner asks for it again.
func (s *state) accepts(version string, retry bool) error {
	if version <= s.version {
		return fail(kindVersion, "version %s is not newer than the running %s", version, s.version)
	}

	if version == s.pending() {
		return fail(kindState, "version %s is already staged", version)
	}

	failed := s.failed() == version
	if failed && !retry {
		return fail(kindState, "version %s failed to boot on this machine", version)
	}

	if !failed && retry {
		return fail(kindState, "version %s did not fail on this machine", version)
	}

	// Until the running version is confirmed, the other slot is what the machine falls back to.
	current := s.entry(s.version)
	if current == nil {
		return fail(kindState, "the running version has no boot image of its own")
	}

	if current.counted {
		return fail(kindState, "the running version is not confirmed yet")
	}

	// Protects the running slot from a writer that finds its target by label.
	if s.running.version != s.version && s.running.data.Name != "usr-a" {
		return fail(kindState, "the running slot does not carry the running version")
	}

	return nil
}

// write empties the inactive slot, fills it and installs its boot image last. A boot image on the ESP therefore always
// has a complete slot, and the running slot and its boot image are never touched.
func (m *machine) write(s *state, version string) error {
	err := m.checkBootSpace(s, version)
	if err != nil {
		return err
	}

	err = m.clearLoaderDefault()
	if err != nil {
		return err
	}

	err = m.dropBootImages(s)
	if err != nil {
		return err
	}

	for index, p := range s.running.partitions() {
		err = relabel(s.disk, p, "ArcaOS_"+s.version+slotSuffixes[index])
		if err != nil {
			return err
		}
	}

	for _, p := range s.inactive.partitions() {
		err = relabel(s.disk, p, "_empty")
		if err != nil {
			return err
		}
	}

	// systemd-sysupdate writes the three partitions, then the boot image with three tries.
	writer := command(m.sysupdate, "update", version)
	writer.Stdout = os.Stderr
	writer.Stderr = os.Stderr
	writer.ExtraFiles = []*os.File{m.held}

	err = writer.Run()
	if err != nil {
		return fail(kindInternal, "systemd-sysupdate could not write the inactive slot: %v", err)
	}

	err = syncVolume(m.esp)
	if err != nil {
		return err
	}

	return m.verify(s, version)
}

// clearLoaderDefault repairs the loader.conf of older images. systemd-boot 257 never matches its default against a
// version on trial, so the staged version would not start.
func (m *machine) clearLoaderDefault() error {
	config, err := os.ReadFile(m.loader)
	if err != nil {
		return err
	}

	kept := loaderDefault.ReplaceAll(config, nil)
	if len(kept) == len(config) {
		return nil
	}

	partial := m.loader + ".new"

	err = os.WriteFile(partial, kept, 0o600)
	if err != nil {
		return err
	}

	// The new content must be on disk before it takes the name.
	err = syncVolume(m.esp)
	if err != nil {
		return err
	}

	err = os.Rename(partial, m.loader)
	if err != nil {
		return err
	}

	return syncVolume(m.esp)
}

// verify compares the disk with what it was: only the inactive slot may have changed.
func (m *machine) verify(before *state, version string) error {
	after, err := m.read()
	if err != nil {
		return err
	}

	if after.pending() != version || after.version != before.version {
		return fail(kindInternal, "the staged version is not ready to boot")
	}

	changed := before.inactive.data.number
	if len(after.table) != len(before.table) {
		return fail(kindInternal, "the partition table changed outside the inactive slot")
	}

	for i, p := range after.table {
		old := before.table[i]
		same := p.number == old.number && p.Start == old.Start && p.Size == old.Size && p.Type == old.Type
		inside := p.number >= changed && p.number < changed+3
		running := p.number >= 2 && p.number <= 7 && !inside

		if !same || (!inside && p.UUID != old.UUID) || (!inside && !running && p.Name != old.Name) {
			return fail(kindInternal, "the partition table changed outside the inactive slot")
		}
	}

	return nil
}

func (m *machine) checkBootSpace(s *state, version string) error {
	image, err := os.Stat(filepath.Join(m.staging, "ArcaOS_"+version+".efi"))
	if err != nil {
		return err
	}

	free, err := m.free(m.esp)
	if err != nil {
		return err
	}

	stale, err := m.stale(s)
	if err != nil {
		return err
	}

	for _, file := range stale {
		info, err := os.Lstat(file)
		if err == nil {
			free += info.Size()
		}
	}

	if free < image.Size()+espReserve {
		return fail(kindSpace, "the boot partition has no room for the new boot image")
	}

	return nil
}

// stale lists the boot images of other versions and what an interrupted writer left behind.
func (m *machine) stale(s *state) ([]string, error) {
	files, err := os.ReadDir(m.esp)
	if err != nil {
		return nil, err
	}

	stale := []string{}

	for _, file := range files {
		match := entryPattern.FindStringSubmatch(file.Name())
		if (match != nil && match[1] != s.version) || strings.HasPrefix(file.Name(), ".#sysupdate") {
			stale = append(stale, filepath.Join(m.esp, file.Name()))
		}
	}

	return stale, nil
}

// dropBootImages reaches the disk before the slot changes, so a power cut cannot leave an image for a half-written slot.
func (m *machine) dropBootImages(s *state) error {
	stale, err := m.stale(s)
	if err != nil {
		return err
	}

	for _, file := range stale {
		err = os.Remove(file)
		if err != nil {
			return err
		}
	}

	return syncVolume(m.esp)
}

func relabel(disk string, p partition, label string) error {
	if p.Name == label {
		return nil
	}

	out, err := command("sfdisk", "--no-reread", "--no-tell-kernel", "--part-label", disk, strconv.Itoa(p.number), label).CombinedOutput()
	if err != nil {
		return fmt.Errorf("cannot label partition %d: %w: %s", p.number, err, strings.TrimSpace(string(out)))
	}

	return nil
}

func (m *machine) restart(version string) error {
	s, err := m.read()
	if err != nil {
		return err
	}

	if s.pending() != version {
		return fail(kindState, "version %s is not staged", version)
	}

	return m.reboot()
}

// rollback takes the running version out of the boot order. The previous one gets three tries too, and if they fail
// systemd-boot returns to the newest image, which is the one running now.
func (m *machine) rollback(version string) error {
	s, err := m.read()
	if err != nil {
		return err
	}

	if s.previous() != version || s.pending() != "" {
		return fail(kindState, "version %s is not the previous version on this machine", version)
	}

	current := s.entry(s.version)
	if current == nil {
		return fail(kindState, "the running version has no boot image of its own")
	}

	target := s.entry(version)
	if !target.counted && m.hasLoaderVariables() {
		err = m.rename(target.file, "ArcaOS_"+version+"+3.efi")
		if err != nil {
			return err
		}
	}

	aside := "ArcaOS_" + s.version + "+0.efi"

	err = m.rename(current.file, aside)
	if err != nil {
		return err
	}

	err = m.reboot()
	if err != nil {
		_ = m.rename(aside, current.file)

		return err
	}

	return nil
}

// confirm does what systemd-bless-boot cannot do where firmware hides the loader's variables from Linux.
func (m *machine) confirm() error {
	if m.hasLoaderVariables() {
		return nil
	}

	s, err := m.read()
	if err != nil {
		return err
	}

	current := s.entry(s.version)
	if current == nil || !current.counted {
		return nil
	}

	return m.rename(current.file, "ArcaOS_"+s.version+".efi")
}

func (m *machine) hasLoaderVariables() bool {
	_, err := os.Stat(filepath.Join(m.efivars, "LoaderInfo-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f"))

	return err == nil
}

func (m *machine) rename(from string, to string) error {
	err := os.Rename(filepath.Join(m.esp, from), filepath.Join(m.esp, to))
	if err != nil {
		return err
	}

	return syncVolume(m.esp)
}

func (m *machine) reboot() error {
	err := command(m.systemctl, "--no-block", "reboot").Run()
	if err != nil {
		return fail(kindInternal, "the machine did not accept the restart: %v", err)
	}

	return nil
}

func (m *machine) empty() error {
	files, err := os.ReadDir(m.staging)
	if err != nil {
		return err
	}

	for _, file := range files {
		err = os.RemoveAll(filepath.Join(m.staging, file.Name()))
		if err != nil {
			return err
		}
	}

	return nil
}

func freeSpace(path string) (int64, error) {
	var stat unix.Statfs_t

	err := unix.Statfs(path, &stat)
	if err != nil {
		return 0, err
	}

	return int64(stat.Bavail) * stat.Bsize, nil //nolint:gosec
}

func syncVolume(path string) error {
	dir, err := os.Open(path)
	if err != nil {
		return err
	}

	defer func() { _ = dir.Close() }()

	return unix.Syncfs(int(dir.Fd()))
}
