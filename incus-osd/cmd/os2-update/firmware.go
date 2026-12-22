package main

import (
	"bytes"
	"crypto"
	"crypto/x509"
	"os"
	"path/filepath"
	"slices"

	"github.com/foxboron/go-uefi/efi/signature"
	"golang.org/x/sys/unix"

	"github.com/lxc/incus-os/incus-osd/internal/util"
)

const (
	globalVariable   = "8be4df61-93ca-11d2-aa0d-00e098032b8c"
	securityDatabase = "d719b2cb-3d3a-4596-a3bc-dad00e67656f"
	// FIBMAP of linux/fs.h gives the place of a file's block on its volume.
	fibmap = 1
)

func (m *machine) variable(name string, vendor string) []byte {
	data, err := os.ReadFile(filepath.Join(m.efivars, name+"-"+vendor))
	if err != nil || len(data) < 4 {
		return nil
	}

	// The first four bytes are the attributes.
	return data[4:]
}

// keyDatabase is one of the firmware's lists of keys and hashes, or nothing where it cannot be read.
func (m *machine) keyDatabase(name string) signature.SignatureDatabase {
	database, err := signature.ReadSignatureDatabase(bytes.NewReader(m.variable(name, securityDatabase)))
	if err != nil {
		return nil
	}

	return database
}

// bootable refuses a boot image that Secure Boot would not start. systemd-boot returns to the firmware then, which can
// wait for a person instead of trying again.
func (m *machine) bootable(path string) error {
	if !bytes.Equal(m.variable("SecureBoot", globalVariable), []byte{1}) {
		return nil
	}

	// Firmware that hides its keys still checks them itself.
	allowed, denied := m.keyDatabase("db"), m.keyDatabase("dbx")
	if len(allowed) == 0 {
		return nil
	}

	file, err := os.Open(path)
	if err != nil {
		return err
	}

	defer func() { _ = file.Close() }()

	image, err := util.ParseAuthenticode(file)
	if err != nil {
		return fail(kindMetadata, "the boot image of the release has no readable signature")
	}

	hash := image.Hash(crypto.SHA256)

	for _, list := range denied {
		if slices.ContainsFunc(list.Signatures, func(s signature.SignatureData) bool { return bytes.Equal(s.Data, hash) }) {
			return fail(kindMetadata, "the firmware of this machine has revoked the boot image of the release")
		}
	}

	for _, cert := range certificates(allowed) {
		ok, err := util.VerifyAuthenticode(image, cert)
		if err != nil || !ok {
			continue
		}

		if !slices.ContainsFunc(certificates(denied), cert.Equal) {
			return nil
		}
	}

	return fail(kindMetadata, "the firmware of this machine does not trust the key that signed the boot image of the release")
}

func certificates(database signature.SignatureDatabase) []*x509.Certificate {
	found := []*x509.Certificate{}

	for _, list := range database {
		for _, entry := range list.Signatures {
			cert, err := x509.ParseCertificate(entry.Data)
			if err == nil {
				found = append(found, cert)
			}
		}
	}

	return found
}

// place is where the first block of a file lies on its volume, or -1 where the file system does not tell.
func place(path string) int {
	file, err := os.Open(path)
	if err != nil {
		return -1
	}

	defer func() { _ = file.Close() }()

	block, err := unix.IoctlGetInt(int(file.Fd()), fibmap)
	if err != nil {
		return -1
	}

	return block
}
