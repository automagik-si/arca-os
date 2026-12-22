package main

import (
	"bytes"
	"crypto/x509"
	"debug/pe"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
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

	"github.com/foxboron/go-uefi/efi/signature"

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

// checkLayout accepts exactly the partitions that an image makes. Those after the tenth belong to the owner.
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

	return nil
}

// bootImage is what a signed boot image says about itself.
type bootImage struct {
	version   string
	hash      string
	policyKey []byte
}

func readImage(path string) (*bootImage, error) {
	file, err := pe.Open(path)
	if err != nil {
		return nil, err
	}

	defer func() { _ = file.Close() }()

	content := func(name string) []byte {
		section := file.Section(name)
		if section == nil {
			return nil
		}

		data, err := section.Data()
		if err != nil {
			return nil
		}

		return bytes.TrimRight(data[:min(len(data), int(section.VirtualSize))], "\x00")
	}

	image := &bootImage{version: versionIn(string(content(".osrel")))}

	match := rootHash.FindSubmatch(content(".cmdline"))
	if match != nil {
		image.hash = strings.ToLower(string(match[1]))
	}

	block, _ := pem.Decode(content(".pcrpkey"))
	if block != nil {
		image.policyKey = block.Bytes
	}

	return image, nil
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

	err = m.attach("vfat", table[0].Node, m.boot, false)
	if err != nil {
		return nil, fail(kindState, "the boot partition of %s cannot be read", disk)
	}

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

	err = m.intact(s.running)
	if err != nil {
		return nil, fail(kindState, "the installed version %s is damaged, so there would be no way back", s.version)
	}

	return sealed, nil
}

type tpmToken struct {
	Type      string `json:"type"`
	PolicyKey string `json:"tpm2_pubkey"`
}

// luksTokens reads the TPM entries of an encrypted volume from its header, without unlocking it.
func (*media) luksTokens(disk string, p partition) ([]tpmToken, bool) {
	file, err := os.Open(disk)
	if err != nil {
		return nil, false
	}

	defer func() { _ = file.Close() }()

	const start = 4096

	header := make([]byte, start)

	_, err = file.ReadAt(header, p.Start*p.sector)
	if err != nil || !bytes.HasPrefix(header, []byte("LUKS\xba\xbe")) {
		return nil, false
	}

	size := binary.BigEndian.Uint64(header[8:16])
	if size <= start || size > 4<<20 {
		return nil, true
	}

	body := make([]byte, size-start)

	_, err = file.ReadAt(body, p.Start*p.sector+start)
	if err != nil {
		return nil, true
	}

	var metadata struct {
		Tokens map[string]tpmToken `json:"tokens"`
	}

	err = json.Unmarshal(bytes.TrimRight(body, "\x00"), &metadata)
	if err != nil {
		return nil, true
	}

	tokens := []tpmToken{}

	for _, token := range metadata.Tokens {
		if token.Type == "systemd-tpm2" {
			tokens = append(tokens, token)
		}
	}

	return tokens, true
}

// unlocks says whether the TPM would open a volume for a boot image whose PCR policy is signed with key.
func (m *media) unlocks(disk string, p partition, key []byte) error {
	tokens, _ := m.luksTokens(disk, p)

	for _, token := range tokens {
		text, err := base64.StdEncoding.DecodeString(token.PolicyKey)
		if err != nil {
			continue
		}

		block, _ := pem.Decode(text)
		if block != nil && len(key) > 0 && bytes.Equal(block.Bytes, key) {
			return nil
		}
	}

	return fail(kindMetadata, "the release is signed with another key than the one the TPM opens %s for, so the data would stay locked", p.Name)
}

// sameSigner keeps PCR 7 as it is. The firmware records there which of its keys a boot image was signed with.
func (m *media) sameSigner(installed string, release string) error {
	if !bytes.Equal(m.variable("SecureBoot", globalVariable), []byte{1}) {
		return nil
	}

	allowed, err := signature.ReadSignatureDatabase(bytes.NewReader(m.variable("db", securityDatabase)))
	if err != nil || len(allowed) == 0 {
		return fail(kindState, "the firmware does not show its keys, so nothing proves that the TPM would open the data for the release")
	}

	signers := []*x509.Certificate{}

	for _, path := range []string{installed, release} {
		signer, err := signerOf(path, certificates(allowed))
		if err != nil {
			return err
		}

		signers = append(signers, signer)
	}

	if !signers[0].Equal(signers[1]) {
		return fail(kindMetadata, "the release is signed with another Secure Boot key than the installed version, so the TPM would keep the data locked")
	}

	return nil
}

func signerOf(path string, trusted []*x509.Certificate) (*x509.Certificate, error) {
	file, err := os.Open(path)
	if err != nil {
		return nil, err
	}

	defer func() { _ = file.Close() }()

	image, err := util.ParseAuthenticode(file)
	if err != nil {
		return nil, fail(kindMetadata, "the signature of a boot image cannot be read")
	}

	for _, cert := range trusted {
		ok, err := util.VerifyAuthenticode(image, cert)
		if err == nil && ok {
			return cert, nil
		}
	}

	return nil, fail(kindMetadata, "the firmware of this machine does not trust the key that signed a boot image")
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

// reopen repairs the boot partition after a power cut and mounts it for writing.
func (m *media) reopen() error {
	node := ""

	table, err := m.table(m.read1(m.disk))
	if err == nil {
		node = table[0].Node
		err = m.detach(m.boot)
	}

	if err != nil {
		return err
	}

	err = command(m.fsck, "-a", node).Run()

	// fsck.fat exits with 1 when it has repaired something.
	var exit *exec.ExitError
	if err != nil && (!errors.As(err, &exit) || exit.ExitCode() != 1) {
		return fail(kindState, "the boot partition is damaged and cannot be repaired")
	}

	return m.attach("vfat", node, m.boot, true)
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
