package main

import (
	"bytes"
	"compress/gzip"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	apiupdate "github.com/lxc/incus-os/incus-osd/api/images"
)

const (
	versionA = "202601010000"
	versionB = "202601020000"
	versionC = "202601030000"
	origin   = "arca-os2/tpm2/required"
	mib      = 1 << 20
)

// writer stands in for systemd-sysupdate: it fills the empty slot and installs the boot image last.
const writer = `#!/bin/sh
set -eu
[ "$1" = update ]
cd @staging@
echo "$2" >>@calls@
first=2
[ "$(sfdisk --part-label @disk@ 5)" != _empty ] || first=5
for suffix in "" -verity -verity-sig; do
    number=$first
    first=$((first + 1))
    [ "$(sfdisk --part-label @disk@ "$number")" = _empty ]
    start=$(sfdisk --dump @disk@ | sed -n "s|^@disk@$number : start= *\([0-9]*\),.*|\1|p")
    file=$(echo ArcaOS_$2.usr-x86-64$suffix.*.raw)
    uuid=${file%.raw}
    uuid=$(echo "${uuid##*.}" | sed 's/^\(.\{8\}\)\(.\{4\}\)\(.\{4\}\)\(.\{4\}\)/\1-\2-\3-\4-/')
    dd if="$file" of=@disk@ bs=512 seek="$start" conv=notrunc status=none
    @interrupt@
    sfdisk --part-uuid @disk@ "$number" "$uuid" >/dev/null
    sfdisk --part-label @disk@ "$number" "ArcaOS_$2$suffix" >/dev/null
done
cp "ArcaOS_$2.efi" "@esp@/ArcaOS_$2+0-0.efi"
`

type fixture struct {
	*machine

	t       *testing.T
	dir     string
	key     ed25519.PrivateKey
	calls   string
	reboots string
}

func hashes(version string) (string, string, string) {
	sum := sha256.Sum256([]byte("root hash " + version))
	root := hex.EncodeToString(sum[:])

	return root[:32], root[32:], strings.Repeat("a", 32)
}

func dashed(id string) string {
	return id[:8] + "-" + id[8:12] + "-" + id[12:16] + "-" + id[16:20] + "-" + id[20:]
}

func testMachine(root string) *machine {
	path := func(name string) string { return filepath.Join(root, name) }

	return &machine{
		image: path("image"), osRelease: path("os-release"), cmdline: path("cmdline"), disk: path("disk"), boot: path("boot"), esp: path("esp"),
		efivars: path("efivars"), loader: path("loader.conf"), staging: path("staging"), lock: path("lock"), sysupdate: path("sysupdate"), systemctl: path("systemctl"), sfdisk: "/usr/sbin/sfdisk",
		records: path("records"), ip: path("ip"), nft: path("nft"), link: []string{path("link")}, health: path("boot-ok"), log: path("log"), trouble: path("trouble"),
		free: func(string) (int64, error) { return 1 << 40, nil }, flush: syncVolume, sync: func(string) error { return nil }, forget: dropCache, started: bootTime, knock: func(string) {}, place: place,
		limit: 20 * time.Millisecond, pause: time.Millisecond,
	}
}

// newFixture lays out a disk as the first boot of version A leaves it, with random data in every partition.
func newFixture(t *testing.T) *fixture {
	t.Helper()

	_, err := exec.LookPath("/usr/sbin/sfdisk")
	if err != nil {
		t.Skip("sfdisk is not installed")
	}

	root := t.TempDir()
	path := func(name string) string { return filepath.Join(root, name) }

	for _, dir := range []string{"image/update-keys/retired", "boot", "esp", "efivars", "staging", "records", "net"} {
		require.NoError(t, os.MkdirAll(path(dir), 0o700))
	}

	public, private, err := ed25519.GenerateKey(rand.Reader)
	require.NoError(t, err)

	f := &fixture{machine: testMachine(root), t: t, dir: root, key: private, calls: path("calls"), reboots: path("reboots")}
	data, verity, _ := hashes(versionA)

	layout := append(make([]string, 0, 12), "label: gpt", "unit: sectors")
	start := 2048

	for _, p := range []struct {
		size             int
		kind, uuid, name string
	}{
		{4, "c12a7328-f81f-11d2-ba4b-00a0c93ec93b", "80dc4293-6c80-4405-a619-3c316a8abe72", "esp"},
		{6, slotTypes[0], dashed(data), "usr-a"},
		{2, slotTypes[1], dashed(verity), "usr-a-verity"},
		{1, slotTypes[2], "", "usr-a-verity-sig"},
		{6, slotTypes[0], "", "usr-b"},
		{2, slotTypes[1], "", "usr-b-verity"},
		{1, slotTypes[2], "", "usr-b-verity-sig"},
		{4, "4f68bce3-e8cd-4db1-96e7-fbcaf984b709", "", "root"},
		{4, "0fc63daf-8483-4772-8e79-3d69d8477de4", "", "arca-state"},
		{4, "0fc63daf-8483-4772-8e79-3d69d8477de4", "", "arca-engine"},
	} {
		line := fmt.Sprintf("start=%d, size=%d, type=%s, name=%q", start, p.size*2048, p.kind, p.name)
		if p.uuid != "" {
			line += ", uuid=" + p.uuid
		}

		layout = append(layout, line)
		start += p.size * 2048
	}

	content := make([]byte, 40*mib)
	_, _ = rand.Read(content)
	require.NoError(t, os.WriteFile(path("disk.img"), content, 0o600))

	table := command("sfdisk", "--quiet", "--wipe=always", path("disk.img"))
	table.Stdin = strings.NewReader(strings.Join(layout, "\n") + "\n")
	out, err := table.CombinedOutput()
	require.NoError(t, err, string(out))

	f.put(f.disk, path("disk.img")+"\n")
	f.put(path("image/update-keys/release.pub"), string(public))
	f.put(path("image/encryption-profile"), "tpm2\n")
	f.put(path("image/secure-boot-profile"), "required\n")
	f.put(path("loader.conf"), "default ArcaOS_*\ntimeout 3\neditor no\n")
	f.put(path("esp/ArcaOS_"+versionA+".efi"), "boot image "+versionA)
	f.boot(versionA)
	f.writer("")
	f.put(f.log, "")
	f.net("faults", "")

	f.script(f.systemctl, `echo "$*" >>`+f.reboots)
	// The network tools answer from files the test writes.
	f.script(f.ip, `cd `+path("net")+`; case "$*" in *neigh*) cat "$5" ;; *) cat "routes$2" ;; esac`)
	f.script(f.nft, `cat "`+path("net")+`/$6"`)
	f.script(f.link[0], `cat "`+path("net")+`/peers"`)
	f.script(f.health, `[ "$*" = faults ] && cat "`+path("net")+`/faults"`)

	return f
}

func (f *fixture) put(path string, content string) {
	f.t.Helper()
	require.NoError(f.t, os.WriteFile(path, []byte(content), 0o600))
}

func (f *fixture) script(path string, body string) {
	f.t.Helper()
	f.put(path, "#!/bin/sh\n"+body+"\n")
	require.NoError(f.t, os.Chmod(path, 0o700)) //nolint:gosec
}

func (f *fixture) image() string {
	data, err := os.ReadFile(f.disk)
	require.NoError(f.t, err)

	return strings.TrimSpace(string(data))
}

// writer installs the stand-in, optionally with a command that cuts it short after the first slot write.
func (f *fixture) writer(interrupt string) {
	f.t.Helper()

	script := strings.NewReplacer("@staging@", f.staging, "@disk@", f.image(), "@esp@", f.esp, "@calls@", f.calls, "@interrupt@", interrupt).Replace(writer)
	f.put(f.sysupdate, script)
	require.NoError(f.t, os.Chmod(f.sysupdate, 0o700)) //nolint:gosec
}

// boot makes version the running one.
func (f *fixture) boot(version string) {
	data, verity, _ := hashes(version)
	f.put(f.cmdline, "usrhash="+data+verity+" rw root=/dev/mapper/root\n")
	f.put(f.osRelease, "ID=debian\nIMAGE_VERSION=\""+version+"\"\n")
}

func (f *fixture) images() []string {
	files, err := os.ReadDir(f.esp)
	require.NoError(f.t, err)

	names := make([]string, 0, len(files))
	for _, file := range files {
		names = append(names, strings.TrimPrefix(file.Name(), "ArcaOS_"))
	}

	return names
}

// digests hashes every partition by number.
func (f *fixture) digests() map[int]string {
	f.t.Helper()

	table, err := f.table(f.image())
	require.NoError(f.t, err)

	disk, err := os.ReadFile(f.image())
	require.NoError(f.t, err)

	sums := map[int]string{}

	for _, p := range table {
		sum := sha256.Sum256(disk[p.Start*512 : (p.Start+p.Size)*512])
		sums[p.number] = hex.EncodeToString(sum[:])
	}

	return sums
}

type release struct {
	update apiupdate.Update
	files  [][]byte
}

func compressed(content []byte) []byte {
	var out bytes.Buffer

	w := gzip.NewWriter(&out)
	_, _ = w.Write(content)
	_ = w.Close()

	return out.Bytes()
}

func newRelease(version string) *release {
	data, verity, sig := hashes(version)
	r := &release{update: apiupdate.Update{Format: "1.0", Channels: []string{"stable"}, Origin: origin, Version: version}}

	usr := make([]byte, 6*mib)
	copy(usr, "usr "+version)
	copy(usr[5*mib:], "the end of usr "+version)

	for _, file := range []struct {
		name    string
		kind    apiupdate.UpdateFileType
		content []byte
	}{
		{".efi", apiupdate.UpdateFileTypeUpdateEFI, []byte("boot image " + version)},
		{".usr-x86-64-verity-sig." + sig + ".raw", apiupdate.UpdateFileTypeUpdateUsrVeritySignature, []byte("signature " + version)},
		{".usr-x86-64-verity." + verity + ".raw", apiupdate.UpdateFileTypeUpdateUsrVerity, []byte("verity " + version)},
		{".usr-x86-64." + data + ".raw", apiupdate.UpdateFileTypeUpdateUsr, usr},
	} {
		body := compressed(file.content)
		sum := sha256.Sum256(body)
		r.files = append(r.files, body)
		r.update.Files = append(r.update.Files, apiupdate.UpdateFile{
			Architecture: "x86_64", Component: "os", Filename: "x86_64/ArcaOS_" + version + file.name + ".gz",
			Sha256: hex.EncodeToString(sum[:]), Size: int64(len(body)), Type: file.kind,
		})
	}

	return r
}

func (r *release) digest() string {
	raw, _ := json.Marshal(r.update) //nolint:errchkjson
	sum := sha256.Sum256(raw)

	return hex.EncodeToString(sum[:])
}

func (r *release) stream(key ed25519.PrivateKey) []byte {
	raw, _ := json.Marshal(r.update) //nolint:errchkjson
	out := ed25519.Sign(key, raw)
	out = binary.BigEndian.AppendUint32(out, uint32(len(raw))) //nolint:gosec
	out = append(out, raw...)

	return append(out, bytes.Join(r.files, nil)...)
}

func (f *fixture) run(in io.Reader, args ...string) (map[string]any, error) {
	var out bytes.Buffer

	err := run(f.machine, args, in, &out)
	if err != nil {
		return nil, err
	}

	answer := map[string]any{}
	require.NoError(f.t, json.Unmarshal(out.Bytes(), &answer))

	return answer, nil
}

func (f *fixture) send(verb string, r *release) error {
	_, err := f.run(bytes.NewReader(r.stream(f.key)), verb, r.update.Version, "stable", r.digest())

	return err
}

func (f *fixture) stage(version string) error {
	return f.send("stage", newRelease(version))
}

// start does what systemd-boot does with a version that has tries: it takes one and boots.
func (f *fixture) start(version string, left int) {
	f.t.Helper()
	require.NoError(f.t, os.Rename(f.file(fmt.Sprintf("%s+%d-%d.efi", version, left, 3-left)), f.file(fmt.Sprintf("%s+%d-%d.efi", version, left-1, 4-left))))
	f.boot(version)
}

// approve restarts into the staged version, and it proves itself.
func (f *fixture) approve(version string) {
	f.t.Helper()

	_, err := f.run(nil, "reboot", version)
	require.NoError(f.t, err)
	f.start(version, 3)
	f.healthy()
}

func (f *fixture) healthy() {
	f.t.Helper()

	for _, verb := range []string{"check", "confirm"} {
		_, err := f.run(nil, verb)
		require.NoError(f.t, err)
	}
}

func (f *fixture) status() map[string]any {
	f.t.Helper()

	answer, err := f.run(nil, "status")
	require.NoError(f.t, err)

	return answer
}

func (f *fixture) refused(kind string, err error) {
	f.t.Helper()

	var known *failure

	require.ErrorAs(f.t, err, &known)
	require.Equal(f.t, kind, known.Kind, known.Message)
}

// untouched proves that a refused release changed neither the disk nor the ESP and left nothing behind.
func (f *fixture) untouched(before map[int]string, images []string) {
	f.t.Helper()
	require.Equal(f.t, before, f.digests())
	require.Equal(f.t, images, f.images())
	require.NoFileExists(f.t, f.calls)

	left, err := os.ReadDir(f.staging)
	require.NoError(f.t, err)
	require.Empty(f.t, left)
}

func TestStageWritesOnlyTheInactiveSlot(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	require.Equal(t, false, f.status()["trying"])

	version := versionA

	for _, next := range []string{versionB, versionC} {
		before := f.digests()
		require.NoError(t, f.stage(next))

		after := f.digests()
		inactive := map[string]int{versionB: 5, versionC: 2}[next]

		for number, sum := range before {
			if number >= inactive && number < inactive+3 {
				require.NotEqual(t, sum, after[number], "partition %d", number)
			} else {
				require.Equal(t, sum, after[number], "partition %d", number)
			}
		}

		status := f.status()
		require.Equal(t, version, status["version"])
		require.Equal(t, next, status["pending"])
		require.Nil(t, status["previous"])
		// Without tries nothing but an approved restart can start it.
		require.Equal(t, []string{version + ".efi", next + "+0-0.efi"}, f.images())
		require.Equal(t, newRelease(next).digest(), status["pending_digest"])
		f.refused(kindState, f.stage(next))

		_, err := f.run(nil, "reboot", versionA)
		f.refused(kindState, err)

		_, err = f.run(nil, "reboot", next)
		require.NoError(t, err)

		// The new version runs unconfirmed first; until then its fallback must stay.
		f.start(next, 3)
		require.Equal(t, true, f.status()["trying"])
		f.refused(kindState, f.stage("202601090000"))
		f.healthy()
		require.Equal(t, false, f.status()["trying"])
		require.Equal(t, next, f.status()["confirmed"])
		require.Equal(t, []string{version + ".efi", next + ".efi"}, f.images())
		require.Equal(t, version, f.status()["previous"])

		version = next
	}

	loader, err := os.ReadFile(f.loader)
	require.NoError(t, err)
	require.Equal(t, "timeout 3\neditor no\n", string(loader))

	reboots, err := os.ReadFile(f.reboots)
	require.NoError(t, err)
	require.Equal(t, "--no-block reboot\n--no-block reboot\n", string(reboots))
}

func TestStageRefusesWhatItCannotTrust(t *testing.T) {
	t.Parallel()

	_, foreign, err := ed25519.GenerateKey(rand.Reader)
	require.NoError(t, err)

	for name, test := range map[string]struct {
		kind    string
		version string
		digest  string
		change  func(r *release)
		stream  func(r *release, key ed25519.PrivateKey) []byte
	}{
		"another key": {kind: kindSignature, stream: func(r *release, _ ed25519.PrivateKey) []byte { return r.stream(foreign) }},
		"metadata changed after signing": {kind: kindSignature, stream: func(r *release, key ed25519.PrivateKey) []byte {
			return bytes.Replace(r.stream(key), []byte(`"stable"`), []byte(`"stolen"`), 1)
		}},
		"no signature": {kind: kindSignature, stream: func(r *release, key ed25519.PrivateKey) []byte {
			return append(make([]byte, ed25519.SignatureSize), r.stream(key)[ed25519.SignatureSize:]...)
		}},
		"wrong digest":                    {kind: kindSignature, change: func(r *release) { r.files[3][len(r.files[3])-9] ^= 1 }},
		"another file of the same length": {kind: kindSignature, change: func(r *release) { r.files[0] = bytes.Repeat([]byte{7}, len(r.files[0])) }},
		"cut download": {kind: kindInput, stream: func(r *release, key ed25519.PrivateKey) []byte {
			s := r.stream(key)

			return s[:len(s)-100]
		}},
		"cut metadata":                        {kind: kindInput, stream: func(r *release, key ed25519.PrivateKey) []byte { return r.stream(key)[:200] }},
		"nothing":                             {kind: kindInput, stream: func(*release, ed25519.PrivateKey) []byte { return nil }},
		"endless metadata":                    {kind: kindMetadata, stream: func(*release, ed25519.PrivateKey) []byte { return bytes.Repeat([]byte{0xff}, 100) }},
		"older version":                       {kind: kindVersion, version: "202512310000"},
		"running version":                     {kind: kindVersion, version: versionA},
		"older version under a newer name":    {kind: kindVersion, change: func(r *release) { r.update.Version = "202512310000" }},
		"another profile":                     {kind: kindMetadata, change: func(r *release) { r.update.Origin = "arca-os2/no-tpm2-opt-in/required" }},
		"an OS 1 tree":                        {kind: kindMetadata, change: func(r *release) { r.update.Origin = "arca-os" }},
		"another channel":                     {kind: kindMetadata, change: func(r *release) { r.update.Channels = []string{"testing"} }},
		"another release of the same version": {kind: kindVersion, digest: strings.Repeat("0", 64)},
		"more compressed data than the slot holds": {kind: kindMetadata, change: func(r *release) {
			r.update.Files[0].Size = maxUKI + gzipOverhead + 1
		}},
		"a missing part":  {kind: kindMetadata, change: func(r *release) { r.update.Files = r.update.Files[1:] }},
		"a part twice":    {kind: kindMetadata, change: func(r *release) { r.update.Files[3] = r.update.Files[0] }},
		"a path":          {kind: kindMetadata, change: func(r *release) { r.update.Files[0].Filename = "x86_64/../../boot/x.efi.gz" }},
		"a negative size": {kind: kindMetadata, change: func(r *release) { r.update.Files[0].Size = -1 }},
		"more than the slot holds": {kind: kindMetadata, change: func(r *release) {
			r.files[2] = compressed(make([]byte, 3*mib))
			sum := sha256.Sum256(r.files[2])
			r.update.Files[2].Size, r.update.Files[2].Sha256 = int64(len(r.files[2])), hex.EncodeToString(sum[:])
		}},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			f := newFixture(t)
			before, images := f.digests(), f.images()

			version := test.version
			if version == "" {
				version = versionB
			}

			r := newRelease(version)
			if test.change != nil {
				test.change(r)
			}

			stream := r.stream(f.key)
			if test.stream != nil {
				stream = test.stream(r, f.key)
			}

			digest := test.digest
			if digest == "" {
				digest = r.digest()
			}

			_, err := f.run(bytes.NewReader(stream), "stage", version, "stable", digest)
			f.refused(test.kind, err)
			f.untouched(before, images)

			if test.kind == kindInput {
				require.NoError(t, f.stage(versionB))
			}
		})
	}
}

func TestStageNeedsRoomAndTheOnlyLock(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	before, images := f.digests(), f.images()

	for _, full := range []string{f.staging, f.esp} {
		f.free = func(path string) (int64, error) {
			if path == full {
				return 8 * mib, nil
			}

			return 1 << 40, nil
		}

		f.refused(kindSpace, f.stage(versionB))
		f.untouched(before, images)
	}

	// The volume fills up while the release is unpacked.
	calls := 0
	f.free = func(string) (int64, error) {
		calls++

		return 1<<40 - int64(max(calls-3, 0))<<40, nil
	}

	f.refused(kindSpace, f.stage(versionB))
	require.Greater(t, calls, 3)
	f.untouched(before, images)

	f.free = func(string) (int64, error) { return 1 << 40, nil }

	// The first update waits for the rest of its release while the second one asks.
	in, feed := io.Pipe()
	first := make(chan error)
	stream := newRelease(versionB).stream(f.key)
	other := *f.machine

	go func() {
		first <- run(&other, []string{"stage", versionB, "stable", newRelease(versionB).digest()}, in, io.Discard)
	}()

	_, err := feed.Write(stream[:len(stream)/2])
	require.NoError(t, err)
	require.Equal(t, true, f.status()["busy"])
	f.refused(kindBusy, f.stage(versionC))

	_, err = f.run(nil, "reboot", versionB)
	f.refused(kindBusy, err)

	_, err = feed.Write(stream[len(stream)/2:])
	require.NoError(t, err)
	require.NoError(t, <-first)
	require.Equal(t, versionB, f.status()["pending"])
	require.Equal(t, false, f.status()["busy"])
}

func TestACutWriteLeavesTheRunningVersionAndStartsOver(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	before := f.digests()
	f.put(filepath.Join(f.esp, ".#sysupdateArcaOS_"+versionB+"+3-0.efi0123"), "left by an earlier cut")
	f.writer("exit 9")
	f.refused(kindInternal, f.stage(versionB))
	require.Equal(t, []string{versionA + ".efi"}, f.images())
	require.Nil(t, f.status()["pending"])

	after := f.digests()
	for _, number := range []int{1, 2, 3, 4, 8, 9, 10} {
		require.Equal(t, before[number], after[number], "partition %d", number)
	}

	f.writer("")
	require.NoError(t, f.stage(versionB))
	require.Equal(t, versionB, f.status()["pending"])

	// A cut while FAT renames the boot image leaves it empty under its final name, and systemd-boot skips it.
	require.NoError(t, os.Truncate(f.file(versionB+"+0-0.efi"), 0))
	require.Nil(t, f.status()["pending"])

	_, err := f.run(nil, "reboot", versionB)
	f.refused(kindState, err)
	require.NoError(t, f.stage(versionB))
	require.Equal(t, versionB, f.status()["pending"])
	require.Equal(t, []string{versionA + ".efi", versionB + "+0-0.efi"}, f.images())
}

func TestTheRunningSlotIsNeverGuessed(t *testing.T) {
	t.Parallel()

	for name, change := range map[string]func(f *fixture){
		"no root hash":           func(f *fixture) { f.put(f.cmdline, "rw quiet\n") },
		"a root hash of neither": func(f *fixture) { f.boot(versionC) },
		"a foreign slot type": func(f *fixture) {
			require.NoError(f.t, command("sfdisk", "--part-type", f.image(), "6", slotTypes[0]).Run())
		},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			f := newFixture(t)
			change(f)

			before, images := f.digests(), f.images()
			f.refused(kindState, f.stage(versionB))
			f.untouched(before, images)
		})
	}
}
