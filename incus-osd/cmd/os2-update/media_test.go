package main

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	mathrand "math/rand/v2"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"testing/iotest"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/lxc/incus-os/incus-osd/internal/arca/petest"
)

// randomVolumes is how many damaged boot partitions the random test tries.
const randomVolumes = 150

var bootSigner = sync.OnceValues(func() (*rsa.PrivateKey, *x509.Certificate) { return petest.Signer(&testing.T{}) })

// signed is a boot file as an image carries it.
func signed(t *testing.T, image []byte) []byte {
	t.Helper()

	key, cert := bootSigner()

	return petest.Sign(t, image, key, cert)
}

// mediaFixture is a machine that version A provisioned, started from the media of version B.
type mediaFixture struct {
	*fixture

	media    *media
	screen   *bytes.Buffer
	settings map[string]string
	release  *release
	medium   string
	policy   string
	// opened says for each time that the boot partition was opened whether it was for writing.
	opened []bool
}

func newMediaFixture(t *testing.T) *mediaFixture {
	t.Helper()

	f := &mediaFixture{fixture: newFixture(t), screen: &bytes.Buffer{}, policy: policyKey(t)}
	path := func(name string) string { return filepath.Join(f.dir, name) }

	for _, dir := range []string{"dev", "sys/block/vda", "volume/EFI/Linux", "volume/EFI/BOOT", "volume/loader", "usr-a/lib/arca-os2", "medium/arca-upgrade", "run"} {
		require.NoError(t, os.MkdirAll(path(dir), 0o700))
	}

	// The media finds the disk under its device name.
	disk := path("dev/vda")
	require.NoError(t, os.Rename(path("disk.img"), disk))
	f.put(f.disk, disk+"\n")
	f.put(path("sys/block/vda/size"), "81920\n")
	f.putBytes(f.node(), espHeader())

	f.boot(versionA)
	f.machine.boot, f.esp, f.loader = path("volume"), path("volume/EFI/Linux"), path("volume/loader/loader.conf")
	f.staging = path("run/staging")
	f.records = path("records")
	f.put(f.loader, "default ArcaOS_*\ntimeout 3\neditor no\n")
	f.putBytes(f.file(versionA+".efi"), signed(f.t, uki(versionA, f.policy)))
	f.putBytes(path("volume/EFI/BOOT/BOOTX64.EFI"), signed(f.t, petest.Unsigned()))
	f.put(path("usr-a/lib/os-release"), "IMAGE_VERSION=\""+versionA+"\"\n")
	f.put(path("image/ca-mode"), "prod\n")
	f.put(path("usr-a/lib/arca-os2/encryption-profile"), "tpm2\n")
	f.put(path("usr-a/lib/arca-os2/secure-boot-profile"), "required\n")
	f.script(path("image/security-mode"), "echo tpm2 true")
	f.script(path("image/secure-boot-mode"), "echo required true")
	f.script(path("veritysetup"), `echo "$*" >>`+path("verified"))
	f.checks("")
	f.script(path("udevadm"), "exit 0")
	f.writer("")

	for _, number := range []int{8, 9, 10} {
		f.seal(number, f.policy)
	}

	f.medium = path("medium/arca-upgrade/ArcaOS_" + versionB + ".release")
	f.release = f.newRelease(versionB, f.policy)
	f.putBytes(f.medium, f.release.stream(f.key))

	f.settings = map[string]string{"version": versionB, "channel": "stable", "digest": f.release.digest(), "start": "auto"}

	base := *testMachine(f.dir)
	base.sysupdate = f.sysupdate
	f.media = &media{
		machine: base, bootVolume: bootVolume{fsck: path("fsck"), run: path("run"), readCopy: f.readCopy, mount: f.mount, unmount: os.Remove},
		settingsFile: path("arca-upgrade.cred"), sys: path("sys"), dev: path("dev"), transfers: path("transfers"), networks: path("run/network"),
		veritysetup: path("veritysetup"), udevadm: path("udevadm"), screen: f.screen,
		answers: make(chan string), volumes: func(string) []string { return []string{"stick"} },
		settleFor: time.Millisecond, giveUp: 50 * time.Millisecond, countdown: time.Millisecond,
	}

	f.media.openMedium = f.media.fromMedium

	require.NoError(t, os.MkdirAll(path("transfers"), 0o700))
	f.put(path("transfers/10-usr.transfer"), "[Transfer]\nProtectVersion=%A\n[Source]\nPath=/var/lib/arca-os2/update\n[Target]\nPath=auto\n")
	f.put(path("transfers/90-uki.transfer"), "[Source]\nPath=/var/lib/arca-os2/update\n[Target]\nPath=/EFI/Linux\nPathRelativeTo=boot\n")

	return f
}

func (f *fixture) putBytes(path string, content []byte) {
	f.t.Helper()
	require.NoError(f.t, os.WriteFile(path, content, 0o600))
}

// mount shows the folder that stands for a volume.
func (f *mediaFixture) mount(kind string, source string, target string, write bool) error {
	folder := map[string]string{
		"stick": "medium", f.node(): "volume", f.image() + "2": "usr-a", "tmpfs": "tmp-" + filepath.Base(target),
	}[source]
	if folder == "" || (kind == "erofs") != (folder == "usr-a") {
		return os.ErrInvalid
	}

	if folder == "volume" {
		f.opened = append(f.opened, write)
	}

	err := os.MkdirAll(filepath.Join(f.dir, folder), 0o700)
	if err != nil {
		return err
	}

	_ = os.Remove(target)

	return os.Symlink(filepath.Join(f.dir, folder), target)
}

// readCopy finds in a repaired copy what is on the boot partition, or what a test has put into "copied" for it.
func (f *mediaFixture) readCopy(volume string, found func(name string, digest string)) error {
	root := filepath.Join(f.dir, "copied")
	if !exists(root) {
		root = filepath.Join(f.dir, "volume")
	}

	for name, digest := range f.media.bootFiles(root, "") {
		found(name, digest)
	}

	_, err := os.Stat(volume)

	return err
}

func (f *mediaFixture) node() string { return f.image() + "1" }

// espHeader starts the small volume that stands for the boot partition. Its header is the first sector.
func espHeader() []byte {
	volume := make([]byte, 4096)
	binary.LittleEndian.PutUint16(volume[11:], 512)
	binary.LittleEndian.PutUint16(volume[14:], 1)

	return volume
}

// spoil damages the boot partition at one place. The checker finds an x, and a repair sets it to zero.
func (f *mediaFixture) spoil(place int) {
	f.t.Helper()

	volume := espHeader()
	volume[place] = 'x'
	f.putBytes(f.node(), volume)
}

// offer puts another release on the medium.
func (f *mediaFixture) offer(r *release) {
	f.release, f.settings["digest"] = r, r.digest()
	f.putBytes(f.medium, r.stream(f.key))
}

// checks is a stand-in for fsck.fat that keeps a list of its calls. It repairs with zeros, and then runs more.
func (f *mediaFixture) checks(more string) {
	f.script(filepath.Join(f.dir, "fsck"), `echo "$1 ${2##*/}" >>`+filepath.Join(f.dir, "repairs")+`
case $1 in
-a) [ ! -e `+filepath.Join(f.dir, "run/esp/EFI")+` ] || [ "${2##*/}" = esp ] || [ "${2##*/}" = boot-copy ] || exit 8
    tr x '\0' <"$2" >"$2.new"; cat "$2.new" >"$2"; rm "$2.new"
    `+more+`
    exit 1 ;;
*) grep -q x "$2" || exit 0
    [ "$(head -c 512 "$2" | tr -dc x)" = "" ] || echo 'Dirty bit is set. Fs was not properly unmounted and some data may be corrupt.'
    [ "$(tail -c +513 "$2" | tr -dc x)" = "" ] || echo '/EFI/Linux/x.efi'
    exit 1 ;;
esac`)
}

func exists(path string) bool {
	_, err := os.Stat(path)

	return err == nil
}

func (f *mediaFixture) checked() string {
	calls, _ := os.ReadFile(filepath.Join(f.dir, "repairs"))
	_ = os.Remove(filepath.Join(f.dir, "repairs"))

	return strings.ReplaceAll(strings.TrimSpace(string(calls)), "\n", ", ")
}

// newRelease is a release whose boot image can be read.
func (*mediaFixture) newRelease(version string, policyKey string) *release {
	return newRelease(version).with(uki(version, policyKey))
}

// upgrade starts the media once.
func (f *mediaFixture) upgrade() error {
	f.t.Helper()

	lines := make([]string, 0, len(f.settings)+1)
	lines = append(lines, "# written by upgrade-media.sh\n")

	for key, value := range f.settings {
		lines = append(lines, key+"="+value)
	}

	f.put(f.media.settingsFile, strings.Join(lines, "\n")+"\n")
	f.screen.Reset()

	return f.media.upgrade()
}

func (f *mediaFixture) keeps(before map[int]string, changed ...int) {
	f.t.Helper()

	after := f.digests()

	for number, sum := range before {
		if len(changed) > 0 && number >= changed[0] && number <= changed[1] {
			require.NotEqual(f.t, sum, after[number], "partition %d", number)
		} else {
			require.Equal(f.t, sum, after[number], "partition %d", number)
		}
	}
}

func TestMediaUpgradesAndKeepsTheRest(t *testing.T) {
	t.Parallel()

	f := newMediaFixture(t)
	before := f.digests()
	kept, err := os.ReadFile(f.file(versionA + ".efi"))
	require.NoError(t, err)

	require.NoError(t, f.upgrade(), f.screen)
	f.keeps(before, 5, 7)

	// The old version stays confirmed and the new one has its three tries.
	require.Equal(t, []string{versionA + ".efi", versionB + "+3-0.efi"}, f.images())

	now, err := os.ReadFile(f.file(versionA + ".efi"))
	require.NoError(t, err)
	require.Equal(t, kept, now)

	loader, err := os.ReadFile(f.loader)
	require.NoError(t, err)
	require.Equal(t, "timeout 3\neditor no\n", string(loader))

	table, err := f.table(f.image())
	require.NoError(t, err)

	names := make([]string, 0, len(table))
	for _, p := range table {
		names = append(names, p.Name)
	}

	require.Equal(t, []string{
		"esp", "ArcaOS_" + versionA, "ArcaOS_" + versionA + "-verity", "ArcaOS_" + versionA + "-verity-sig",
		"ArcaOS_" + versionB, "ArcaOS_" + versionB + "-verity", "ArcaOS_" + versionB + "-verity-sig", "root", "arca-state", "arca-engine",
	}, names)

	// The new version has no record of its own of what started it.
	trial, err := os.ReadFile(filepath.Join(f.dir, "volume/arca-os2-trial.json"))
	require.NoError(t, err)
	require.JSONEq(t, `{"version":"`+versionB+`","digest":"`+f.release.digest()+`","probes":[{"kind":"network"}],"faults":["perimeter"]}`, string(trial))

	verified, err := os.ReadFile(filepath.Join(f.dir, "verified"))
	require.NoError(t, err)

	for number, version := range map[int]string{2: versionA, 5: versionB} {
		data, verity, _ := hashes(version)
		line := "verify " + f.image() + strconv.Itoa(number) + " " + f.image() + strconv.Itoa(number+1) + " " + data + verity
		require.Contains(t, string(verified), line)
	}

	uki, err := os.ReadFile(filepath.Join(f.dir, "run/transfers/90-uki.transfer"))
	require.NoError(t, err)
	require.Equal(t, "[Source]\nPath="+f.dir+"/run/staging\n[Target]\nPath="+f.dir+"/run/esp/EFI/Linux\n", string(uki))

	usr, err := os.ReadFile(filepath.Join(f.dir, "run/transfers/10-usr.transfer"))
	require.NoError(t, err)
	require.Equal(t, "[Transfer]\nProtectVersion="+versionA+"\n[Source]\nPath="+f.dir+"/run/staging\n[Target]\nPath="+f.image()+"\n", string(usr))

	require.Equal(t, "-n vda1", f.checked())
	// The promise at the end needs what the disk holds, not what the kernel remembers.
	require.Equal(t, []bool{false, true, false}, f.opened)

	require.Contains(t, f.screen.String(), "version "+versionA)
	require.Contains(t, f.screen.String(), "arca-engine")
	require.False(t, f.media.again)

	action, _ := f.media.finish(nil)
	require.Equal(t, "reboot", action)

	// Firmware may start the medium again before the new version had its chance, or while it is on trial.
	before, images := f.digests(), f.images()

	for _, name := range []string{versionB + "+3-0.efi", versionB + "+1-2.efi", versionB + ".efi"} {
		require.NoError(t, os.Rename(f.file(images[1]), f.file(name)))
		images = f.images()
		f.media.again = false
		require.NoError(t, f.upgrade())
		f.keeps(before)
		require.Equal(t, images, f.images())
		require.True(t, f.media.again)

		action, _ = f.media.finish(nil)
		require.Equal(t, "poweroff", action)
	}

	// A check changes nothing, so it ends as it was told to.
	f.media.again, f.settings["start"] = false, "check"
	require.NoError(t, f.upgrade())
	require.False(t, f.media.again)
}

// A machine with a storage pool has an eleventh partition, and may have a second drive that is one pool.
func TestMediaKeepTheStoragePools(t *testing.T) {
	t.Parallel()

	f := newMediaFixture(t)
	add := command("sfdisk", "--quiet", "--no-reread", "--append", f.image())
	add.Stdin = strings.NewReader("size=1MiB, type=linux, name=arca-pool0\n")
	require.NoError(t, add.Run())
	f.overwrite(11, []byte("LVM2 pool0"))

	data := filepath.Join(f.dir, "dev/vdb")
	require.NoError(t, os.MkdirAll(filepath.Join(f.dir, "sys/block/vdb"), 0o700))
	f.put(filepath.Join(f.dir, "sys/block/vdb/size"), "8192\n")
	f.putBytes(data, make([]byte, 4*mib))

	add = command("sfdisk", "--quiet", "--no-reread", data)
	add.Stdin = strings.NewReader("label: gpt\nsize=1MiB, type=linux, name=arca-pool1\n")
	require.NoError(t, add.Run())

	before := f.digests()
	require.Len(t, before, 11)
	pool, err := os.ReadFile(data)
	require.NoError(t, err)

	require.NoError(t, f.upgrade(), f.screen)
	f.keeps(before, 5, 7)

	after, err := os.ReadFile(data)
	require.NoError(t, err)
	require.True(t, bytes.Equal(pool, after), "the data drive changed")
}

// The media cannot run the health checks of the installed version. A new version that loses what the virtual machines need has
// to go back, unless the disk shows that it was lost before.
func TestMediaExcuseOnlyWhatTheyKnow(t *testing.T) {
	t.Parallel()

	f := newMediaFixture(t)
	require.NoError(t, f.upgrade(), f.screen)
	f.start(versionB, 3)

	known := func(fault string) error {
		_, err := f.run(nil, "known", fault)

		return err
	}
	require.NoError(t, known("perimeter"))

	for _, fault := range []string{"engine-mount", "engine-exec", "engine-nosuid", "microvm-files", "helper", "helper-answer", "kvm"} {
		f.refused(kindState, known(fault))
	}

	table, err := f.table(f.image())
	require.NoError(t, err)

	for name, test := range map[string]struct {
		header string
		shared byte
		faults []string
	}{
		"locked":      {"LUKS\xba\xbe", 0, []string{"perimeter"}},
		"intact":      {"XFSB", 4, []string{"perimeter"}},
		"old format":  {"XFSB", 0, []string{"perimeter", "engine-reflink"}},
		"lost before": {"", 0, []string{"perimeter", "engine-mount"}},
	} {
		header := make([]byte, 512)
		copy(header, test.header)
		header[215] = test.shared
		f.overwrite(10, header)
		f.media.faults = f.media.oldFaults(&state{disk: f.image(), table: table})
		require.Equal(t, test.faults, f.media.faults, name)

		record, err := json.Marshal(trial{attempt: attempt{Version: versionB, Digest: f.release.digest()}, Faults: f.media.faults})
		require.NoError(t, err)
		f.putBytes(f.outsideFile(), record)
		require.Equal(t, name == "lost before", known("engine-mount") == nil, name)
		require.Equal(t, name == "old format", known("engine-reflink") == nil, name)
		f.refused(kindState, known("microvm-files"))
	}

	// What nobody can read was not seen.
	for _, disk := range []string{f.image() + ".gone", f.media.settingsFile} {
		require.Equal(t, []string{"perimeter"}, f.media.oldFaults(&state{disk: disk, table: table}), disk)
	}
}

func TestMediaTriesAFailedVersionOnlyWhenTold(t *testing.T) {
	t.Parallel()

	f := newMediaFixture(t)
	require.NoError(t, f.upgrade(), f.screen)
	require.NoError(t, os.Rename(f.file(versionB+"+3-0.efi"), f.file(versionB+"+0-3.efi")))
	f.put(filepath.Join(f.dir, "volume/arca-os2-trial.json"), `{"version":"`+versionB+`","digest":"`+f.release.digest()+`","reason":"the network gateway does not answer"}`)

	before := f.digests()
	f.refused(kindState, f.upgrade())
	require.Contains(t, f.screen.String(), "the network gateway does not answer")
	f.keeps(before)

	f.settings["retry"] = "yes"
	f.settings["network"] = "no"
	require.NoError(t, f.upgrade(), f.screen)
	require.Equal(t, []string{versionA + ".efi", versionB + "+3-0.efi"}, f.images())

	trial, err := os.ReadFile(filepath.Join(f.dir, "volume/arca-os2-trial.json"))
	require.NoError(t, err)
	require.JSONEq(t, `{"version":"`+versionB+`","digest":"`+f.release.digest()+`","probes":[],"faults":["perimeter"]}`, string(trial))
}

func TestMediaRefusesBeforeTheFirstWrite(t *testing.T) {
	t.Parallel()

	part := func(option string, number int, value string) func(f *mediaFixture) {
		return func(f *mediaFixture) {
			require.NoError(f.t, command("sfdisk", "--quiet", "--no-reread", option, f.image(), strconv.Itoa(number), value).Run())
		}
	}
	script := func(name string, body string) func(f *mediaFixture) {
		return func(f *mediaFixture) { f.script(filepath.Join(f.dir, name), body) }
	}
	set := func(key string, value string) func(f *mediaFixture) {
		return func(f *mediaFixture) { f.settings[key] = value }
	}

	// The copy lost a file of the damaged partition, or has other content in it.
	lossy := func(name string, content string) func(f *mediaFixture) {
		return func(f *mediaFixture) {
			whole, other := filepath.Join(f.dir, "volume"), filepath.Join(f.dir, "volume/EFI/tools/drivers/disk.efi")
			require.NoError(f.t, os.MkdirAll(filepath.Dir(other), 0o700))
			f.put(other, "a driver")
			require.NoError(f.t, os.CopyFS(filepath.Join(f.dir, "copied"), os.DirFS(whole)))
			require.NoError(f.t, os.Remove(filepath.Join(f.dir, "copied", name)))

			if content != "" {
				f.put(filepath.Join(f.dir, "copied", name), content)
			}

			f.spoil(2000)
		}
	}

	for name, test := range map[string]struct {
		words  string
		change func(f *mediaFixture)
	}{
		"a partition is missing": {"partitions", func(f *mediaFixture) {
			require.NoError(f.t, command("sfdisk", "--quiet", "--no-reread", "--delete", f.image(), "6").Run())
		}},
		"no data partition yet": {"holds an installed Arca OS 2", func(f *mediaFixture) {
			require.NoError(f.t, command("sfdisk", "--quiet", "--no-reread", "--delete", f.image(), "5", "6", "7", "8", "9", "10").Run())
		}},
		"another label on the data":       {"partition 10", part("--part-label", 10, "backup")},
		"another label on a slot":         {"partition 6", part("--part-label", 6, "swap")},
		"another type of partition 9":     {"partition 9", part("--part-type", 9, slotTypes[0])},
		"another type of the ESP":         {"partition 1", part("--part-type", 1, slotTypes[0])},
		"a foreign slot":                  {"slot", part("--part-uuid", 2, "11111111-1111-1111-1111-111111111111")},
		"no TPM on this machine":          {"TPM or Secure Boot", script("image/security-mode", "exit 1")},
		"Secure Boot is off":              {"TPM or Secure Boot", script("image/secure-boot-mode", "exit 1")},
		"the installed version is broken": {"damaged", script("veritysetup", "exit 1")},
		"the ESP cannot be checked":       {"boot partition", script("fsck", "exit 4")},
		"an ESP that stays damaged after a repair": {"cannot be repaired", func(f *mediaFixture) {
			f.spoil(2000)
			f.checks(`printf x >>"$2"`)
		}},
		"an ESP that nothing can repair": {"cannot be repaired", func(f *mediaFixture) {
			f.spoil(2000)
			f.checks("exit 4")
		}},
		"no memory for a copy of the ESP": {"free space", func(f *mediaFixture) {
			f.spoil(2000)
			require.NoError(f.t, os.MkdirAll(filepath.Join(f.dir, "tmp-copy"), 0o700))
			require.NoError(f.t, os.Symlink("/dev/full", filepath.Join(f.dir, "tmp-copy/esp")))
		}},
		"a repair that costs the boot image":        {"on a copy", lossy("EFI/Linux/ArcaOS_"+versionA+".efi", "")},
		"a repair that damages the boot loader":     {"on a copy", lossy("EFI/BOOT/BOOTX64.EFI", "MZ")},
		"a repair that damages another boot loader": {"on a copy", lossy("EFI/tools/drivers/disk.efi", "MZ")},
		"a damaged kernel in the installed boot image": {"way back", func(f *mediaFixture) {
			// The end of a section, which nothing but the signature covers.
			image := signed(f.t, uki(versionA, f.policy))
			image[0x3ff] ^= 1
			f.putBytes(f.file(versionA+".efi"), image)
		}},
		"a cut boot image": {"way back", func(f *mediaFixture) {
			whole := signed(f.t, uki(versionA, f.policy))
			f.putBytes(f.file(versionA+".efi"), whole[:len(whole)-600])
		}},
		"no boot loader": {"boot loader", func(f *mediaFixture) {
			require.NoError(f.t, os.Remove(filepath.Join(f.dir, "volume/EFI/BOOT/BOOTX64.EFI")))
		}},
		"a damaged boot loader": {"boot loader", func(f *mediaFixture) {
			f.putBytes(filepath.Join(f.dir, "volume/EFI/BOOT/BOOTX64.EFI"),
				bytes.Replace(signed(f.t, petest.Unsigned()), []byte("arca test"), []byte("arca-test"), 1))
		}},
		"a slot after the tenth partition": {"partition 11", func(f *mediaFixture) {
			add := command("sfdisk", "--quiet", "--no-reread", "--append", f.image())
			add.Stdin = strings.NewReader("size=1MiB, type=" + slotTypes[0] + ", name=_empty\n")
			require.NoError(f.t, add.Run())
		}},
		"test keys nobody asked for": {"test keys", func(f *mediaFixture) { f.put(filepath.Join(f.dir, "image/ca-mode"), "test\n") }},
		"keys of unknown origin":     {"test keys", func(f *mediaFixture) { require.NoError(f.t, os.Remove(filepath.Join(f.dir, "image/ca-mode"))) }},
		"another encryption profile": {"profile", func(f *mediaFixture) {
			f.put(filepath.Join(f.dir, "usr-a/lib/arca-os2/encryption-profile"), "no-tpm2-opt-in\n")
		}},
		"another Secure Boot profile": {"profile", func(f *mediaFixture) {
			f.put(filepath.Join(f.dir, "usr-a/lib/arca-os2/secure-boot-profile"), "no-secure-boot-opt-in\n")
		}},
		"another version in the slot than its boot image says": {"boot image", func(f *mediaFixture) {
			f.put(filepath.Join(f.dir, "usr-a/lib/os-release"), "IMAGE_VERSION=\"202512010000\"\n")
		}},
		"a data volume without encryption": {"arca-engine", func(f *mediaFixture) { f.overwrite(10, make([]byte, 16384)) }},
		"a data volume for another key":    {"arca-state", func(f *mediaFixture) { f.seal(9, policyKey(f.t)) }},
		"a release with another policy key": {"another key", func(f *mediaFixture) {
			f.offer(f.newRelease(versionB, policyKey(f.t)))
		}},
		"a full ESP": {"no room", func(f *mediaFixture) {
			f.media.free = func(path string) (int64, error) {
				if strings.Contains(path, "esp") {
					return mib, nil
				}

				return 1 << 40, nil
			}
		}},
		"no confirmed version": {"no confirmed version", func(f *mediaFixture) {
			require.NoError(f.t, os.Rename(f.file(versionA+".efi"), f.file(versionA+"+2-1.efi")))
		}},
		"a boot image that cannot be read": {"boot image", func(f *mediaFixture) { f.put(f.file(versionA+".efi"), "not a program") }},
		"another disk is named":            {"disk", set("disk", "/dev/disk/by-id/other")},
		"a kernel name for the disk":       {"settings", set("disk", "/dev/vda")},
		"a wrong digest":                   {"approved", set("digest", strings.Repeat("0", 64))},
		"another channel":                  {"channel", set("channel", "testing")},
		"an unknown setting":               {"settings", set("target", "all")},
		"an impossible value":              {"settings", set("start", "yes")},
		"no version":                       {"settings", func(f *mediaFixture) { delete(f.settings, "version") }},
		"an address without a card":        {"settings", set("address", "192.0.2.4/24")},
		"no release on the medium":         {"release", func(f *mediaFixture) { require.NoError(f.t, os.Remove(f.medium)) }},
		"another key signed the release": {"not signed", func(f *mediaFixture) {
			_, foreign, err := ed25519.GenerateKey(rand.Reader)
			require.NoError(f.t, err)
			f.putBytes(f.medium, f.release.stream(foreign))
		}},
		"a cut release": {"ended", func(f *mediaFixture) {
			stream := f.release.stream(f.key)
			f.putBytes(f.medium, stream[:len(stream)-100])
		}},
		"an older release": {"not newer", func(f *mediaFixture) {
			f.release = f.newRelease("202512310000", f.policy)
			f.settings["version"], f.settings["digest"] = "202512310000", f.release.digest()
			f.putBytes(filepath.Join(filepath.Dir(f.medium), "ArcaOS_202512310000.release"), f.release.stream(f.key))
		}},
		"two installed disks": {"more than one", func(f *mediaFixture) { f.secondDisk() }},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			f := newMediaFixture(t)
			test.change(f)

			before, images := f.digests(), f.images()
			whole, err := os.ReadFile(f.image())
			require.NoError(t, err)

			node, err := os.ReadFile(f.node())
			require.NoError(t, err)

			err = f.upgrade()
			require.Error(t, err)
			require.Contains(t, err.Error(), test.words)
			require.NotContains(t, f.checked(), "-a vda1")

			untouched, err := os.ReadFile(f.node())
			require.NoError(t, err)
			require.True(t, bytes.Equal(node, untouched), "the boot partition changed")

			after, err := os.ReadFile(f.image())
			require.NoError(t, err)
			require.True(t, bytes.Equal(whole, after), "the disk changed")
			f.keeps(before)
			require.Equal(t, images, f.images())
			require.NoFileExists(t, f.calls)
			require.NoFileExists(t, filepath.Join(f.dir, "volume/arca-os2-trial.json"))

			loader, err := os.ReadFile(f.loader)
			require.NoError(t, err)
			require.Contains(t, string(loader), "default ArcaOS_*")
		})
	}
}

// secondDisk adds a copy of the installed disk.
func (f *mediaFixture) secondDisk() {
	content, err := os.ReadFile(f.image())
	require.NoError(f.t, err)
	f.putBytes(filepath.Join(f.dir, "dev/vdb"), content)
	require.NoError(f.t, os.MkdirAll(filepath.Join(f.dir, "sys/block/vdb"), 0o700))
	f.put(filepath.Join(f.dir, "sys/block/vdb/size"), "81920\n")
}

func TestMediaTakesTheNamedDiskOfTwo(t *testing.T) {
	t.Parallel()

	f := newMediaFixture(t)
	f.secondDisk()

	other, err := os.ReadFile(filepath.Join(f.dir, "dev/vdb"))
	require.NoError(t, err)

	require.NoError(t, os.MkdirAll(filepath.Join(f.dir, "dev/disk/by-id"), 0o700))
	require.NoError(t, os.Symlink("../../vda", filepath.Join(f.dir, "dev/disk/by-id/nvme-EXAMPLE")))
	f.settings["disk"] = "/dev/disk/by-id/nvme-EXAMPLE"
	require.NoError(t, f.upgrade(), f.screen)
	require.Contains(t, f.images(), versionB+"+3-0.efi")

	after, err := os.ReadFile(filepath.Join(f.dir, "dev/vdb"))
	require.NoError(t, err)
	require.True(t, bytes.Equal(other, after))
}

func TestMediaAsksUnlessToldNotTo(t *testing.T) {
	t.Parallel()

	f := newMediaFixture(t)
	before := f.digests()

	f.settings["start"] = "check"
	require.NoError(t, f.upgrade())
	f.keeps(before)
	require.Contains(t, f.screen.String(), "arca-engine")

	delete(f.settings, "start")

	for _, answer := range []string{"", "yes", "UPGRADE"} {
		go func() { f.media.answers <- answer }()

		err := f.upgrade()
		if answer != "UPGRADE" {
			f.refused(kindInput, err)
			f.keeps(before)

			continue
		}

		require.NoError(t, err)
		f.keeps(before, 5, 7)
	}
}

func TestMediaStartsOverAfterACut(t *testing.T) {
	t.Parallel()

	f := newMediaFixture(t)
	before := f.digests()
	f.writer("exit 9")
	f.refused(kindInternal, f.upgrade())
	require.Equal(t, []string{versionA + ".efi"}, f.images())

	after := f.digests()
	for _, number := range []int{1, 2, 3, 4, 8, 9, 10} {
		require.Equal(t, before[number], after[number], "partition %d", number)
	}

	f.writer("")
	require.NoError(t, f.upgrade(), f.screen)
	require.Equal(t, []string{versionA + ".efi", versionB + "+3-0.efi"}, f.images())
}

func TestMediaDoesNotArmASlotThatReadsBackWrong(t *testing.T) {
	t.Parallel()

	f := newMediaFixture(t)
	f.script(f.media.veritysetup, `case "$2" in *5) exit 1 ;; esac`)
	f.refused(kindInternal, f.upgrade())
	require.Equal(t, []string{versionA + ".efi"}, f.images())
}

// The way to a remote server is slow and breaks off, so nothing may start from the beginning again.
func TestMediaFetchesTheRelease(t *testing.T) {
	t.Parallel()

	f := newMediaFixture(t)
	stream := f.release.stream(f.key)
	ranges := []string{}

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ranges = append(ranges, r.Header.Get("Range"))
		rest := stream

		switch len(ranges) {
		case 1: // A server that breaks off.
			w.Header().Set("Content-Length", strconv.Itoa(len(rest)))
			_, _ = w.Write(rest[:1000])
			w.(http.Flusher).Flush() //nolint:forcetypeassert
			panic(http.ErrAbortHandler)
		case 2: // One that goes on, and breaks off again.
			w.Header().Set("Content-Length", strconv.Itoa(len(rest)-1000))
			w.WriteHeader(http.StatusPartialContent)
			_, _ = w.Write(rest[1000:3000])
			w.(http.Flusher).Flush() //nolint:forcetypeassert
			panic(http.ErrAbortHandler)
		default: // One that knows no ranges.
			_, _ = w.Write(rest)
		}
	}))

	defer server.Close()

	require.NoError(t, os.Remove(f.medium))
	f.settings["release"] = server.URL + "/ArcaOS.release"
	f.settings["address"], f.settings["gateway"], f.settings["card"] = "192.0.2.4/24", "192.0.2.1", "02:00:00:00:00:01"
	require.NoError(t, f.upgrade(), f.screen)
	require.Equal(t, []string{"", "bytes=1000-", "bytes=3000-"}, ranges)
	require.Equal(t, []string{versionA + ".efi", versionB + "+3-0.efi"}, f.images())

	network, err := os.ReadFile(filepath.Join(f.dir, "run/network/05-arca-upgrade.network"))
	require.NoError(t, err)
	require.Equal(t, "[Match]\nMACAddress=02:00:00:00:00:01\n\n[Network]\nAddress=192.0.2.4/24\nGateway=192.0.2.1\n", string(network))
}

// A virtual CD can go away and come back as another device. Once the release is checked, it is not needed any more.
func TestMediaOutlivesItsMedium(t *testing.T) {
	t.Parallel()

	f := newMediaFixture(t)
	stream := f.release.stream(f.key)
	starts := []int64{}
	closed := filepath.Join(f.dir, "closed")
	f.media.openMedium = func(_ string, offset int64) (io.ReadCloser, error) {
		starts = append(starts, offset)
		if len(starts) == 2 {
			return nil, os.ErrNotExist
		}

		require.NoError(t, os.RemoveAll(closed))

		rest := io.Reader(bytes.NewReader(stream[offset:]))
		if len(starts) == 1 {
			rest = io.MultiReader(io.LimitReader(rest, 2000), iotest.ErrReader(syscall.EIO))
		}

		return struct {
			io.Reader
			io.Closer
		}{rest, closer(func() { f.put(closed, "") })}, nil
	}
	f.writer("[ -e " + closed + " ] || exit 9")

	require.NoError(t, f.upgrade(), f.screen)
	require.Equal(t, []int64{0, 2000, 2000}, starts)
}

// closer runs a function when a reader is closed.
type closer func()

func (c closer) Close() error {
	c()

	return nil
}

// An image before this one never repairs its boot partition, so the media do, but only where a write needs it, only after
// every other check, and only after a look at the result on a copy.
func TestMediaRepairOnlyWhatAWriteNeeds(t *testing.T) {
	t.Parallel()

	for name, test := range map[string]struct {
		place  int
		repair bool
	}{
		"not closed":            {65, false},
		"the end of the header": {511, false},
		"the start of a table":  {512, true},
		"the end of the volume": {4095, true},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			f := newMediaFixture(t)
			f.spoil(test.place)

			f.settings["start"] = "check"
			require.NoError(t, f.upgrade(), f.screen)
			require.Equal(t, test.repair, strings.Contains(f.screen.String(), "The boot partition is damaged"))

			// Nothing at all is written to a partition that needs a repair.
			report := filepath.Join(f.dir, "volume/arca-upgrade.txt")
			f.media.report()
			require.Equal(t, test.repair, !exists(report))

			fitting := f.release
			f.settings["start"] = "auto"
			f.offer(f.newRelease(versionB, policyKey(t)))
			require.ErrorContains(t, f.upgrade(), "another key")

			look, repair := "-n vda1", ""
			if test.repair {
				look, repair = "-n vda1, -a esp, -n esp", ", -a vda1, -n vda1"
			}

			require.Equal(t, look+", "+look, f.checked())

			f.offer(fitting)
			require.NoError(t, f.upgrade(), f.screen)
			require.Equal(t, []string{versionA + ".efi", versionB + "+3-0.efi"}, f.images())
			require.Equal(t, look+repair, f.checked())

			_ = os.Remove(report)

			f.media.report()
			require.FileExists(t, report)
		})
	}
}

// A repair or a write that changes a boot file must never be followed by the promise that the old version starts again.
func TestMediaPromiseOnlyWhatTheyReadBack(t *testing.T) {
	t.Parallel()

	for _, name := range []string{"EFI/Linux/ArcaOS_" + versionA + ".efi", "EFI/BOOT/BOOTX64.EFI"} {
		f := newMediaFixture(t)
		damage := "printf x | dd of=" + filepath.Join(f.dir, "volume", name) + " bs=1 seek=1100 conv=notrunc status=none"

		// The copy came out right, and the disk did not.
		f.spoil(2000)
		f.checks(`[ "${2##*/}" = esp ] || ` + damage)
		require.ErrorContains(t, f.upgrade(), "not what they were")
		require.NoFileExists(t, f.calls)
		require.Equal(t, []string{versionA + ".efi"}, f.images())

		f = newMediaFixture(t)
		f.writer("printf x | dd of=" + filepath.Join(f.dir, "volume", name) + " bs=1 seek=1100 conv=notrunc status=none")
		require.ErrorContains(t, f.upgrade(), "no way back")
		require.NotContains(t, f.screen.String(), "DONE")
		require.Equal(t, []string{versionA + ".efi", versionB + "+3-0.efi"}, f.images())
	}

	// A cut in a rename left two names, and the repair empties the one that counts.
	f := newMediaFixture(t)
	image, err := os.ReadFile(f.file(versionA + ".efi"))
	require.NoError(t, err)
	f.putBytes(f.file(versionA+"+2-1.efi"), image)
	f.spoil(2000)
	f.checks(`[ "${2##*/}" = esp ] || : >` + f.file(versionA+".efi"))
	require.NoError(t, f.upgrade(), f.screen)
	require.Equal(t, []string{versionA + ".efi", versionB + "+3-0.efi"}, f.images())
	require.Equal(t, int64(len(image)), sizeOf(f.file(versionA+".efi")))

	// A repair that brings back a boot image that the checks did not see.
	f = newMediaFixture(t)
	f.spoil(2000)
	f.checks(`[ "${2##*/}" = esp ] || cp ` + f.file(versionA+".efi") + " " + f.file("202512010000.efi"))
	require.ErrorContains(t, f.upgrade(), "the disk changed during the checks")
	require.NoFileExists(t, f.calls)
}

func TestContentCountsAndNotTheNameOfABootImage(t *testing.T) {
	t.Parallel()

	kept := map[string]string{espInstalled: "a", espArmed: "b", espWritten: "b", espLoader: "c", espSystemd: "c"}

	for name, test := range map[string]struct {
		want  bool
		files map[string]string
	}{
		"the same":                       {true, kept},
		"one of two names":               {true, map[string]string{espInstalled: "a", espWritten: "b", espLoader: "c", espSystemd: "c"}},
		"a new name":                     {true, map[string]string{espAside: "a", espCounted: "b", espLoader: "c", espSystemd: "c"}},
		"a lost image":                   {false, map[string]string{espInstalled: "a", espLoader: "c", espSystemd: "c"}},
		"another content":                {false, map[string]string{espInstalled: "x", espArmed: "b", espLoader: "c", espSystemd: "c"}},
		"the content of another one":     {false, map[string]string{espInstalled: "b", espArmed: "a", espLoader: "c", espSystemd: "c"}},
		"a loader only at another place": {false, map[string]string{espInstalled: "a", espArmed: "b", espSystemd: "c"}},
	} {
		require.Equal(t, test.want, keeps(test.files, kept), name)
	}

	require.False(t, keeps(kept, nil), "nothing was read, so nothing is proven")
}

func TestTheBootPartitionWritesANewNameFirst(t *testing.T) {
	t.Parallel()

	for _, write := range []bool{true, false} {
		require.Contains(t, strings.Split(mountOptions("vfat", write), ","), "dirsync")
	}
}

// Only the writer's own name for an image that nothing starts yet makes that image one that may go.
func TestOnlyAnUnfinishedImageMayGo(t *testing.T) {
	t.Parallel()

	const rest = "EFI/Linux/.#sysupdateArcaOS_" + versionB

	for name, test := range map[string]struct {
		image, rest, content string
		gone                 bool
	}{
		"no running image":     {espWritten, espWriting, "new", false},
		"the writer's name":    {espWritten, espWriting, "new", true},
		"another content":      {espWritten, espWriting, "half", false},
		"an armed image":       {espArmed, rest + "+3-0.efi0123456789abcdef", "new", false},
		"a confirmed image":    {espConfirmed, rest + ".efi0123456789abcdef", "new", false},
		"an armed image, rest": {espArmed, espWriting, "new", false},
		"a short number":       {espWritten, rest + "+0-0.efi0123", "new", false},
		"a longer name":        {espWritten, espWriting + "0", "new", false},
		"another writer":       {espWritten, "EFI/Linux/.#updateArcaOS_" + versionB + "+0-0.efi0123456789abcdef", "new", false},
		"the running version":  {"EFI/Linux/ArcaOS_" + versionA + "+0-0.efi", "EFI/Linux/.#sysupdateArcaOS_" + versionA + "+0-0.efi0123456789abcdef", "new", false},
	} {
		root := t.TempDir()
		require.NoError(t, os.MkdirAll(filepath.Join(root, espFolder), 0o700))
		require.NoError(t, os.WriteFile(filepath.Join(root, test.image), []byte("new"), 0o600))
		require.NoError(t, os.WriteFile(filepath.Join(root, test.rest), []byte(test.content), 0o600))

		if name != "no running image" {
			require.NoError(t, os.WriteFile(filepath.Join(root, espInstalled), []byte("old"), 0o600))
		}

		b := &bootVolume{}
		b.kept = b.bootFiles(root, "")
		require.Contains(t, b.kept, test.image, name)
		b.forgetUnfinished(root, versionA)
		require.Equal(t, test.gone, b.kept[test.image] == "", name)
	}
}

// A line that nobody knows means a repair, which is tried on a copy first.
func TestMediaKnowHarmlessLines(t *testing.T) {
	t.Parallel()

	for line, want := range map[string]bool{
		"": true, "fsck.fat 4.2 (2021-01-31)": true, "  65:01/00": true, "  65:00/01": true, "/dev/nvme0n1p1: 23 files, 53302/261600 clusters": true,
		"Free cluster summary wrong (208298 vs. really 208297)": true, "Leaving filesystem unchanged.": true,
		"  65:01/00, 90:00/01": false, "  3:4d/6d": false, "/EFI/BOOT/BOOTX64.EFI": false, "Reclaimed 1 unused cluster (4096 bytes).": false,
		"FATs differ but appear to be intact.": false, "  Contains a free cluster (5). Assuming EOF.": false,
	} {
		require.Equal(t, want, harmless.MatchString(line), line)
	}
}

// espVolume is a real boot partition with the files of an installed machine, for the real fsck.fat.
type espVolume struct {
	*bootVolume

	t        *testing.T
	machine  *machine
	contents map[string][]byte
	// names are the boot files on it when it was opened for writing, with their sizes.
	names map[string]int64
	// moments are the volume before a new boot image, and at each step of an update.
	moments  [][]byte
	clusters map[string]int
	folders  []int
	table    int
	size     int
	used     int
}

const (
	espFolder    = "EFI/Linux/"
	espInstalled = "EFI/Linux/ArcaOS_" + versionA + ".efi"
	espWritten   = "EFI/Linux/ArcaOS_" + versionB + "+0-0.efi"
	espWriting   = "EFI/Linux/.#sysupdateArcaOS_" + versionB + "+0-0.efi0123456789abcdef"
	espArmed     = "EFI/Linux/ArcaOS_" + versionB + "+3-0.efi"
	espCounted   = "EFI/Linux/ArcaOS_" + versionB + "+2-1.efi"
	espConfirmed = "EFI/Linux/ArcaOS_" + versionB + ".efi"
	espAside     = "EFI/Linux/ArcaOS_" + versionA + "+0.efi"
	espLoader    = "EFI/BOOT/BOOTX64.EFI"
	espSystemd   = "EFI/systemd/systemd-bootx64.efi"
	espSort      = "loader/entries.srel"
)

var espNames = []string{espInstalled, espWriting, espWritten, espArmed, espCounted, espConfirmed, espAside, espLoader, espSystemd}

func (v *espVolume) run(name string, args ...string) {
	v.t.Helper()

	out, err := command(name, args...).CombinedOutput()
	require.NoError(v.t, err, string(out))
}

func newESPVolume(t *testing.T) *espVolume {
	t.Helper()

	dir := t.TempDir()
	v := &espVolume{t: t, contents: map[string][]byte{}, clusters: map[string]int{}}
	v.bootVolume = &bootVolume{
		fsck: "/usr/sbin/fsck.fat", run: filepath.Join(dir, "run"), node: filepath.Join(dir, "esp"), readCopy: readFAT, mount: v.mount, unmount: v.unmount,
	}
	v.machine = &machine{
		records: filepath.Join(dir, "records"), trouble: filepath.Join(dir, "trouble"), log: filepath.Join(dir, "log"),
		osRelease: filepath.Join(dir, "os-release"),
		flush:     func(string) error { return nil }, place: func(string) int { return 0 },
	}
	require.NoError(t, os.WriteFile(v.machine.osRelease, []byte("IMAGE_VERSION="+versionA+"\n"), 0o600))
	v.store(nil)
	v.run("/usr/sbin/mkfs.fat", "-F", "32", "-s", "1", v.node)
	v.run("mmd", "-i", v.node, "::/EFI", "::/EFI/Linux", "::/EFI/BOOT", "::/EFI/systemd", "::/loader")

	write := func(name string, size int) {
		v.contents[name] = make([]byte, size)
		_, err := rand.Read(v.contents[name])
		require.NoError(t, err)
		require.NoError(t, os.WriteFile(filepath.Join(dir, "file"), v.contents[name], 0o600))
		v.run("mcopy", "-i", v.node, filepath.Join(dir, "file"), "::/"+name)
		v.moments = append(v.moments, v.load())
	}

	write(espSort, 6)
	write(espLoader, 9<<10)
	write(espSystemd, 9<<10)
	write(espInstalled, 20<<10)

	v.moments = v.moments[len(v.moments)-1:]

	write(espWritten, 20<<10)
	v.run("mren", "-i", v.node, "::/"+espWritten, "::/"+espArmed)
	v.moments = append(v.moments, v.load())

	volume := v.moments[1]
	v.table = int(binary.LittleEndian.Uint16(volume[14:])) * 512
	v.size = int(binary.LittleEndian.Uint32(volume[36:])) * 512
	data := v.table + 2*v.size

	for name, content := range v.contents {
		v.clusters[name] = 2 + (bytes.Index(volume, content)-data)/512
		v.used = max(v.used, v.clusters[name]+len(content)/512)
	}

	v.folders = []int{data}

	for place := data; place < data+512*v.used; place += 512 {
		if bytes.HasPrefix(volume[place:], []byte(".          ")) {
			v.folders = append(v.folders, place)
		}
	}

	return v
}

func (v *espVolume) mount(_ string, source string, target string, write bool) error {
	v.names = map[string]int64{}

	for _, name := range espNames {
		path := filepath.Join(target, name)

		err := os.MkdirAll(filepath.Dir(path), 0o700)
		if err != nil {
			return err
		}

		// Damage can lead in circles, or end in half a file.
		if command("timeout", "5", "mcopy", "-n", "-i", source, "::/"+name, path).Run() != nil {
			_ = os.Remove(path)
		} else if write {
			v.names[name] = sizeOf(path)
		}
	}

	return nil
}

func sizeOf(path string) int64 {
	info, err := os.Stat(path)
	if err != nil {
		return -1
	}

	return info.Size()
}

// unmount brings the names in the folder to the volume, if it was open for writing. Only a rename makes a new one here.
func (v *espVolume) unmount(target string) error {
	var gone, added []string

	for _, name := range espNames {
		before, was := v.names[name]
		now := sizeOf(filepath.Join(target, name))

		if len(v.names) == 0 || was && now == before {
			continue
		}

		if was {
			gone = append(gone, name)
		}

		if now >= 0 {
			added = append(added, name)
		}
	}

	// A name that is on both lists was empty and is taken over.
	for _, name := range gone {
		if slices.Contains(added, name) || len(added) == 0 {
			v.run("mdel", "-i", v.node, "::/"+name)
		}
	}

	for _, name := range gone {
		if len(added) > 0 && !slices.Contains(added, name) {
			v.run("mren", "-i", v.node, "::/"+name, "::/"+added[0])
			added = added[1:]
		}
	}

	require.Empty(v.t, added)

	return os.RemoveAll(target)
}

// store writes the start of the volume, which has everything on it. load reads it.
func (v *espVolume) store(volume []byte) {
	require.NoError(v.t, os.WriteFile(v.node, volume, 0o600))
	require.NoError(v.t, os.Truncate(v.node, 40<<20))
}

func (v *espVolume) load() []byte {
	file, err := os.Open(v.node)
	require.NoError(v.t, err)

	defer func() { _ = file.Close() }()

	volume, err := io.ReadAll(io.LimitReader(file, 1<<20))
	require.NoError(v.t, err)

	return volume
}

// link gives a block another next one. The files lie in one piece each.
func (v *espVolume) link(volume []byte, cluster int, next int, tables ...int) {
	for _, table := range tables {
		binary.LittleEndian.PutUint32(volume[v.table+table*v.size+4*cluster:], uint32(next)) //nolint:gosec
	}
}

// whole says whether every boot file reads back.
func (v *espVolume) whole() bool {
	folder := filepath.Join(v.bootVolume.run, "look")
	require.NoError(v.t, v.attach("vfat", v.node, folder, false))

	defer func() { require.NoError(v.t, v.detach(folder)) }()

	v.kept = v.bootFiles(folder, versionA)

	for _, name := range []string{espInstalled, espLoader, espSystemd} {
		content, _ := os.ReadFile(filepath.Join(folder, name))
		if !bytes.Equal(content, v.contents[name]) {
			return false
		}
	}

	return true
}

// decide returns what the media do about a volume, and proves that no boot file is lost by it, now or at the next start.
func (v *espVolume) decide(volume []byte, name string) string {
	v.t.Helper()
	v.store(volume)

	if !v.whole() {
		return "lost before"
	}

	var err error

	v.broken, err = v.examine(v.t.Context(), v.node)
	if err != nil {
		return "refused"
	}

	found := v.broken
	if found {
		err = v.rehearse(v.t.Context(), filepath.Join(v.t.TempDir(), "copy"), versionA)
	}

	require.Empty(v.t, v.mounted)
	require.True(v.t, bytes.Equal(volume, v.load()), "%s: the check changed the partition", name)

	switch {
	case err != nil:
		return "refused"
	case !found:
		// The writer adds a boot image, and one day somebody repairs the partition.
		v.run("mcopy", "-D", "o", "-i", v.node, filepath.Join(filepath.Dir(v.node), "file"), "::/EFI/Linux/new.efi")
		require.True(v.t, v.whole(), "%s: a write without a repair costs a boot file", name)
		require.NoError(v.t, v.mend(v.t.Context(), v.node))
		require.True(v.t, v.whole(), "%s: a later repair costs a boot file", name)

		return "written"
	default:
		require.NoError(v.t, v.mend(v.t.Context(), v.node))
		require.True(v.t, v.whole(), "%s: the repair costs a boot file", name)

		return "repaired"
	}
}

// cut returns the volume after a power cut in a repair: only some of the changed sectors are on the disk.
func cut(before []byte, after []byte, stored func(sector int) bool) []byte {
	volume := bytes.Clone(before)

	for sector := range len(volume) / 512 {
		if stored(sector) {
			copy(volume[sector*512:(sector+1)*512], after[sector*512:])
		}
	}

	return volume
}

// start is the check of an installed version. It says whether the check left the partition alone because of the damage.
func (v *espVolume) start(volume []byte, name string) bool {
	v.t.Helper()
	v.store(volume)

	before := v.files()

	// Only a new image that has its writer's name too may go.
	writing := filepath.Join(v.t.TempDir(), "writing")
	if command("timeout", "5", "mcopy", "-n", "-i", v.node, "::/"+espWriting, writing).Run() == nil {
		digest, err := digestOf(writing)
		require.NoError(v.t, err)

		if before[espWritten] == digest {
			delete(before, espWritten)
		}
	}

	require.NoError(v.t, v.machine.checkBoot(v.bootVolume, time.Minute))
	require.Empty(v.t, v.mounted)

	alone := exists(v.machine.trouble)
	if alone {
		require.True(v.t, bytes.Equal(volume, v.load()), "%s: the partition changed", name)
	}

	after := v.files()
	require.True(v.t, len(before) == 0 || keeps(after, before), "%s: the start costs a boot file: %v, %v", name, before, after)

	return alone
}

func (v *espVolume) files() map[string]string {
	folder := filepath.Join(v.bootVolume.run, "files")
	require.NoError(v.t, v.attach("vfat", v.node, folder, false))

	defer func() { require.NoError(v.t, v.detach(folder)) }()

	return v.bootFiles(folder, "")
}

func (v *espVolume) firstBlock(name string) int {
	out, err := command("mshowfat", "-i", v.node, "::/"+name).Output()
	require.NoError(v.t, err)

	first, err := strconv.Atoi(regexp.MustCompile(`<([0-9]+)`).FindStringSubmatch(string(out))[1])
	require.NoError(v.t, err)

	return first
}

// records returns where the entries of the folder with the boot images are, in their order. It can have more than one block.
func (v *espVolume) records(volume []byte) []int {
	var places []int

	folder := bytes.Index(volume, []byte("LINUX      \x10"))
	require.Positive(v.t, folder)

	for block := int(binary.LittleEndian.Uint16(volume[folder+26:])); block < 0x0ffffff8; {
		for at := range 16 {
			places = append(places, v.table+2*v.size+(block-2)*512+at*32)
		}

		block = int(binary.LittleEndian.Uint32(volume[v.table+4*block:]))
	}

	return places
}

// entry returns which of the records names this first block and this size.
func (v *espVolume) entry(volume []byte, records []int, first int, size int) int {
	i := slices.IndexFunc(records, func(at int) bool {
		entry := volume[at:]

		return entry[11] == 0x20 && entry[0] != 0xe5 && int(binary.LittleEndian.Uint16(entry[26:])) == first && int(binary.LittleEndian.Uint32(entry[28:])) == size
	})
	require.GreaterOrEqual(v.t, i, 0)

	return i
}

// renamed returns the volume at each step of a rename by the kernel: the new name is empty, then it has the content too, and
// then the old one goes. A name that exists already is taken over.
func (v *espVolume) renamed(volume []byte, from string, to string) [][]byte {
	v.store(volume)

	size := len(v.contents[from])
	first := v.firstBlock(from)

	if command("mdir", "-i", v.node, "::/"+to).Run() == nil {
		v.run("mdel", "-i", v.node, "::/"+to)
	}

	empty := filepath.Join(v.t.TempDir(), "empty")
	require.NoError(v.t, os.WriteFile(empty, nil, 0o600))
	v.run("mcopy", "-i", v.node, empty, "::/"+to)

	steps := [][]byte{v.load(), nil, nil}
	steps[1] = bytes.Clone(steps[0])
	records := v.records(steps[1])
	old := v.entry(steps[1], records, first, size)
	entry := v.entry(steps[1], records, 0, 0)
	copy(steps[1][records[entry]+26:], steps[1][records[old]+26:records[old]+32])

	steps[2] = bytes.Clone(steps[1])
	for i := old; i == old || i >= 0 && steps[2][records[i]+11] == 0x0f && steps[2][records[i]] != 0xe5; i-- {
		steps[2][records[i]] = 0xe5
	}

	v.contents[to] = v.contents[from]

	return steps
}

// updateStep is a rename, and the name that counts when a cut leaves both.
type updateStep struct{ from, to, both string }

// waiting are the boot files before the rename. What the writer has not finished is none.
func (s updateStep) waiting() []string {
	if s.from == espWriting {
		return nil
	}

	return []string{s.from}
}

// Whatever a power cut leaves of the steps of an update, the next start repairs it, and each image has one name again. The
// steps are those of systemd-sysupdate 257, which writes an image under a name of its own first, and then those of this helper.
func TestAStartRepairsEveryCut(t *testing.T) {
	t.Parallel()

	// The kernel takes the first free place in the folder, so the new name can come before the old one or after it, and fsck.fat
	// empties the second one.
	for _, order := range []string{"no free place", "a free place"} {
		t.Run(order, func(t *testing.T) {
			t.Parallel()

			v := newESPVolume(t)
			volume := v.moments[0]
			image := filepath.Join(filepath.Dir(v.node), "file")

			check := func(state []byte, name string, kept ...string) {
				name = order + ", " + name
				require.False(t, v.start(state, name), "%s: left alone", name)

				broken, err := v.examine(t.Context(), v.node)
				require.NoError(t, err)
				require.False(t, broken, "%s: not repaired", name)

				versions := map[string]bool{}

				files := v.files()
				for file := range files {
					if strings.HasPrefix(file, espFolder) {
						version := entryPattern.FindStringSubmatch(filepath.Base(file))[1]
						require.False(t, versions[version], "%s: two names", name)

						versions[version] = true
					}
				}

				for _, file := range kept {
					require.Contains(t, files, file, name)
				}

				// The next update removes what is left of this one, and writes its own.
				for _, file := range []string{espWriting, espWritten} {
					if command("mdir", "-i", v.node, "::/"+file).Run() == nil {
						v.run("mdel", "-i", v.node, "::/"+file)
					}
				}

				v.run("mcopy", "-i", v.node, image, "::/"+espWriting)

				broken, err = v.examine(t.Context(), v.node)
				require.NoError(t, err)
				require.False(t, broken, "%s: the next update writes on damage", name)
				delete(files, espWritten)
				require.True(t, keeps(v.files(), files), "%s: the next update costs a boot file", name)
			}

			// Any part of a step can be on the disk.
			between := func(before []byte, after []byte, name string, kept ...string) {
				for sector := range len(before) / 512 {
					if !bytes.Equal(before[sector*512:(sector+1)*512], after[sector*512:(sector+1)*512]) {
						check(cut(before, after, func(s int) bool { return s <= sector }), fmt.Sprintf("%s, up to sector %d", name, sector), kept...)
						check(cut(before, after, func(s int) bool { return s >= sector }), fmt.Sprintf("%s, from sector %d", name, sector), kept...)
					}
				}
			}

			v.store(volume)

			if order == "a free place" {
				v.run("mcopy", "-i", v.node, image, "::/"+espConfirmed)
				v.run("mcopy", "-i", v.node, image, "::/"+espArmed)
				v.run("mcopy", "-i", v.node, image, "::/"+espWriting)
				v.run("mdel", "-i", v.node, "::/"+espArmed)
				v.run("mdel", "-i", v.node, "::/"+espConfirmed)
			} else {
				v.run("mcopy", "-i", v.node, image, "::/"+espWriting)
				between(volume, v.load(), "a new image", espInstalled)
				v.store(volume)
				v.run("mcopy", "-i", v.node, image, "::/"+espWriting)
			}

			volume = v.load()
			v.contents[espWriting] = v.contents[espWritten]

			for _, step := range []updateStep{
				{espWriting, espWritten, espInstalled},
				{espWritten, espArmed, espArmed},
				{espArmed, espCounted, espArmed},
				{espCounted, espConfirmed, espConfirmed},
				{espInstalled, espAside, espInstalled},
				{espAside, espInstalled, espInstalled},
			} {
				steps := v.renamed(volume, step.from, step.to)
				name := filepath.Base(step.from) + " to " + filepath.Base(step.to)
				between(volume, steps[0], name+", the empty name")
				check(steps[0], name+", the new name is empty", step.waiting()...)
				between(steps[0], steps[1], name+", the content")
				check(steps[1], name+", both names", step.both)
				between(steps[1], steps[2], name+", the old name goes")
				check(steps[2], name, step.to)
				volume = steps[2]
			}

			v.store(volume)
			v.run("mdel", "-i", v.node, "::/"+espInstalled)
			between(volume, v.load(), "the old version goes", espConfirmed)
		})
	}
}

func TestMediaRepairLosesNoBootFile(t *testing.T) {
	t.Parallel()

	v := newESPVolume(t)
	require.Equal(t, "written", v.decide(v.moments[1], "intact"))

	for name, test := range map[string]struct {
		want string
		harm func(volume []byte)
	}{
		// fsck.fat names only the small file here, and frees the blocks of the other one.
		"a small file runs into the boot loader":    {"refused", func(volume []byte) { v.link(volume, v.clusters[espSort], v.clusters[espLoader]+3, 0, 1) }},
		"a small file runs into systemd-boot":       {"refused", func(volume []byte) { v.link(volume, v.clusters[espSort], v.clusters[espSystemd]+3, 0, 1) }},
		"a small file runs into the installed one":  {"refused", func(volume []byte) { v.link(volume, v.clusters[espSort], v.clusters[espInstalled]+3, 0, 1) }},
		"a small file runs into the new boot image": {"repaired", func(volume []byte) { v.link(volume, v.clusters[espSort], v.clusters[espWritten]+3, 0, 1) }},
		"a cut chain":                   {"lost before", func(volume []byte) { v.link(volume, v.clusters[espInstalled]+1, 0x0fffffff, 0, 1) }},
		"a folder that is none":         {"lost before", func(volume []byte) { volume[bytes.Index(volume, []byte("LINUX      \x10"))+11] = 0x20 }},
		"a chain into a stranger":       {"lost before", func(volume []byte) { v.link(volume, v.clusters[espLoader]+1, v.clusters[espWritten]+2, 0, 1) }},
		"not closed":                    {"written", func(volume []byte) { volume[65] |= 1 }},
		"another number of free blocks": {"written", func(volume []byte) { volume[512+488]++ }},
		"blocks of no file":             {"repaired", func(volume []byte) { v.link(volume, v.used+9, 0x0fffffff, 0, 1) }},
		"a half file":                   {"repaired", func(volume []byte) { v.link(volume, v.clusters[espWritten]+1, 0x0fffffff, 0, 1) }},
		"a free block":                  {"repaired", func(volume []byte) { v.link(volume, v.clusters[espWritten]+1, 0, 0, 1) }},
		"a lost second table":           {"repaired", func(volume []byte) { v.link(volume, v.clusters[espWritten], 0, 1) }},
	} {
		volume := bytes.Clone(v.moments[1])
		test.harm(volume)
		require.Equal(t, test.want, v.decide(volume, name), name)

		if test.want != "lost before" {
			// An installed version keeps the other boot images too.
			require.Equal(t, test.want == "refused" || strings.HasSuffix(name, "the new boot image"), v.start(volume, name), name)
			v.decide(volume, name)
		}

		if test.want != "repaired" {
			continue
		}

		// A power cut after any sector of the repair, in both orders. The media start again and come to an end.
		after := v.load()

		for sector := range len(volume) / 512 {
			if bytes.Equal(volume[sector*512:(sector+1)*512], after[sector*512:(sector+1)*512]) {
				continue
			}

			for _, half := range [][]byte{
				cut(volume, after, func(s int) bool { return s <= sector }), cut(volume, after, func(s int) bool { return s >= sector }),
			} {
				require.Contains(t, []string{"written", "repaired"}, v.decide(half, name), "%s, cut at sector %d", name, sector)
			}
		}
	}
}

// Damage that nobody thought of.
func TestMediaRepairLosesNoBootFileAtRandom(t *testing.T) {
	t.Parallel()

	v := newESPVolume(t)
	seedNano := time.Now().UnixNano()
	random := mathrand.New(mathrand.NewPCG(uint64(seedNano), 0)) //nolint:gosec
	count := map[string]int{}

	for round := range randomVolumes {
		volume := bytes.Clone(v.moments[random.IntN(len(v.moments))])

		for range 1 + random.IntN(2) {
			tables := [][]int{{0}, {1}, {0, 1}, {0, 1}}[random.IntN(4)]

			switch random.IntN(5) {
			case 0:
				volume[v.table+tables[0]*v.size+random.IntN(4*v.used)] = byte(random.IntN(256)) //nolint:gosec
			case 1:
				next := []int{0, 1, 0x0ffffff7, 0x0fffffff, 2 + random.IntN(v.used), 2 + random.IntN(v.used), 0x0abcdef0}[random.IntN(7)]
				strangers := []int{v.clusters[espSort], v.clusters[espWritten] + random.IntN(40), random.IntN(v.used + 2)}
				v.link(volume, strangers[random.IntN(3)], next, tables...)
			case 2:
				volume[v.folders[random.IntN(len(v.folders))]+random.IntN(512)] = byte(random.IntN(256)) //nolint:gosec
			case 3:
				clear(volume[v.folders[random.IntN(len(v.folders))]:][:512])
			default:
				// Sectors of another moment, as after a power cut.
				volume = cut(volume, v.moments[random.IntN(len(v.moments))], func(int) bool { return random.IntN(2) == 0 })
			}
		}

		name := fmt.Sprintf("round %d of seed %d", round, seedNano)
		v.start(volume, name)

		result := v.decide(volume, name)
		count[result]++

		if result == "repaired" {
			v.store(cut(volume, v.load(), func(int) bool { return random.IntN(2) == 0 }))
			require.True(t, v.whole(), "%s: a cut in the repair costs a boot file", name)
		}
	}

	t.Log(seedNano, count)
	require.Greater(t, count["repaired"], randomVolumes/20)
}

// The TPM can open a volume without looking at the policy key of a version.
func TestMediaKeepsVolumesWithoutAPolicyKey(t *testing.T) {
	t.Parallel()

	f := newMediaFixture(t)
	for number := 8; number <= 10; number++ {
		f.seal(number, anyKey)
	}

	before := f.digests()
	require.NoError(t, f.upgrade(), f.screen)
	f.keeps(before, 5, 7)
}

func TestMediaTakesTestKeysOnlyWhenAsked(t *testing.T) {
	t.Parallel()

	f := newMediaFixture(t)
	f.put(filepath.Join(f.dir, "image/ca-mode"), "test\n")
	f.settings["testkeys"] = "yes"
	require.NoError(t, f.upgrade(), f.screen)
	require.Contains(t, f.screen.String(), "TEST KEYS")
}

// An owner of a remote server may never see the screen, so its text is also on the boot partition.
func TestMediaLeavesItsReport(t *testing.T) {
	t.Parallel()

	f := newMediaFixture(t)
	report := filepath.Join(f.dir, "volume/arca-upgrade.txt")
	f.settings["start"] = "check"
	require.NoError(t, f.upgrade(), f.screen)
	f.media.report()

	text, err := os.ReadFile(report)
	require.NoError(t, err)
	require.Contains(t, string(text), "Only a check was asked for.")
	require.Empty(t, f.media.mounted)

	f.settings["start"], f.settings["channel"] = "auto", "testing"
	err = f.upgrade()
	require.Error(t, err)
	f.media.sayf("STOPPED: %v.", err)
	f.media.report()

	text, err = os.ReadFile(report)
	require.NoError(t, err)
	require.Contains(t, string(text), "STOPPED: ")
	require.Equal(t, []string{versionA + ".efi"}, f.images())

	// A damaged volume is not written to.
	require.NoError(t, os.Remove(report))
	f.spoil(2000)

	f.settings["start"], f.settings["channel"] = "check", "stable"
	require.NoError(t, f.upgrade(), f.screen)
	f.media.report()
	require.NoFileExists(t, report)

	// Without a disk that was recognized there is no place for it.
	f = newMediaFixture(t)
	f.settings["disk"] = "/dev/disk/by-id/another"
	require.Error(t, f.upgrade())
	f.media.report()
	require.NoFileExists(t, filepath.Join(f.dir, "volume/arca-upgrade.txt"))
}

func TestMediaRunsOnlyWithItsSettings(t *testing.T) {
	t.Parallel()

	f := newMediaFixture(t)
	f.refused(kindInput, f.media.upgrade())
	require.Equal(t, []string{versionA + ".efi"}, f.images())
}

// The check before /boot is mounted never stops a start. What it cannot repair ends the updates, with a reason.
func TestADamagedBootPartitionIsReported(t *testing.T) {
	t.Parallel()

	f := newMediaFixture(t)
	f.healthy()

	copied := filepath.Join(f.records, "boot-copy")
	check := func(limit time.Duration) string {
		require.NoError(t, f.checkBoot(&bootVolume{fsck: f.media.fsck, run: f.media.run, node: f.node(), readCopy: f.readCopy, mount: f.mount, unmount: os.Remove}, limit))
		require.NoFileExists(t, copied)

		return fmt.Sprint(f.status()["blocked"])
	}
	lost := filepath.Join(f.dir, "copied/EFI/BOOT/BOOTX64.EFI")

	require.Equal(t, "<nil>", check(time.Minute))
	require.Equal(t, "-n vda1", f.checked())

	// A mark in the header stays. A copy that a check left behind goes.
	f.spoil(65)
	require.NoError(t, os.MkdirAll(f.records, 0o700))
	f.put(copied, "half")
	require.Equal(t, "<nil>", check(time.Minute))
	require.Equal(t, "-n vda1", f.checked())

	f.spoil(2000)
	require.Equal(t, "<nil>", check(time.Minute))
	require.Equal(t, "-n vda1, -a boot-copy, -n boot-copy, -a vda1, -n vda1", f.checked())

	require.NoError(t, os.CopyFS(filepath.Join(f.dir, "copied"), os.DirFS(filepath.Join(f.dir, "volume"))))
	require.NoError(t, os.Remove(lost))
	f.spoil(2000)
	require.Contains(t, check(time.Minute), "a file that this machine needs to start")
	require.NotContains(t, f.checked(), "-a vda1")
	require.ErrorContains(t, f.stage(versionB), "A damaged boot partition")
	require.Equal(t, []string{versionA + ".efi"}, f.images())

	// The next start looks again.
	require.NoError(t, os.RemoveAll(filepath.Join(f.dir, "copied")))
	require.NoError(t, os.MkdirAll(f.staging, 0o700))
	require.Equal(t, "<nil>", check(time.Minute))
	require.NoError(t, f.stage(versionB))

	// The copy came out right, and the disk did not.
	f.spoil(2000)
	f.checks(`[ "${2##*/}" = boot-copy ] || echo x >` + filepath.Join(f.dir, "volume/EFI/BOOT/BOOTX64.EFI"))
	require.Contains(t, check(time.Minute), "changed a file")

	// Slow in the repair of the partition itself, and slow before that.
	f.put(filepath.Join(f.dir, "volume/EFI/BOOT/BOOTX64.EFI"), "")
	require.NoError(t, os.RemoveAll(filepath.Join(f.dir, "copied")))
	f.spoil(2000)
	f.checks(`[ "${2##*/}" = boot-copy ] || sleep 5`)
	require.Equal(t, "<nil>", check(4*time.Second))

	child := filepath.Join(f.dir, "child")
	f.script(f.media.fsck, `echo x >`+copied+`; echo $$ >`+child+`; exec sleep 60`)
	require.Contains(t, check(2*time.Second), "took too long")

	number, err := os.ReadFile(child)
	require.NoError(t, err)
	require.NoDirExists(t, "/proc/"+strings.TrimSpace(string(number)), "the check left a program behind, which can hold the partition")

	require.NoError(t, os.Remove(f.node()))
	f.refused(kindBusy, f.checkBoot(&bootVolume{node: f.node()}, time.Minute))
}

// A boot image that goes can take blocks of another one with it. So with a damaged boot partition no update is written, but
// everything that only renames goes on: an update that waits, the confirmation and the way back.
func TestADamagedBootPartitionStopsUpdatesOnly(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	f.healthy()
	require.NoError(t, f.stage(versionB))
	f.put(f.trouble, `Broken: see "A damaged boot partition"`)

	refused := func(args ...string) {
		t.Helper()

		_, err := f.run(strings.NewReader(""), args...)
		require.ErrorContains(t, err, "A damaged boot partition", args[0])
		require.Contains(t, f.images(), versionB+"+0-0.efi")
	}

	refused("stage", versionC, "testing", strings.Repeat("0", 64))

	// Without the damage, a changed image is removed here.
	staged := f.file(versionB + "+0-0.efi")
	image, err := os.ReadFile(staged)
	require.NoError(t, err)
	f.put(staged, "changed")
	refused("reboot", versionB)
	f.putBytes(staged, image)

	_, err = f.run(nil, "reboot", versionB)
	require.NoError(t, err)

	f.start(versionB, 3)
	f.healthy()
	require.Equal(t, []string{versionA + ".efi", versionB + ".efi"}, f.images())

	_, err = f.run(nil, "rollback", versionA)
	require.NoError(t, err)
	f.start(versionA, 3)
	f.healthy()
}

// What the check leaves of a cut in the writer's rename: its own name with the image, and an empty one.
func TestAnUpdateStartsOverAfterACutInTheWritersRename(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	f.healthy()
	require.NoError(t, f.stage(versionB))

	image, err := os.ReadFile(f.file(versionB + "+0-0.efi"))
	require.NoError(t, err)

	f.putBytes(filepath.Join(f.esp, filepath.Base(espWriting)), image)
	f.put(f.file(versionB+"+0-0.efi"), "")
	require.Nil(t, f.status()["pending"])
	require.Nil(t, f.status()["blocked"])

	_, err = f.run(nil, "reboot", versionB)
	f.refused(kindState, err)

	require.NoError(t, f.stage(versionB))
	require.Equal(t, []string{versionA + ".efi", versionB + "+0-0.efi"}, f.images())
	_, err = f.run(nil, "reboot", versionB)
	require.NoError(t, err)
	f.start(versionB, 3)
	f.healthy()
	require.Equal(t, []string{versionA + ".efi", versionB + ".efi"}, f.images())
	require.NoError(t, f.stage(versionC))
}

// A torn write can leave a piece of a long name. It is no part of the next name for the kernel, and not for this reader.
func TestAPieceOfALongNameIsNoPartOfTheNext(t *testing.T) {
	t.Parallel()

	v := newESPVolume(t)
	v.store(v.moments[0])

	image := filepath.Join(filepath.Dir(v.node), "file")
	v.run("mcopy", "-i", v.node, image, "::/"+espArmed)
	v.run("mcopy", "-i", v.node, image, "::/"+espConfirmed)

	whole := v.load()
	records := v.records(whole)
	size := len(v.contents[espWritten])
	piece, next := v.entry(whole, records, v.firstBlock(espArmed), size), v.entry(whole, records, v.firstBlock(espConfirmed), size)

	short := func(i int) string {
		name := whole[records[i]:]

		return espFolder + strings.TrimSpace(string(name[:8])) + "." + string(name[8:11])
	}

	// The first name has three parts and the second one two. The last part comes first, and the short name follows.
	for name, test := range map[string]struct {
		records []int
		names   []string
	}{
		"nothing is torn":       {[]int{piece - 3, piece - 2, piece - 1, piece, next - 2, next - 1, next}, []string{espArmed, espConfirmed}},
		"the beginning is gone": {[]int{piece - 2, piece - 1, next - 2, next - 1, next}, []string{espConfirmed}},
		"the end is gone":       {[]int{piece - 3, piece - 2, next - 2, next - 1, next}, []string{espConfirmed}},
		"a part is gone":        {[]int{piece - 3, piece - 1, piece, next - 2, next - 1, next}, []string{short(piece), espConfirmed}},
		"a part is not its own": {[]int{piece - 3, piece - 2, next - 1, piece, next - 2, next - 1, next}, []string{short(piece), espConfirmed}},
		"the short name is not": {[]int{piece - 3, piece - 2, piece - 1, next}, []string{short(next)}},
	} {
		volume := bytes.Clone(whole)
		for i := piece - 3; i <= next; i++ {
			volume[records[i]] = 0xe5
		}

		for i, from := range test.records {
			copy(volume[records[piece-3+i]:], whole[records[from]:records[from]+32])
		}

		v.store(volume)

		var names []string

		require.NoError(t, readFAT(v.node, func(name string, _ string) {
			if strings.HasPrefix(name, espFolder) && name != espInstalled {
				names = append(names, name)
			}
		}))
		require.Equal(t, test.names, names, name)
	}
}

// The next repair keeps only one of two names for one content, and an armed version would lose its own. So this restart is only
// for the repair, and nothing that Arca reads says that the update failed or is done.
func TestARestartRepairsTheTwoNamesOfAWaitingImage(t *testing.T) {
	t.Parallel()

	for _, name := range []string{"left alone", "not checked"} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			f := newFixture(t)
			f.healthy()
			require.NoError(t, f.stage(versionB))

			writing := filepath.Join(f.esp, filepath.Base(espWriting))
			require.NoError(t, os.Link(f.file(versionB+"+0-0.efi"), writing))

			if name == "left alone" {
				f.put(f.trouble, "Broken.")
			}

			f.place = func(string) int { return 7 }

			before := f.status()
			images := f.images()

			_, err := f.run(nil, "reboot", versionB)
			f.refused(kindState, err)
			require.ErrorContains(t, err, "restarted without the update to repair the boot partition; send the update again")

			restarts, err := os.ReadFile(f.reboots)
			require.NoError(t, err)
			require.Equal(t, "--no-block reboot\n", string(restarts))
			require.Equal(t, images, f.images())
			require.Equal(t, before, f.status())

			// The start leaves the writer's name and an empty one.
			require.NoError(t, os.Remove(f.file(versionB+"+0-0.efi")))
			f.put(f.file(versionB+"+0-0.efi"), "")
			_ = os.Remove(f.trouble)
			f.boot(versionA)

			status := f.status()
			require.Equal(t, versionA, status["version"])
			require.Equal(t, versionA, status["confirmed"])
			require.Equal(t, false, status["trying"])
			require.Empty(t, status["failed"])

			for _, field := range []string{"pending", "blocked", "returned"} {
				require.Nil(t, status[field], field)
			}

			require.NoError(t, f.stage(versionB))
			_, err = f.run(nil, "reboot", versionB)
			require.NoError(t, err)
		})
	}
}
