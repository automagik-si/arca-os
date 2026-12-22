package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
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
	fsck    string
	run     string
	mount   func(kind string, source string, target string, write bool) error
	unmount func(target string) error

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
func (b *bootVolume) examine(node string) (bool, error) {
	found, err := command(b.fsck, "-n", node).Output()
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
func (b *bootVolume) mend(node string) error {
	for range 5 {
		err := command(b.fsck, "-a", node).Run()

		var exit *exec.ExitError
		if err != nil && (!errors.As(err, &exit) || exit.ExitCode() != 1) {
			break
		}

		found, err := b.examine(node)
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

			match := entryPattern.FindStringSubmatch(filepath.Base(name))
			if strings.HasPrefix(name, "EFI/Linux/") && (match == nil || version != "" && match[1] != version) {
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

// unchanged says whether each file that can start this machine is byte for byte what it was before the first write.
func (b *bootVolume) unchanged(root string, version string) bool {
	now := b.bootFiles(root, version)

	for name, digest := range b.kept {
		if now[name] != digest {
			return false
		}
	}

	return len(b.kept) > 0
}

// rehearse makes the repair on a copy first and looks at the result. What fsck.fat says does not name every file that it
// harms: when the chain of one file runs on into another, it frees the blocks behind it, whoever owns them.
func (b *bootVolume) rehearse(volume string, version string) (err error) {
	err = copyVolume(b.node, volume)
	if errors.Is(err, unix.ENOSPC) {
		return fail(kindState, "the boot partition is damaged, and this machine has too little free space to try the repair on a copy first")
	}

	if err != nil {
		return fail(kindState, "the boot partition cannot be read")
	}

	err = b.mend(volume)
	if err != nil {
		return err
	}

	result := filepath.Join(b.run, "repaired")

	err = b.attach("loop", volume, result, false)
	if err != nil {
		return err
	}

	defer func() { err = errors.Join(err, b.detach(result)) }()

	if !b.unchanged(result, version) {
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
	err := b.mend(b.node)
	if err != nil {
		return err
	}

	b.broken = false

	return nil
}

// guard is the check at each start of an installed version. It changes nothing unless a repair leaves every boot file as it
// is, since the machine starts today, damaged or not.
func (b *bootVolume) guard(volume string) error {
	// A check that was cut off has left its copy.
	_ = os.Remove(volume)

	broken, err := b.examine(b.node)
	if err != nil || !broken {
		return err
	}

	defer func() { _ = os.Remove(volume) }()

	target := filepath.Join(b.run, "esp")

	err = b.attach("vfat", b.node, target, false)
	if err != nil {
		return fail(kindState, "the boot partition is damaged and cannot be read")
	}

	b.kept = b.bootFiles(target, "")

	err = errors.Join(b.rehearse(volume, ""), b.detach(target))
	if err != nil {
		return err
	}

	err = b.repair()
	if err != nil {
		return err
	}

	err = b.attach("vfat", b.node, target, false)
	if err != nil {
		return err
	}

	if !b.unchanged(target, "") {
		err = fail(kindState, "the repair of the boot partition changed a file that this machine needs to start")
	}

	return errors.Join(err, b.detach(target))
}

// checkBoot runs guard before /boot is mounted, and always lets the machine start. Arca shows what is wrong as the reason why
// there are no updates.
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

	done := make(chan error, 1)

	go func() { done <- b.guard(filepath.Join(m.records, "boot-copy")) }()

	select {
	case err = <-done:
	case <-time.After(limit):
		err = fail(kindState, "the check of the boot partition took too long")
	}

	if err == nil {
		return nil
	}

	m.notef("%v", err)

	words := err.Error() + `. There are no updates until this is solved: see "A damaged boot partition" in the README of Arca OS 2`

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

func mountVolume(kind string, source string, target string, write bool) error {
	options := "ro,nosuid,nodev,noexec"
	if write {
		options = "rw,nosuid,nodev,noexec"
	}

	switch kind {
	case "tmpfs":
		options += ",mode=0700,size=80%"
	case "loop":
		kind, options = "vfat", options+",loop"
	default:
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
