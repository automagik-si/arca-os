package main

import (
	"bytes"
	"crypto"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/foxboron/go-uefi/efi/signature"
	"github.com/foxboron/go-uefi/efi/util"
	"github.com/stretchr/testify/require"

	"github.com/lxc/incus-os/incus-osd/internal/arca/petest"
	osutil "github.com/lxc/incus-os/incus-osd/internal/util"
)

// TestMain lets a test run this helper as a process of its own, against its own machine.
func TestMain(m *testing.M) {
	dir := os.Getenv("OS2_UPDATE_TEST_MACHINE")
	if dir == "" {
		m.Run()

		return
	}

	os.Exit(start(testMachine(dir), os.Args[1:]))
}

func (f *fixture) process(stream []byte, args ...string) *exec.Cmd {
	cmd := command(os.Args[0], args...)
	cmd.Stdin = bytes.NewReader(stream)

	cmd.Env = append(os.Environ(), "OS2_UPDATE_TEST_MACHINE="+f.dir, "SYSTEMD_LOG_LEVEL=debug", "LD_LIBRARY_PATH=/nowhere")

	return cmd
}

// The writer goes on when only the helper is killed, so it must keep the lock.
func TestAWriterThatOutlivesTheHelperKeepsTheLock(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	begun, finish := filepath.Join(f.dir, "begun"), filepath.Join(f.dir, "finish")
	require.NoError(t, command("mkfifo", begun, finish).Run())
	f.writer(`[ "$number" != 5 ] || { echo >` + begun + "; cat " + finish + "; }")

	r := newRelease(versionB)
	helper := f.process(r.stream(f.key), "stage", versionB, "stable", r.digest())
	require.NoError(t, helper.Start())

	_, err := os.ReadFile(begun)
	require.NoError(t, err)
	require.NoError(t, helper.Process.Kill())
	require.Error(t, helper.Wait())

	require.Equal(t, true, f.status()["busy"])
	f.refused(kindBusy, f.stage(versionC))
	f.put(finish, "")
	require.Eventually(t, func() bool { return !f.busy() }, 20*time.Second, 10*time.Millisecond)
	f.writer("")
	require.NoError(t, f.stage(versionC))
}

func TestTheWriterGetsNothingFromTheCallersEnvironment(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	seen := filepath.Join(f.dir, "environment")
	f.writer("tr '\\0' '\\n' </proc/$$/environ >" + seen)

	r := newRelease(versionB)
	out, err := f.process(r.stream(f.key), "stage", versionB, "stable", r.digest()).CombinedOutput()
	require.NoError(t, err, string(out))

	environment, err := os.ReadFile(seen)
	require.NoError(t, err)
	require.Equal(t, "PATH=/usr/sbin:/usr/bin\n", string(environment))
}

// A writer that reports success is not believed.
func TestStageComparesTheDiskWithWhatItWas(t *testing.T) {
	t.Parallel()

	for name, change := range map[string]string{
		"the running slot was renumbered": "sfdisk --quiet --part-uuid @disk@ 4 11111111-1111-1111-1111-111111111111",
		"the state partition was renamed": "sfdisk --quiet --part-label @disk@ 9 other",
		"the last partition is gone":      "sfdisk --quiet --delete @disk@ 10",
		"the engine changed its type":     "sfdisk --quiet --part-type @disk@ 10 4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709",
		"there is no boot image":          "rm @esp@/ArcaOS_" + versionB + "+0-0.efi",
		"the boot image is empty":         ": >@esp@/ArcaOS_" + versionB + "+0-0.efi",
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			f := newFixture(t)
			script, err := os.ReadFile(f.sysupdate)
			require.NoError(t, err)
			f.put(f.sysupdate, string(script)+"\n"+strings.NewReplacer("@disk@", f.image(), "@esp@", f.esp).Replace(change)+"\n")
			f.refused(kindInternal, f.stage(versionB))
		})
	}
}

// The digests of the release cover what was written, so one changed byte anywhere on the disk is noticed.
func TestStageReadsBackWhatItWrote(t *testing.T) {
	t.Parallel()

	for name, test := range map[string]struct {
		partition int
		offset    int64
	}{
		"the start of /usr": {partition: 5},
		"the end of /usr":   {partition: 5, offset: 6*mib - 1},
		"the hash tree":     {partition: 6, offset: 3},
		"the signature":     {partition: 7, offset: 3},
		"the boot image":    {},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			f := newFixture(t)
			table, err := f.table(f.image())
			require.NoError(t, err)

			script, err := os.ReadFile(f.sysupdate)
			require.NoError(t, err)

			target, offset := f.file(versionB+"+0-0.efi"), test.offset
			if test.partition > 0 {
				target, offset = f.image(), table[test.partition-1].Start*512+test.offset
			}

			damage := fmt.Sprintf("printf X | dd of=%s bs=1 seek=%d conv=notrunc status=none\n", target, offset)
			f.put(f.sysupdate, string(script)+damage)
			f.refused(kindInternal, f.stage(versionB))
			require.Equal(t, []string{versionA + ".efi"}, f.images())
			require.Nil(t, f.status()["pending"])

			f.writer("")
			require.NoError(t, f.stage(versionB))
		})
	}
}

// The kernel can still hold what the writer wrote to a partition while the disk has the old content.
func TestStageReadsTheDiskAfterTheWriterReachedIt(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	table, err := f.table(f.image())
	require.NoError(t, err)

	script, err := os.ReadFile(f.sysupdate)
	require.NoError(t, err)

	first := table[4].Start * 512
	f.put(f.sysupdate, string(script)+fmt.Sprintf("printf X | dd of=%s bs=1 seek=%d conv=notrunc status=none\n", f.image(), first))

	nodes := []string{}
	f.sync = func(node string) error {
		nodes = append(nodes, node)
		if node == table[4].Node {
			f.overwrite(5, []byte("u"))
		}

		return nil
	}

	require.NoError(t, f.stage(versionB))
	require.ElementsMatch(t, []string{table[4].Node, table[5].Node, table[6].Node}, nodes)

	// What the disk holds decides, not whether it could be told to hurry.
	f.sync = func(string) error { return os.ErrInvalid }
	require.NoError(t, os.Remove(f.file(versionB+"+0-0.efi")))
	f.refused(kindInternal, f.stage(versionB))
	require.Equal(t, []string{versionA + ".efi"}, f.images())
	f.writer("")
	require.NoError(t, f.stage(versionB))
	// The same slot again, without a restart in between.
	require.NoError(t, f.stage(versionC))
	require.Equal(t, versionC, f.status()["pending"])
}

// The cache of the disk still has the version that was staged before in this slot. A disk of a test is one file and has one
// cache, so here the old content stays until the helper asks the kernel to forget it.
func TestStageForgetsWhatTheKernelReadBefore(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	table, err := f.table(f.image())
	require.NoError(t, err)

	script, err := os.ReadFile(f.sysupdate)
	require.NoError(t, err)
	require.NoError(t, f.stage(versionB))

	first := table[4].Start * 512
	f.put(f.sysupdate, string(script)+fmt.Sprintf("printf X | dd of=%s bs=1 seek=%d conv=notrunc status=none\n", f.image(), first))

	f.forget = func(file *os.File, start int64, size int64) {
		if file.Name() == f.image() && start == first && size > 0 {
			f.overwrite(5, []byte("u"))
		}
	}

	require.NoError(t, f.stage(versionC))
	require.Equal(t, versionC, f.status()["pending"])
}

// A power cut must not find a boot image whose slot is not on the disk, nor lose one that was announced.
func TestTheBootPartitionIsFlushedAroundEveryStep(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	f.healthy()
	require.NoError(t, f.stage(versionB))
	f.approve(versionB)

	steps := []string{}
	f.flush = func(path string) error {
		if path == f.esp {
			steps = append(steps, strings.Join(f.images(), " "))
		}

		return nil
	}

	require.NoError(t, f.stage(versionC))
	require.Equal(t, []string{versionB + ".efi", versionB + ".efi " + versionC + "+0-0.efi"}, steps[len(steps)-2:])

	steps = nil
	_, err := f.run(nil, "reboot", versionC)
	require.NoError(t, err)
	require.Equal(t, []string{versionB + ".efi " + versionC + "+3-0.efi"}, steps)

	f.start(versionC, 3)

	steps = nil

	f.healthy()
	require.Equal(t, []string{versionB + ".efi " + versionC + ".efi"}, steps)
}

func TestLeftoversOfACutUpdateMakeRoom(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	saved := filepath.Join(f.machine.boot, "FSCK0000.REC")
	f.put(saved, strings.Repeat("x", 2*mib))
	f.put(filepath.Join(f.esp, ".#sysupdateArcaOS_"+versionB+".efi0123456789abcdef"), strings.Repeat("x", mib))
	f.free = func(path string) (int64, error) {
		if path == f.esp {
			return espReserve - 2*mib, nil
		}

		return 1 << 40, nil
	}

	require.NoError(t, f.stage(versionB))
	require.NoFileExists(t, saved)
	require.Equal(t, []string{versionA + ".efi", versionB + "+0-0.efi"}, f.images())
}

func (f *fixture) trust(name string) ed25519.PrivateKey {
	f.t.Helper()

	public, private, err := ed25519.GenerateKey(rand.Reader)
	require.NoError(f.t, err)
	f.put(filepath.Join(f.machine.image, "update-keys", name+".pub"), string(public))

	return private
}

func TestEitherKeyOfTheImageSignsUntilAReleaseRetiresOne(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	release, offline := f.key, f.trust("offline")
	keys := filepath.Join(f.machine.image, "update-keys")
	stolen := filepath.Join(keys, "retired", "stolen.pub")

	require.Len(t, f.status()["keys"], 2)

	// A wrong file in the folder is not a key.
	f.put(filepath.Join(keys, "short.pub"), "short")
	require.Len(t, f.status()["keys"], 2)

	f.healthy()

	require.NoError(t, f.stage(versionB))
	require.NoError(t, os.Remove(f.file(versionB+"+0-0.efi")))

	f.key = offline
	require.NoError(t, f.stage(versionB))

	// Version B brings a new key and retires the release key. It counts from the confirmation on.
	_, err := f.run(nil, "reboot", versionB)
	require.NoError(t, err)
	f.start(versionB, 3)

	old, err := os.ReadFile(filepath.Join(keys, "release.pub"))
	require.NoError(t, err)
	f.put(stolen, string(old))
	fresh := f.trust("release")
	require.Len(t, f.status()["keys"], 2)
	f.healthy()

	f.key = release
	f.refused(kindSignature, f.stage(versionC))

	// The older version still carries the retired key and must not trust it again after a rollback.
	_, err = f.run(nil, "rollback", versionA)
	require.NoError(t, err)
	f.start(versionA, 3)
	f.put(filepath.Join(keys, "release.pub"), string(old))
	require.NoError(t, os.Remove(stolen))
	f.healthy()
	require.Len(t, f.status()["keys"], 1)
	f.refused(kindSignature, f.stage(versionC))

	f.key = fresh
	f.refused(kindSignature, f.stage(versionC))

	f.key = offline
	require.NoError(t, f.stage(versionC))

	// Without any key nothing could ever be installed again, so the last ones stay.
	require.NoError(t, os.Remove(filepath.Join(keys, "offline.pub")))
	require.Len(t, f.status()["keys"], 1)
}

func (f *fixture) setVariable(name string, vendor string, value []byte) {
	f.t.Helper()
	f.put(filepath.Join(f.efivars, name+"-"+vendor), string(append([]byte{7, 0, 0, 0}, value...)))
}

// database sets one of the firmware's lists to certificates and hashes.
func (f *fixture) database(name string, entries ...[]byte) {
	f.t.Helper()

	database := signature.NewSignatureDatabase()

	for _, entry := range entries {
		kind := signature.CERT_X509_GUID
		if len(entry) == sha256.Size {
			kind = signature.CERT_SHA256_GUID
		}

		require.NoError(f.t, database.Append(kind, util.EFIGUID{}, entry))
	}

	f.setVariable(name, securityDatabase, database.Bytes())
}

func (f *fixture) firmware(secure byte, allowed []byte, denied []byte) {
	f.t.Helper()
	f.setVariable("SecureBoot", globalVariable, []byte{secure})
	f.database("db", allowed)

	if denied != nil {
		f.database("dbx", denied)
	}
}

func TestABootImageThatTheFirmwareWouldRefuseIsNotStaged(t *testing.T) {
	t.Parallel()

	image, cert := petest.Signed(t)
	_, other := petest.Signer(t)
	changed := bytes.Clone(image)
	changed[0x210] ^= 1

	parsed, err := osutil.ParseAuthenticode(bytes.NewReader(image))
	require.NoError(t, err)

	for name, test := range map[string]struct {
		image   []byte
		secure  byte
		allowed []byte
		denied  []byte
		refused bool
	}{
		"signed by a key of the firmware": {image: image, secure: 1, allowed: cert.Raw},
		"signed by another key":           {image: image, secure: 1, allowed: other.Raw, refused: true},
		"signed by a revoked key":         {image: image, secure: 1, allowed: cert.Raw, denied: cert.Raw, refused: true},
		"a revoked image":                 {image: image, secure: 1, allowed: cert.Raw, denied: parsed.Hash(crypto.SHA256), refused: true},
		"changed after signing":           {image: changed, secure: 1, allowed: cert.Raw, refused: true},
		"not signed":                      {image: petest.Unsigned(), secure: 1, allowed: cert.Raw, refused: true},
		"without Secure Boot":             {image: petest.Unsigned(), allowed: cert.Raw},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			f := newFixture(t)
			f.firmware(test.secure, test.allowed, test.denied)
			before, images := f.digests(), f.images()

			r := newRelease(versionB)
			r.files[0] = compressed(test.image)
			sum := sha256.Sum256(r.files[0])
			r.update.Files[0].Size, r.update.Files[0].Sha256 = int64(len(r.files[0])), hex.EncodeToString(sum[:])

			err := f.send("stage", r)
			if !test.refused {
				require.NoError(t, err)

				return
			}

			f.refused(kindMetadata, err)
			f.untouched(before, images)
		})
	}
}

func TestAnErrorIsOneLineOfJSON(t *testing.T) {
	t.Parallel()

	f := newFixture(t)

	out, err := f.process(nil, "stage", versionB).Output()
	require.Error(t, err)

	answer := map[string]string{}
	require.NoError(t, json.Unmarshal(out, &answer))
	require.Equal(t, kindInput, answer["error"])
	require.Contains(t, answer["message"], "Usage")

	for _, args := range [][]string{
		{},
		{"install"},
		{"status", versionB},
		{"reboot", "../" + versionB},
		{"rollback", "1"},
		{"stage", versionB, "../stable", newRelease(versionB).digest()},
		{"stage", versionB, "stable", "0"},
	} {
		_, err = f.run(nil, args...)
		f.refused(kindInput, err)
	}
}
