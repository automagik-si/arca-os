package main

import (
	"bytes"
	"crypto/x509"
	"debug/pe"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"encoding/pem"
	"os"
	"path/filepath"
	"strings"

	"github.com/lxc/incus-os/incus-osd/internal/util"
)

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

type tpmToken struct {
	Type      string `json:"type"`
	PolicyKey string `json:"tpm2_pubkey"`
}

// luksTokens reads the TPM entries of an encrypted volume from its header, without unlocking it.
func (*machine) luksTokens(disk string, p partition) ([]tpmToken, bool) {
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

// unlocks says whether the TPM would open a volume for a boot image whose PCR policy is signed with key. An entry without
// a policy key, or with one of another form, asks for the same PCR 7 only, which sameSigner compares.
func (m *machine) unlocks(disk string, p partition, key []byte) error {
	tokens, _ := m.luksTokens(disk, p)

	for _, token := range tokens {
		text, _ := base64.StdEncoding.DecodeString(token.PolicyKey)

		block, _ := pem.Decode(text)
		if block == nil || bytes.Equal(block.Bytes, key) {
			return nil
		}
	}

	return fail(kindMetadata, "the release is signed with another key than the one the TPM opens %s for, so the data would stay locked", p.Name)
}

// sameSigner keeps PCR 7 as it is. The firmware records there which of its keys a boot image was signed with.
func (m *machine) sameSigner(installed string, release string) error {
	if !bytes.Equal(m.variable("SecureBoot", globalVariable), []byte{1}) {
		return nil
	}

	allowed := m.keyDatabase("db")
	if len(allowed) == 0 {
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

// opens refuses a release that would start and find its data locked. Volumes that the TPM does not open, such as those of
// a machine without one, ask nothing of a release. Only two keys that were read and differ are a reason to refuse: a machine
// is installed once, and a version that does not start falls back.
func (m *machine) opens(s *state, release string) error {
	sealed := []partition{}

	for _, p := range s.table {
		tokens, _ := m.luksTokens(s.disk, p)
		// These are root, arca-state and arca-engine. What comes after them belongs to the owner.
		if p.number >= 8 && p.number <= 10 && len(tokens) > 0 {
			sealed = append(sealed, p)
		}
	}

	if len(sealed) == 0 {
		return nil
	}

	image, err := readImage(release)
	if err != nil || len(image.policyKey) == 0 {
		m.notef("the release does not show its policy key, so only a start can tell whether the TPM opens the data for it")
	} else {
		for _, p := range sealed {
			err = m.unlocks(s.disk, p, image.policyKey)
			if err != nil {
				return err
			}
		}
	}

	if !bytes.Equal(m.variable("SecureBoot", globalVariable), []byte{1}) {
		return nil
	}

	// The build signs the policy and the boot image with one key, so the policy key already tells most other signers.
	current := s.entry(s.version)
	if current == nil {
		m.notef("the boot image of the running version is lost, so its Secure Boot key is not compared with the release")

		return nil
	}

	running := filepath.Join(m.esp, current.file)

	_, err = signerOf(running, certificates(m.keyDatabase("db")))
	if err != nil {
		m.notef("the Secure Boot key of the running version is not compared with the release: %v", err)

		return nil
	}

	return m.sameSigner(running, release)
}
