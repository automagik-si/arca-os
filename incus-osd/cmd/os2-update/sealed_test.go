package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"

	apiupdate "github.com/lxc/incus-os/incus-osd/api/images"
	"github.com/lxc/incus-os/incus-osd/internal/arca/petest"
)

// uki makes a boot image with the sections the helper reads.
func uki(version string, policyKey string) []byte {
	data, verity, _ := hashes(version)

	return petest.Image(
		petest.Section{Name: ".osrel", Content: "ID=debian\nIMAGE_VERSION=\"" + version + "\"\n"},
		petest.Section{Name: ".cmdline", Content: "usrhash=" + data + verity + " rw root=/dev/mapper/root\x00"},
		petest.Section{Name: ".pcrpkey", Content: policyKey},
	)
}

func policyKey(t *testing.T) string {
	t.Helper()

	public, _, err := ed25519.GenerateKey(rand.Reader)
	require.NoError(t, err)

	der, err := x509.MarshalPKIXPublicKey(public)
	require.NoError(t, err)

	return string(pem.EncodeToMemory(&pem.Block{Type: "PUBLIC KEY", Bytes: der}))
}

// seal writes the LUKS2 header of a data partition as systemd-repart leaves it. Without a key the TPM has no part in it.
func (f *fixture) seal(number int, key string) {
	f.t.Helper()

	tokens := map[string]any{"1": map[string]any{"type": "systemd-recovery"}}
	if key != "" {
		tokens["0"] = map[string]any{"type": "systemd-tpm2", "tpm2-pcrs": []int{7}, "tpm2_pubkey_pcrs": []int{11}, "tpm2_pubkey": base64.StdEncoding.EncodeToString([]byte(key))}
	}

	header, err := json.Marshal(map[string]any{"tokens": tokens})
	require.NoError(f.t, err)

	block := make([]byte, 16384)
	copy(block, "LUKS\xba\xbe\x00\x02")
	binary.BigEndian.PutUint64(block[8:], 16384)
	copy(block[4096:], header)
	f.overwrite(number, block)
}

func (f *fixture) overwrite(number int, content []byte) {
	f.t.Helper()

	table, err := f.table(f.image())
	require.NoError(f.t, err)

	disk, err := os.OpenFile(f.image(), os.O_WRONLY, 0)
	require.NoError(f.t, err)

	_, err = disk.WriteAt(content, table[number-1].Start*512)
	require.NoError(f.t, err)
	require.NoError(f.t, disk.Close())
}

// with replaces the boot image of a release.
func (r *release) with(image []byte) *release {
	for i := range r.update.Files {
		if r.update.Files[i].Type != apiupdate.UpdateFileTypeUpdateEFI {
			continue
		}

		r.files[i] = compressed(image)
		sum := sha256.Sum256(r.files[i])
		r.update.Files[i].Sha256, r.update.Files[i].Size = hex.EncodeToString(sum[:]), int64(len(r.files[i]))
	}

	return r
}

func TestAReleaseThatCannotOpenTheDataIsNotStaged(t *testing.T) {
	t.Parallel()

	first, second := policyKey(t), policyKey(t)
	key, cert := petest.Signer(t)
	spare, other := petest.Signer(t)
	signed := func(version string) []byte { return petest.Sign(t, uki(version, first), key, cert) }

	for name, test := range map[string]struct {
		// sealed is the policy key of each volume: none for one that is not encrypted, and "" for one without the TPM.
		sealed    map[int]string
		secure    bool
		disabled  bool
		hidden    bool
		installed []byte
		image     []byte
		words     string
	}{
		"the same keys":       {sealed: map[int]string{8: first, 9: first, 10: first}, secure: true, installed: signed(versionA), image: signed(versionB)},
		"without Secure Boot": {sealed: map[int]string{8: first, 9: first, 10: first}, installed: uki(versionA, first), image: uki(versionB, first)},
		"another policy key": {
			sealed: map[int]string{8: first, 9: first, 10: first}, words: "another key",
			installed: uki(versionA, first), image: uki(versionB, second),
		},
		"another policy key for one volume": {
			sealed: map[int]string{8: first, 9: first, 10: second}, words: "arca-engine",
			installed: uki(versionA, first), image: uki(versionB, first),
		},
		"no policy key": {
			sealed: map[int]string{8: first, 9: first, 10: first}, words: "another key",
			installed: uki(versionA, first), image: uki(versionB, ""),
		},
		"a boot image that cannot be read": {
			sealed: map[int]string{8: first, 9: first, 10: first}, words: "boot image",
			installed: uki(versionA, first), image: []byte("not a program"),
		},
		"another Secure Boot key": {
			sealed: map[int]string{8: first, 9: first, 10: first}, secure: true, words: "another Secure Boot key",
			installed: signed(versionA), image: petest.Sign(t, uki(versionB, first), spare, other),
		},
		// PCR 7 then says only that Secure Boot is off.
		"another Secure Boot key without Secure Boot": {
			sealed: map[int]string{8: first, 9: first, 10: first}, secure: true, disabled: true,
			installed: signed(versionA), image: petest.Sign(t, uki(versionB, first), spare, other),
		},
		// The policy key still tells the signer, and refusing would end the updates of such a machine.
		"firmware that hides its keys": {
			sealed: map[int]string{8: first, 9: first, 10: first}, secure: true, hidden: true,
			installed: signed(versionA), image: signed(versionB),
		},
		// The machine cannot restart at all then.
		"the installed boot image is lost": {sealed: map[int]string{8: first, 9: first, 10: first}, secure: true, image: signed(versionB)},
		"a machine without a TPM":          {installed: uki(versionA, first), image: uki(versionB, second)},
		"a machine without a TPM and with Secure Boot": {
			secure: true, installed: signed(versionA), image: petest.Sign(t, uki(versionB, second), spare, other),
		},
		"volumes that a person unlocks": {
			sealed: map[int]string{8: "", 9: "", 10: ""}, installed: uki(versionA, first), image: uki(versionB, second),
		},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			f := newFixture(t)

			for number, key := range test.sealed {
				f.seal(number, key)
			}

			if test.secure {
				f.firmware(1, cert.Raw, nil)
				f.database("db", cert.Raw, other.Raw)
			}

			if test.disabled {
				f.setVariable("SecureBoot", globalVariable, []byte{0})
			}

			if test.hidden {
				require.NoError(t, os.Remove(filepath.Join(f.efivars, "db-"+securityDatabase)))
			}

			require.NoError(t, os.Remove(f.file(versionA+".efi")))

			if test.installed != nil {
				require.NoError(t, os.WriteFile(f.file(versionA+".efi"), test.installed, 0o600))
			}

			before, images := f.digests(), f.images()

			err := f.send("stage", newRelease(versionB).with(test.image))
			if test.words == "" {
				require.NoError(t, err)

				return
			}

			f.refused(kindMetadata, err)
			require.ErrorContains(t, err, test.words)
			f.untouched(before, images)
		})
	}
}
