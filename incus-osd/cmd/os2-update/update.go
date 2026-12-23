package main

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"

	apiupdate "github.com/lxc/incus-os/incus-osd/api/images"
)

// Room left on the root volume and the ESP after an update is stored.
const (
	rootReserve = 256 << 20
	espReserve  = 16 << 20
)

// stage checks the whole release on its own copy, and only then touches the disk.
func (m *machine) stage(want request, in io.Reader) error {
	s, err := m.read()
	if err != nil {
		return err
	}

	h := m.history(s)
	h.learn(s)

	err = s.accepts(want, h)
	if err != nil {
		return err
	}

	keys, err := m.keys(h)
	if err != nil {
		return err
	}

	err = m.empty()
	if err != nil {
		return err
	}

	defer func() { _ = m.empty() }()

	artifacts, err := readRelease(in, keys, m.origin(), want, s.inactive)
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

	for i := range artifacts {
		err = artifacts[i].receive(in, m.staging, m.room)
		if err != nil {
			return err
		}
	}

	image := filepath.Join(m.staging, "ArcaOS_"+want.version+".efi")

	err = m.bootable(image)
	if err != nil {
		return err
	}

	err = m.opens(s, image)
	if err == nil && m.ready != nil {
		err = m.ready(image)
	}

	if err != nil {
		return err
	}

	digest, err := digestOf(image)
	if err != nil {
		return err
	}

	h.Staged = &staged{attempt: attempt{Version: want.version, Digest: want.digest}, Image: digest}

	err = m.write(s, h)
	if err != nil {
		return err
	}

	return m.readBack(s, artifacts)
}

func digestOf(path string) (string, error) {
	info, err := os.Stat(path)
	if err != nil {
		return "", err
	}

	return storedDigest(path, 0, info.Size(), dropCache)
}

// dropCache makes the kernel forget what it read of a disk. The writer goes through the partition, which has a cache of its
// own, so without this a second release in the same slot is compared with the first until the next restart.
func dropCache(file *os.File, start int64, size int64) {
	_ = unix.Fadvise(int(file.Fd()), start, size, unix.FADV_DONTNEED)
}

// storedDigest hashes a part of a file or a disk. The storage has to answer, not what the kernel remembers of it.
func storedDigest(path string, start int64, size int64, forget func(*os.File, int64, int64)) (string, error) {
	file, err := os.Open(path)
	if err != nil {
		return "", err
	}

	defer func() { _ = file.Close() }()

	forget(file, start, size)

	hash := sha256.New()

	_, err = io.CopyN(hash, io.NewSectionReader(file, start, size), size)
	if err != nil {
		return "", err
	}

	return hex.EncodeToString(hash.Sum(nil)), nil
}

// readBack compares the slot and the boot image on the disk with the release, byte by byte.
func (m *machine) readBack(s *state, artifacts []artifact) error {
	after, err := m.read()
	if err != nil {
		return err
	}

	slots := map[apiupdate.UpdateFileType]partition{
		apiupdate.UpdateFileTypeUpdateUsr:                s.inactive.data,
		apiupdate.UpdateFileTypeUpdateUsrVerity:          s.inactive.verity,
		apiupdate.UpdateFileTypeUpdateUsrVeritySignature: s.inactive.signature,
	}

	for _, a := range artifacts {
		path, start := filepath.Join(m.esp, after.spare().file), int64(0)

		p, ok := slots[a.kind]
		if ok {
			// The writer used the partition, whose cache is not the one of the disk.
			err = m.sync(p.Node)
			if err != nil {
				m.notef("%v", err)
			}

			path, start = s.disk, p.Start*p.sector
		}

		stored, err := storedDigest(path, start, a.unpacked.size, m.forget)
		if err != nil || stored != a.unpacked.sha256 {
			dropped := m.dropBootImages(s)
			if dropped != nil {
				return dropped
			}

			return fail(kindInternal, "the disk does not hold what was written to it: stage the version again, and have the disk checked if this repeats")
		}
	}

	return nil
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

// accepts allows only a version newer than the running one and no older than any that was confirmed here, and a failed
// one only when the owner asks for it again.
func (s *state) accepts(want request, h *history) error {
	version := want.version

	if version <= s.version {
		return fail(kindVersion, "version %s is not newer than the running %s", version, s.version)
	}

	if version < h.Confirmed {
		return fail(kindVersion, "version %s is older than %s, which already ran on this machine", version, h.Confirmed)
	}

	if version == h.waiting(s) {
		return fail(kindState, "version %s is already staged", version)
	}

	failed := h.failure(version) != nil
	if failed && !want.retry {
		return fail(kindState, "version %s failed on this machine and needs a retry", version)
	}

	if !failed && want.retry {
		return fail(kindState, "version %s did not fail on this machine", version)
	}

	return s.settled()
}

// settled refuses every update while the other slot is still needed.
func (s *state) settled() error {
	if s.trouble != "" {
		return fail(kindState, "%s", s.trouble)
	}

	// Until the running version is confirmed, the other slot is what the machine falls back to.
	current := s.entry(s.version)
	if current == nil && s.previous() != "" {
		return fail(kindState, "the boot image of the running version is lost: roll back to %s first, then update", s.previous())
	}

	if current != nil && current.counted {
		return fail(kindState, "the running version is not confirmed yet: wait ten minutes, and restart the machine if this stays")
	}

	return nil
}

// write empties the inactive slot, fills it and installs its boot image last. A boot image on the ESP therefore always
// has a complete slot, and the running slot and its boot image are never touched.
func (m *machine) write(s *state, h *history) error {
	version := h.Staged.Version

	err := m.checkBootSpace(s, version)
	if err != nil {
		return err
	}

	err = m.clearLoaderDefault()
	if err != nil {
		return err
	}

	// The boot images that go now are also the record of what failed.
	h.forget(func(failed string) bool { return failed == version })

	err = m.remember(h)
	if err != nil {
		return err
	}

	err = m.dropBootImages(s)
	if err != nil {
		return err
	}

	err = m.relabel(s)
	if err != nil {
		return err
	}

	// systemd-sysupdate writes the three partitions, then the boot image with no tries, so nothing starts it yet.
	writer := command(m.sysupdate, "update", version)
	if m.definitions != "" {
		writer.Args = append(writer.Args, "--definitions="+m.definitions)
	}

	writer.Stdout = os.Stderr
	writer.Stderr = os.Stderr
	writer.ExtraFiles = []*os.File{m.held}

	err = writer.Run()
	if err != nil {
		return fail(kindInternal, "systemd-sysupdate could not write the inactive slot: %v", err)
	}

	err = m.flush(m.esp)
	if err != nil {
		return err
	}

	return m.verify(s, version)
}

// relabel gives both slots the names the writer goes by. A power cut can leave any mix of old and new ones, and the slots
// were told apart without them, so every name that differs is set again.
func (m *machine) relabel(s *state) error {
	for index, p := range s.running.partitions() {
		err := m.label(s.disk, p, "ArcaOS_"+s.version+slotSuffixes[index])
		if err != nil {
			return err
		}
	}

	for _, p := range s.inactive.partitions() {
		err := m.label(s.disk, p, "_empty")
		if err != nil {
			return err
		}
	}

	// The writer finds its target by these names, so it starts only if the disk has them.
	named, err := m.read()
	if err != nil {
		return err
	}

	if named.running.version != s.version || slices.ContainsFunc(named.inactive.partitions(), func(p partition) bool { return p.Name != "_empty" }) {
		return fail(kindInternal, "the slots could not be labelled")
	}

	return nil
}

// clearLoaderDefault repairs the loader.conf of older images. systemd-boot 257 never matches its default against a
// version on trial, so the staged version would not start. It cannot read a default either where this cannot.
func (m *machine) clearLoaderDefault() error {
	config, err := os.ReadFile(m.loader)
	if err != nil {
		m.notef("%v", err)

		return nil
	}

	kept := loaderDefault.ReplaceAll(config, nil)
	if len(kept) == len(config) {
		return nil
	}

	return m.replace(m.loader, kept)
}

// replace gives a file of the boot partition new content.
func (m *machine) replace(path string, content []byte) error {
	partial := path + ".new"

	err := os.WriteFile(partial, content, 0o600)
	if err != nil {
		return err
	}

	// The new content must be on disk before it takes the name.
	err = m.flush(m.esp)
	if err != nil {
		return err
	}

	err = os.Rename(partial, path)
	if err != nil {
		return err
	}

	return m.flush(m.esp)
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

	// fsck.fat keeps what it finds without a name after a power cut, a whole boot image at worst.
	saved, err := filepath.Glob(filepath.Join(m.boot, "FSCK[0-9]*.REC"))
	if err != nil {
		return nil, err
	}

	return append(stale, saved...), nil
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

	return m.flush(m.esp)
}

func (m *machine) label(disk string, p partition, name string) error {
	if p.Name == name {
		return nil
	}

	out, err := command(m.sfdisk, "--no-reread", "--no-tell-kernel", "--part-label", disk, strconv.Itoa(p.number), name).CombinedOutput()
	if err != nil {
		return fmt.Errorf("cannot label partition %d: %w: %s", p.number, err, strings.TrimSpace(string(out)))
	}

	return nil
}

// writing says whether a cut left this boot image under the name of its writer too.
func (m *machine) writing(image string) bool {
	names, _ := filepath.Glob(filepath.Join(m.esp, ".#sysupdate*"))

	return slices.ContainsFunc(names, func(name string) bool { return m.shared(name, image) })
}

// shared says whether two names have the same blocks.
func (m *machine) shared(one string, other string) bool {
	place := m.place(one)

	return place > 0 && place == m.place(other)
}

// restart gives the staged version its three tries. Until then no restart can start it.
func (m *machine) restart(version string) error {
	s, err := m.read()
	if err != nil {
		return err
	}

	h := m.history(s)
	if h.waiting(s) != version {
		return fail(kindState, "version %s is not staged", version)
	}

	staged := filepath.Join(m.esp, s.spare().file)

	image, err := digestOf(staged)
	if err != nil {
		return err
	}

	// On a damaged boot partition nothing may be removed, because another boot image can have the same blocks.
	if s.trouble != "" && image != h.Staged.Image {
		return fail(kindState, "%s", s.trouble)
	}

	// A repair keeps one of these two names, and then not the armed one. Only a start can repair it, because /boot is in use.
	if m.writing(staged) {
		err = m.reboot()
		if err != nil {
			return err
		}

		return fail(kindState, "restarted without the update to repair the boot partition; send the update again")
	}

	if image != h.Staged.Image {
		err = m.dropBootImages(s)
		if err != nil {
			return err
		}

		return fail(kindState, "the staged boot image was damaged and is removed: stage version %s again", version)
	}

	return m.try(s, h, h.Staged.attempt)
}

// rollback takes the running version out of the boot order. The previous one gets three tries too, and if they fail
// systemd-boot returns to the newest image, which is the one running now.
func (m *machine) rollback(version string) error {
	s, err := m.read()
	if err != nil {
		return err
	}

	if s.previous() != version {
		return fail(kindState, "version %s is not the previous version on this machine", version)
	}

	return m.try(s, m.history(s), attempt{Version: version})
}

// try records what works now, gives a version three tries and restarts into it.
func (m *machine) try(s *state, h *history, next attempt) error {
	h.Trial = &trial{attempt: next, Probes: m.observe(), Faults: m.faults()}

	err := m.remember(h)
	if err != nil {
		return err
	}

	err = m.forgetOutside()
	if err != nil {
		return err
	}

	target := s.spare().file
	armed := fmt.Sprintf("ArcaOS_%s+%d-0.efi", next.Version, tries)

	err = m.settle(s, next.Version, armed)
	if err != nil {
		return err
	}

	current := s.entry(s.version)
	aside := "ArcaOS_" + s.version + "+0.efi"

	if next.Version < s.version && current != nil {
		err = m.settle(s, s.version, aside)
		if err != nil {
			return err
		}
	}

	err = m.reboot()
	if err == nil {
		return nil
	}

	// Nothing may start the other version later without a restart that was approved.
	if next.Version < s.version && current != nil {
		_ = m.rename(aside, current.file)
	}

	_ = m.rename(armed, target)

	return err
}

func (m *machine) reboot() error {
	err := command(m.systemctl, "--no-block", "reboot").Run()
	if err != nil {
		return fail(kindInternal, "the machine did not accept the restart: %v", err)
	}

	return nil
}

// confirm keeps the running version. It does so itself, because systemd-bless-boot does nothing when a power cut left an
// empty file under the final name, and not at all where firmware hides the boot counter from Linux.
func (m *machine) confirm() error {
	s, err := m.read()
	if err != nil {
		return err
	}

	if s.entry(s.version) != nil {
		err = m.settle(s, s.version, "ArcaOS_"+s.version+".efi")
		if err != nil {
			return err
		}
	}

	h := m.history(s)
	h.learn(s)
	h.Confirmed = max(h.Confirmed, s.version)
	h.forget(func(version string) bool { return version <= h.Confirmed })

	// The reason of a failed trial stays until the next one.
	if h.Trial != nil && h.Trial.Version == s.version {
		h.Trial = nil
	}

	h.Retired = append(h.Retired, without(m.retiredKeys(), h.Retired)...)

	err = m.remember(h)
	if err != nil {
		return err
	}

	return m.forgetOutside()
}

// settle leaves a version one boot image, under name. A power cut while FAT renames one can leave it under both names, the
// new one empty or, until the check at the next start, with the blocks of the old one.
func (m *machine) settle(s *state, version string, name string) error {
	keep := s.entry(version)

	files, err := os.ReadDir(m.esp)
	if err != nil {
		return err
	}

	for _, file := range files {
		match := entryPattern.FindStringSubmatch(file.Name())
		if match == nil || match[1] != version || file.Name() == keep.file {
			continue
		}

		path := filepath.Join(m.esp, file.Name())

		if m.shared(path, filepath.Join(m.esp, keep.file)) {
			return fail(kindState, "the boot partition is damaged: restart the machine, which repairs it, and try again")
		}

		err = os.Remove(path)
		if err != nil {
			return err
		}
	}

	if keep.file == name {
		return m.flush(m.esp)
	}

	return m.rename(keep.file, name)
}

func (m *machine) rename(from string, to string) error {
	err := os.Rename(filepath.Join(m.esp, from), filepath.Join(m.esp, to))
	if err != nil {
		return err
	}

	return m.flush(m.esp)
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

// syncDevice waits until a partition is on the disk.
func syncDevice(node string) error {
	device, err := os.Open(node)
	if err != nil {
		return err
	}

	defer func() { _ = device.Close() }()

	return device.Sync()
}
