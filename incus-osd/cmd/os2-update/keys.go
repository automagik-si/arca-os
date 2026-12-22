package main

import (
	"bytes"
	"crypto/ed25519"
	"os"
	"path/filepath"
	"slices"
)

// readKeys returns the raw Ed25519 public keys in a directory of the read-only image.
func readKeys(dir string) [][]byte {
	files, _ := filepath.Glob(filepath.Join(dir, "*.pub"))
	keys := [][]byte{}

	for _, file := range files {
		key, err := os.ReadFile(file)
		if err == nil && len(key) == ed25519.PublicKeySize {
			keys = append(keys, key)
		}
	}

	return keys
}

func without(keys [][]byte, gone [][]byte) [][]byte {
	return slices.DeleteFunc(slices.Clone(keys), func(key []byte) bool {
		return slices.ContainsFunc(gone, func(g []byte) bool { return bytes.Equal(g, key) })
	})
}

func (m *machine) retiredKeys() [][]byte {
	return readKeys(filepath.Join(m.image, "update-keys", "retired"))
}

// keys are the image's update keys, each good on its own, less those a confirmed version withdrew. A retirement never
// leaves the machine without a key, since nothing could be installed after that.
func (m *machine) keys(h *history) ([][]byte, error) {
	image := readKeys(filepath.Join(m.image, "update-keys"))
	if len(image) == 0 {
		return nil, fail(kindState, "this image has no update key")
	}

	kept := without(image, append(m.retiredKeys(), h.Retired...))
	if len(kept) == 0 {
		return image, nil
	}

	return kept, nil
}

func signedBy(keys [][]byte, message []byte, signature []byte) bool {
	return slices.ContainsFunc(keys, func(key []byte) bool { return ed25519.Verify(key, message, signature) })
}
