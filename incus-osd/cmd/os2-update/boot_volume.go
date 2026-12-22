package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// bootVolume is a boot partition and what it takes to check and repair it. The rescue media use it, and each start of an
// installed version before it opens the partition.
type bootVolume struct {
	fsck     string
	run      string
	readCopy func(volume string, found func(name string, digest string)) error
	mount    func(kind string, source string, target string, write bool) error
	unmount  func(target string) error

	mounted []string
	// node is the partition, once it was recognized.
	node string
	// broken is set while the partition needs a repair, and kept has the digest of each file that starts this machine.
	broken bool
	kept   map[string]string
}

// harmless are the lines of "fsck.fat -n" about marks in the header, such as "not closed". They need no repair before a write.
// Any other line does: a wrong chain can share its blocks with the next file, and the kernel stops writing when it meets one.
var harmless = regexp.MustCompile(`^(?:` + strings.Join([]string{
	``,
	`fsck\.fat [0-9.]+ \([0-9-]+\)`,
	`There are differences between boot sector and its backup\.`,
	`This is mostly harmless\. Differences: \(offset:original/backup\)`,
	`  65:0[01]/0[01]`,
	`  Not automatically fixing this\.`,
	`Dirty bit is set\. Fs was not properly unmounted and some data may be corrupt\.`,
	` Automatically removing dirty bit\.`,
	`Free cluster summary wrong \([0-9]+ vs\. really [0-9]+\)`,
	`Free cluster summary uninitialized \(should be [0-9]+\)`,
	`  Auto-(?:correcting|setting)\.`,
	`Leaving filesystem unchanged\.`,
	`/.*: [0-9]+ files, [0-9]+/[0-9]+ clusters`,
}, "|") + `)$`)

// examine says whether a boot partition needs a repair, without changing it.
func (b *bootVolume) examine(ctx context.Context, node string) (bool, error) {
	found, err := exec.CommandContext(ctx, b.fsck, "-n", node).Output() //nolint:gosec
	if err == nil {
		return false, nil
	}

	var exit *exec.ExitError
	if !errors.As(err, &exit) || exit.ExitCode() != 1 {
		return true, fail(kindState, "the boot partition cannot be checked")
	}

	for line := range strings.Lines(string(found)) {
		if !harmless.MatchString(strings.TrimSuffix(line, "\n")) {
			return true, nil
		}
	}

	return len(found) == 0, nil
}

// mend repairs a boot partition until the check finds nothing: what one pass frees can be missing in a file before it.
func (b *bootVolume) mend(ctx context.Context, node string) error {
	for range 5 {
		err := exec.CommandContext(ctx, b.fsck, "-a", node).Run() //nolint:gosec

		var exit *exec.ExitError
		if err != nil && (!errors.As(err, &exit) || exit.ExitCode() != 1) {
			break
		}

		found, err := b.examine(ctx, node)
		if err == nil && !found {
			return nil
		}
	}

	return fail(kindState, "the boot partition is damaged and cannot be repaired")
}

// bootFiles returns the digest of each file that can start this machine: every boot loader, wherever it lies, and the boot
// images, or only that of one version.
func (*bootVolume) bootFiles(root string, version string) map[string]string {
	files := map[string]string{}

	for _, pattern := range []string{"EFI/*/*", "EFI/*/*/*"} {
		found, _ := filepath.Glob(filepath.Join(root, pattern))

		for _, path := range found {
			name := strings.TrimPrefix(path, root+"/")
			if !startsMachine(name, version) {
				continue
			}

			// systemd-boot skips an empty image, which a cut in a rename leaves.
			info, err := os.Stat(path)
			if err != nil || info.Size() == 0 {
				continue
			}

			digest, err := digestOf(path)
			if err == nil {
				files[name] = digest
			}
		}
	}

	return files
}

func startsMachine(name string, version string) bool {
	folder, base := filepath.Split(name)
	if !strings.EqualFold(folder, "EFI/Linux/") {
		return true
	}

	match := entryPattern.FindStringSubmatch(base)

	return match != nil && (version == "" || match[1] == version)
}

// keeps says whether these files have all the content in kept. A boot loader has to be where it was. A boot image may have
// another name of its version, since a cut in a rename leaves two names for one content, and a repair leaves one of them.
func keeps(files map[string]string, kept map[string]string) bool {
	content := func(name string, digest string) string {
		match := entryPattern.FindStringSubmatch(filepath.Base(name))
		if match != nil {
			name = filepath.Join(filepath.Dir(name), match[1])
		}

		return strings.ToLower(name) + " " + digest
	}

	found := map[string]bool{}
	for name, digest := range files {
		found[content(name, digest)] = true
	}

	for name, digest := range kept {
		if !found[content(name, digest)] {
			return false
		}
	}

	return len(kept) > 0
}

// forgetUnfinished takes a boot image off the list if a cut left it under the name of its writer too, and the one that runs is
// another and is there. No start needs it yet. The repair may keep the writer's name only, and then the next update writes the
// image again.
func (b *bootVolume) forgetUnfinished(root string, running string) {
	runs := func(name string) bool {
		match := entryPattern.FindStringSubmatch(filepath.Base(name))

		return match != nil && match[1] == running
	}

	if !slices.ContainsFunc(slices.Collect(maps.Keys(b.kept)), runs) {
		return
	}

	names, _ := filepath.Glob(filepath.Join(root, "EFI/Linux/.#sysupdate*"))

	for _, name := range names {
		match := writingPattern.FindStringSubmatch(filepath.Base(name))
		if match == nil || match[2] == running {
			continue
		}

		digest, err := digestOf(name)
		if err == nil && digest == b.kept["EFI/Linux/"+match[1]] {
			delete(b.kept, "EFI/Linux/"+match[1])
		}
	}
}

// unchanged says whether the files that can start this machine have the content that they had before the first write.
func (b *bootVolume) unchanged(root string, version string) bool {
	return keeps(b.bootFiles(root, version), b.kept)
}

// rehearse makes the repair on a copy first and looks at the result. What fsck.fat says does not name every file that it
// harms: when the chain of one file runs on into another, it frees the blocks behind it, whoever owns them.
func (b *bootVolume) rehearse(ctx context.Context, volume string, version string) error {
	err := copyVolume(b.node, volume)
	if errors.Is(err, unix.ENOSPC) {
		return fail(kindState, "the boot partition is damaged, and this machine has too little free space to try the repair on a copy first")
	}

	if err != nil {
		return fail(kindState, "the boot partition cannot be read")
	}

	err = b.mend(ctx, volume)
	if err != nil {
		return err
	}

	files := map[string]string{}

	err = b.readCopy(volume, func(name string, digest string) {
		if startsMachine(name, version) {
			files[name] = digest
		}
	})
	if err != nil {
		return err
	}

	if !keeps(files, b.kept) {
		return fail(kindState, "the boot partition is damaged, and on a copy the repair destroyed a file that this machine needs to start")
	}

	return nil
}

// copyVolume copies a partition into a file, without the blocks that hold only zeros.
func copyVolume(from string, to string) error {
	source, err := os.Open(from)
	if err != nil {
		return err
	}

	defer func() { _ = source.Close() }()

	target, err := os.OpenFile(to, os.O_WRONLY|os.O_CREATE, 0o600)
	if err != nil {
		return err
	}

	defer func() { _ = target.Close() }()

	block, empty := make([]byte, 64<<10), make([]byte, 64<<10)

	for offset := int64(0); ; {
		n, err := io.ReadFull(source, block)
		if n > 0 && !bytes.Equal(block[:n], empty[:n]) {
			_, failed := target.WriteAt(block[:n], offset)
			if failed != nil {
				return failed
			}
		}

		offset += int64(n)

		if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) {
			return target.Truncate(offset)
		}

		if err != nil {
			return err
		}
	}
}

// repair does on the partition what the copy has shown to be harmless, and nothing may have it open.
func (b *bootVolume) repair() error {
	err := b.mend(context.Background(), b.node)
	if err != nil {
		return err
	}

	b.broken = false

	return nil
}

// twins are the versions with one boot image under two names, and the name that counts.
func (s *state) twins() map[string]string {
	seen, twins := map[string]bool{}, map[string]string{}

	for _, e := range s.entries {
		if seen[e.version] {
			twins[e.version] = s.entry(e.version).file
		}

		seen[e.version] = true
	}

	return twins
}

// untwin gives those images their name back, when the repair has emptied that one, and removes the other.
func (m *machine) untwin(twins map[string]string) error {
	entries, err := m.entries()
	if err != nil {
		return err
	}

	s := &state{entries: entries}

	for version, file := range twins {
		if s.entry(version) == nil {
			return fail(kindInternal, "the boot image of version %s is gone", version)
		}

		err = m.settle(s, version, file)
		if err != nil {
			return err
		}
	}

	return nil
}

// tryRepair is the check at each start of an installed version, which starts today, damaged or not. It changes nothing, and
// says whether the partition needs a repair that loses no boot file.
func (m *machine) tryRepair(ctx context.Context, b *bootVolume, volume string) (map[string]string, error) {
	var err error

	b.broken, err = b.examine(ctx, b.node)
	if err != nil || !b.broken {
		return nil, err
	}

	err = b.attach("vfat", b.node, m.boot, false)
	if err != nil {
		return nil, fail(kindState, "the boot partition is damaged and cannot be read")
	}

	b.kept = b.bootFiles(m.boot, "")
	b.forgetUnfinished(m.boot, m.imageVersion())

	entries, err := m.entries()
	s := &state{entries: entries}

	return s.twins(), errors.Join(err, b.detach(m.boot), b.rehearse(ctx, volume, ""))
}

// repairBoot is what follows a trial that went well.
func (m *machine) repairBoot(b *bootVolume, twins map[string]string) error {
	err := b.repair()
	if err != nil {
		return err
	}

	err = b.attach("vfat", b.node, m.boot, true)
	if err != nil {
		return err
	}

	if b.unchanged(m.boot, "") {
		err = m.untwin(twins)
	} else {
		err = fail(kindState, "the repair of the boot partition changed a file that this machine needs to start")
	}

	return errors.Join(err, b.detach(m.boot))
}

// checkBoot looks at the boot partition before /boot is mounted, and always lets the machine start. Arca shows what is wrong as
// the reason why there are no updates.
func (m *machine) checkBoot(b *bootVolume, limit time.Duration) error {
	_ = os.Remove(m.trouble)

	// A partition that is mounted cannot be opened like this.
	volume, err := os.OpenFile(b.node, os.O_RDONLY|unix.O_EXCL, 0)
	if err != nil {
		return fail(kindBusy, "the boot partition is in use")
	}

	_ = volume.Close()

	// The root volume has room for the copy on a machine with little memory too.
	err = os.MkdirAll(m.records, 0o700)
	if err != nil {
		return err
	}

	copied := filepath.Join(m.records, "boot-copy")
	_ = os.Remove(copied)

	private := *m
	private.boot = filepath.Join(b.run, "esp")
	private.esp = filepath.Join(private.boot, "EFI/Linux")

	// The limit is for the trial, and ends its fsck.fat too. The repair of the partition itself has the limit of the unit, and the
	// next start repairs what a cut in it leaves.
	ctx, cancel := context.WithTimeout(context.Background(), limit)
	defer cancel()

	var twins map[string]string

	done := make(chan error, 1)

	go func() {
		var err error

		twins, err = private.tryRepair(ctx, b, copied)
		done <- err
	}()

	select {
	case err = <-done:
	case <-time.After(limit + 5*time.Second): // The disk does not answer.
	}

	if ctx.Err() != nil {
		err = fail(kindState, "the check of the boot partition took too long")
	} else if err == nil && b.broken {
		err = private.repairBoot(b, twins)
	}

	_ = os.Remove(copied)

	if err == nil {
		return nil
	}

	m.notef("%v", err)

	words := err.Error() + `. The machine takes no updates until this is solved: see "A damaged boot partition" in the README of Arca OS 2`

	return errors.Join(os.MkdirAll(filepath.Dir(m.trouble), 0o755), os.WriteFile(m.trouble, []byte(words), 0o644)) //nolint:gosec
}

func (b *bootVolume) attach(kind string, source string, target string, write bool) error {
	err := os.MkdirAll(target, 0o700)
	if err != nil {
		return err
	}

	err = b.mount(kind, source, target, write)
	if err != nil {
		return fmt.Errorf("cannot open %s: %w", source, err)
	}

	b.mounted = append(b.mounted, target)

	return nil
}

func (b *bootVolume) detach(target string) error {
	b.mounted = slices.DeleteFunc(b.mounted, func(t string) bool { return t == target })

	err := b.unmount(target)
	if err != nil {
		return fmt.Errorf("cannot close %s: %w", target, err)
	}

	return nil
}

func (b *bootVolume) close() error {
	var failed error

	for _, target := range slices.Clone(b.mounted) {
		err := b.detach(target)
		if err != nil {
			failed = err
		}
	}

	return failed
}

func mountOptions(kind string, write bool) string {
	options := "ro,nosuid,nodev,noexec"
	if write {
		options = "rw,nosuid,nodev,noexec"
	}

	switch kind {
	case "tmpfs":
		options += ",mode=0700,size=80%"
	case "vfat":
		// A new name is written before the old one goes.
		options += ",dirsync"
	default:
	}

	return options
}

func mountVolume(kind string, source string, target string, write bool) error {
	out, err := command("mount", "-t", kind, "-o", mountOptions(kind, write), source, target).CombinedOutput()
	if err != nil {
		return fmt.Errorf("%w: %s", err, bytes.TrimSpace(out))
	}

	return nil
}

func unmountVolume(target string) error {
	return command("umount", target).Run()
}
