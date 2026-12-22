package main

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"encoding/binary"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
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
	f.script(path("fsck"), `printf '%s\n' "$1" >>`+path("repairs"))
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
		machine: base, settingsFile: path("arca-upgrade.cred"), run: path("run"), sys: path("sys"), dev: path("dev"), transfers: path("transfers"), networks: path("run/network"),
		veritysetup: path("veritysetup"), fsck: path("fsck"), udevadm: path("udevadm"), screen: f.screen,
		answers: make(chan string), volumes: func(string) []string { return []string{"stick"} },
		mount: f.mount, unmount: os.Remove,
		settleFor: time.Millisecond, giveUp: 50 * time.Millisecond, countdown: time.Millisecond,
	}

	f.media.openMedium = f.media.fromMedium

	require.NoError(t, os.MkdirAll(path("transfers"), 0o700))
	f.put(path("transfers/10-usr.transfer"), "[Transfer]\nProtectVersion=%A\n[Source]\nPath=/var/lib/arca-os2/update\n[Target]\nPath=auto\n")
	f.put(path("transfers/90-uki.transfer"), "[Source]\nPath=/var/lib/arca-os2/update\n[Target]\nPath=/EFI/Linux\nPathRelativeTo=boot\n")

	return f
}

func (f *mediaFixture) putBytes(path string, content []byte) {
	f.t.Helper()
	require.NoError(f.t, os.WriteFile(path, content, 0o600))
}

// mount shows the folder that stands for a volume.
func (f *mediaFixture) mount(kind string, source string, target string, _ bool) error {
	folder := map[string]string{"stick": "medium", f.image() + "1": "volume", f.image() + "2": "usr-a", "tmpfs": "tmp"}[source]
	if folder == "" || (kind == "erofs") != (folder == "usr-a") {
		return os.ErrInvalid
	}

	err := os.MkdirAll(filepath.Join(f.dir, folder), 0o700)
	if err != nil {
		return err
	}

	_ = os.Remove(target)

	return os.Symlink(filepath.Join(f.dir, folder), target)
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
	require.JSONEq(t, `{"version":"`+versionB+`","digest":"`+f.release.digest()+`","probes":[{"kind":"network"}]}`, string(trial))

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

	checks, err := os.ReadFile(filepath.Join(f.dir, "repairs"))
	require.NoError(t, err)
	require.Equal(t, "-n\n", string(checks))

	require.Contains(t, f.screen.String(), "version "+versionA)
	require.Contains(t, f.screen.String(), "arca-engine")
	require.False(t, f.media.again)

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
	}

	// A check changes nothing, so it ends as it was told to.
	f.media.again, f.settings["start"] = false, "check"
	require.NoError(t, f.upgrade())
	require.False(t, f.media.again)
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
	require.JSONEq(t, `{"version":"`+versionB+`","digest":"`+f.release.digest()+`","probes":[]}`, string(trial))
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
		"a damaged ESP under the installed version": {"way back", script("fsck",
			`[ "$1" = -n ] || exit 9; printf '/EFI/Linux/ArcaOS_`+versionA+`.efi\n  Contains a free cluster (5). Assuming EOF.\n'; exit 1`)},
		"a damaged ESP under the boot loader": {"way back", script("fsck",
			`[ "$1" = -n ] || exit 9; printf '/EFI/BOOT/BOOTX64.EFI  and\n/EFI/Linux/x.efi\n  share clusters.\n'; exit 1`)},
		"a damaged folder on the ESP": {"way back", script("fsck",
			`[ "$1" = -n ] || exit 9; printf '/EFI/Linux\n  Has a large number of bad entries. (4/8)\n'; exit 1`)},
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
			f.release = f.newRelease(versionB, policyKey(f.t))
			f.settings["digest"] = f.release.digest()
			f.putBytes(f.medium, f.release.stream(f.key))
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

			err = f.upgrade()
			require.Error(t, err)
			require.Contains(t, err.Error(), test.words)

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

// An owner of a remote server may never see the screen, so its text is also on the boot partition.
// The old image never repairs its boot partition, so after a power cut the media do, but only once nothing else can stop them.
func TestMediaRepairsOnlyAroundTheInstalledVersion(t *testing.T) {
	t.Parallel()

	f := newMediaFixture(t)
	repairs := filepath.Join(f.dir, "repairs")
	f.script(filepath.Join(f.dir, "fsck"), `printf '%s\n' "$1" >>`+repairs+`
printf 'Dirty bit is set.\n/EFI/Linux/.#ArcaOS_`+versionB+`.efi\n  File size is 20971520 bytes, cluster chain length is 0 bytes.\n'; exit 1`)

	f.settings["start"] = "check"
	require.NoError(t, f.upgrade(), f.screen)
	fitting := f.release
	f.settings["start"], f.release = "auto", f.newRelease(versionB, policyKey(t))
	f.settings["digest"] = f.release.digest()
	f.putBytes(f.medium, f.release.stream(f.key))
	require.ErrorContains(t, f.upgrade(), "another key", f.screen)

	done, err := os.ReadFile(repairs)
	require.NoError(t, err)
	require.Equal(t, "-n\n-n\n", string(done))

	f.release, f.settings["digest"] = fitting, fitting.digest()
	f.putBytes(f.medium, f.release.stream(f.key))
	require.NoError(t, f.upgrade(), f.screen)

	done, err = os.ReadFile(repairs)
	require.NoError(t, err)
	require.Equal(t, "-n\n-n\n-n\n-a\n", string(done))
	require.Equal(t, []string{versionA + ".efi", versionB + "+3-0.efi"}, f.images())
}

// The real checker on a real boot partition, also after a power cut at any sector of a repair.
func TestMediaKnowWhatARepairTouches(t *testing.T) {
	t.Parallel()

	const (
		installed = "/EFI/Linux/ArcaOS_" + versionA + ".efi"
		loader    = "/EFI/BOOT/BOOTX64.EFI"
		written   = "/EFI/Linux/ArcaOS_" + versionB + "+0-0.efi"
	)

	dir := t.TempDir()
	image := filepath.Join(dir, "esp")
	run := func(name string, args ...string) {
		out, err := command(name, args...).CombinedOutput()
		require.NoError(t, err, string(out))
	}

	require.NoError(t, os.WriteFile(image, nil, 0o600))
	require.NoError(t, os.Truncate(image, 40<<20))
	run("/usr/sbin/mkfs.fat", "-F", "32", "-s", "1", image)
	run("mmd", "-i", image, "::/EFI", "::/EFI/Linux", "::/EFI/BOOT")

	contents, clusters := map[string][]byte{}, map[string]int{}

	for _, name := range []string{installed, loader, written} {
		contents[name] = make([]byte, 20<<10)
		_, err := rand.Read(contents[name])
		require.NoError(t, err)
		require.NoError(t, os.WriteFile(filepath.Join(dir, "file"), contents[name], 0o600))
		run("mcopy", "-i", image, filepath.Join(dir, "file"), "::"+name)
	}

	// The volume is empty after its first MiB.
	load := func() []byte {
		file, err := os.Open(image)
		require.NoError(t, err)

		defer func() { _ = file.Close() }()

		volume, err := io.ReadAll(io.LimitReader(file, 1<<20))
		require.NoError(t, err)

		return volume
	}

	intact, err := load(), error(nil)
	table := int(binary.LittleEndian.Uint16(intact[14:])) * 512
	size := int(binary.LittleEndian.Uint32(intact[36:])) * 512

	for name, content := range contents {
		clusters[name] = 2 + (bytes.Index(intact, content[:512])-table-2*size)/512
	}

	// Each file lies in one piece, so its third block follows its second one.
	link := func(volume []byte, cluster int, next int) {
		for _, start := range []int{table, table + size} {
			binary.LittleEndian.PutUint32(volume[start+4*cluster:], uint32(next)) //nolint:gosec
		}
	}
	m := &media{fsck: "/usr/sbin/fsck.fat"}
	examine := func(volume []byte) bool {
		require.NoError(t, os.WriteFile(image, volume, 0o600))
		require.NoError(t, os.Truncate(image, 40<<20))

		m.damage, err = m.examine(image)
		require.NoError(t, err)

		return m.repairTouches([]string{installed, loader})
	}
	repaired := func() []byte {
		_ = command(m.fsck, "-a", image).Run()

		m.damage, err = m.examine(image)
		require.NoError(t, err)
		require.Empty(t, m.damage)

		for _, name := range []string{installed, loader} {
			content, err := command("mcopy", "-i", image, "::"+name, "-").Output()
			require.NoError(t, err)
			require.True(t, bytes.Equal(contents[name], content), name)
		}

		return load()
	}

	require.False(t, examine(intact))
	require.Empty(t, m.damage)

	for name, harm := range map[string]func(volume []byte){
		"a cut chain":             func(volume []byte) { link(volume, clusters[installed]+1, 0x0fffffff) },
		"a free block":            func(volume []byte) { link(volume, clusters[loader]+1, 0) },
		"a block of two files":    func(volume []byte) { link(volume, clusters[written]+1, clusters[installed]+2) },
		"a folder that is none":   func(volume []byte) { volume[bytes.Index(volume, []byte("LINUX      \x10"))+11] = 0x20 },
		"a chain into a stranger": func(volume []byte) { link(volume, clusters[loader]+1, clusters[written]+2) },
	} {
		volume := bytes.Clone(intact)
		harm(volume)
		require.True(t, examine(volume), "%s: %s", name, m.damage)
	}

	for name, harm := range map[string]func(volume []byte){
		"not closed":          func(volume []byte) { volume[65] |= 1 },
		"a half file":         func(volume []byte) { link(volume, clusters[written]+1, 0x0fffffff) },
		"a free block":        func(volume []byte) { link(volume, clusters[written]+1, 0) },
		"a lost second table": func(volume []byte) { binary.LittleEndian.PutUint32(volume[table+size+4*clusters[written]:], 0) },
	} {
		volume := bytes.Clone(intact)
		volume[65] |= 1
		harm(volume)
		require.False(t, examine(volume), "%s: %s", name, m.damage)
		require.NotEmpty(t, m.damage, name)

		after := repaired()
		sectors := []int{}

		for sector := range len(volume) / 512 {
			if !bytes.Equal(volume[sector*512:(sector+1)*512], after[sector*512:(sector+1)*512]) {
				sectors = append(sectors, sector)
			}
		}

		require.NotEmpty(t, sectors, name)

		// Whatever the order in which the disk stored them.
		for range 2 {
			cut := bytes.Clone(volume)

			for _, sector := range sectors {
				copy(cut[sector*512:], after[sector*512:(sector+1)*512])
				require.False(t, examine(cut), "%s, cut at sector %d: %s", name, sector, m.damage)
				repaired()
			}

			slices.Reverse(sectors)
		}
	}
}

// A repair or a write that changes the installed boot image must never be followed by the promise that it starts again.
func TestMediaPromisesOnlyWhatTheyReadBack(t *testing.T) {
	t.Parallel()

	damage := func(f *mediaFixture) string {
		return "printf x | dd of=" + f.file(versionA+".efi") + " bs=1 seek=1100 conv=notrunc status=none"
	}

	f := newMediaFixture(t)
	f.script(filepath.Join(f.dir, "fsck"), `[ "$1" = -n ] && { echo 'Dirty bit is set.'; exit 1; }; `+damage(f))
	f.refused(kindState, f.upgrade())
	require.NoFileExists(t, f.calls)
	require.Equal(t, []string{versionA + ".efi"}, f.images())

	f = newMediaFixture(t)
	f.writer(damage(f))

	err := f.upgrade()
	require.ErrorContains(t, err, "no way back")
	require.NotContains(t, f.screen.String(), "DONE")
	require.Equal(t, []string{versionA + ".efi", versionB + "+3-0.efi"}, f.images())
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
	f.script(f.media.fsck, `printf '/EFI/Linux/old.efi\n  Contains a free cluster (5).\n'; exit 1`)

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
