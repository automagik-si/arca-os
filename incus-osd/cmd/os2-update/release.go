package main

import (
	"compress/gzip"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	apiupdate "github.com/lxc/incus-os/incus-osd/api/images"
)

const (
	maxMetadata = 1 << 20
	// The build allows 480 MiB, so that two fit in the 1 GiB ESP of the machines installed first. The free space decides here.
	maxUKI = 600 << 20
	// No artifact compresses to more than its slot plus gzip's own framing.
	gzipOverhead = 4 << 20
)

var (
	versionPattern = regexp.MustCompile(`^[0-9]{12}$`)
	channelPattern = regexp.MustCompile(`^[a-z]{1,16}$`)
	digestPattern  = regexp.MustCompile(`^[0-9a-f]{64}$`)
	faultPattern   = regexp.MustCompile(`^[a-z][a-z-]{0,31}$`)
)

// artifact is one file of a release, bound to its slot by its name.
type artifact struct {
	kind   apiupdate.UpdateFileType
	name   string
	sha256 string
	size   int64
	limit  int64

	// unpacked is the SHA-256 and the length of the content, once it was received.
	unpacked content
}

type content struct {
	sha256 string
	size   int64
}

// request is the release the owner approved, as Arca names it. Everything in it is compared with the signed metadata.
type request struct {
	version string
	channel string
	digest  string
	retry   bool
}

// readRelease reads the signature, the metadata length and the metadata, and checks them before anything else is read.
func readRelease(in io.Reader, keys [][]byte, origin string, want request, slot slot) ([]artifact, error) {
	header := make([]byte, ed25519.SignatureSize+4)

	_, err := io.ReadFull(in, header)
	if err != nil {
		return nil, fail(kindInput, "the release ended before its metadata")
	}

	length := binary.BigEndian.Uint32(header[ed25519.SignatureSize:])
	if length == 0 || length > maxMetadata {
		return nil, fail(kindMetadata, "the release metadata has an impossible length")
	}

	raw := make([]byte, length)

	_, err = io.ReadFull(in, raw)
	if err != nil {
		return nil, fail(kindInput, "the release ended before its metadata")
	}

	if !signedBy(keys, raw, header[:ed25519.SignatureSize]) {
		return nil, fail(kindSignature, "the release is not signed by a key this image trusts")
	}

	digest := sha256.Sum256(raw)
	if hex.EncodeToString(digest[:]) != want.digest {
		return nil, fail(kindVersion, "the signed release is not the one that was approved")
	}

	return parseRelease(raw, origin, want, slot)
}

func parseRelease(raw []byte, origin string, want request, slot slot) ([]artifact, error) {
	var update apiupdate.Update

	err := json.Unmarshal(raw, &update)
	if err != nil || update.Format != "1.0" {
		return nil, fail(kindMetadata, "the release metadata cannot be read")
	}

	if update.Version != want.version {
		return nil, fail(kindVersion, "the signed release is version %.32q, not %s", update.Version, want.version)
	}

	if !slices.Contains(update.Channels, want.channel) {
		return nil, fail(kindMetadata, "version %s is not released for the %s channel", want.version, want.channel)
	}

	// The tree's origin names the encryption and Secure Boot profile, which an update must never change.
	if update.Origin != origin {
		return nil, fail(kindMetadata, "the release is for %.80q and this image takes only %q", update.Origin, origin)
	}

	name := `x86_64/ArcaOS_` + want.version
	wanted := map[apiupdate.UpdateFileType]struct {
		name  *regexp.Regexp
		limit int64
	}{
		apiupdate.UpdateFileTypeUpdateUsr:                {regexp.MustCompile(`^` + name + `\.usr-x86-64\.[0-9a-f]{32}\.raw\.gz$`), slot.data.bytes()},
		apiupdate.UpdateFileTypeUpdateUsrVerity:          {regexp.MustCompile(`^` + name + `\.usr-x86-64-verity\.[0-9a-f]{32}\.raw\.gz$`), slot.verity.bytes()},
		apiupdate.UpdateFileTypeUpdateUsrVeritySignature: {regexp.MustCompile(`^` + name + `\.usr-x86-64-verity-sig\.[0-9a-f]{32}\.raw\.gz$`), slot.signature.bytes()},
		apiupdate.UpdateFileTypeUpdateEFI:                {regexp.MustCompile(`^` + name + `\.efi\.gz$`), maxUKI},
	}

	artifacts := []artifact{}

	for _, file := range update.Files {
		part, ok := wanted[file.Type]
		if !ok || file.Component != apiupdate.UpdateFileComponentOS || file.Architecture != apiupdate.UpdateFileArchitecture64BitX86 {
			continue
		}

		digest, err := hex.DecodeString(file.Sha256)
		if err != nil || len(digest) != sha256.Size || !part.name.MatchString(file.Filename) {
			return nil, fail(kindMetadata, "the release names a file this image cannot place")
		}

		if file.Size <= 0 || file.Size > part.limit+gzipOverhead {
			return nil, fail(kindMetadata, "a file of the release is larger than its slot")
		}

		for _, other := range artifacts {
			if other.kind == file.Type {
				return nil, fail(kindMetadata, "the release names two files for one slot")
			}
		}

		artifacts = append(artifacts, artifact{
			kind:   file.Type,
			name:   strings.TrimSuffix(filepath.Base(file.Filename), ".gz"),
			sha256: strings.ToLower(file.Sha256),
			size:   file.Size,
			limit:  part.limit,
		})
	}

	if len(artifacts) != len(wanted) {
		return nil, fail(kindMetadata, "the release lacks a part of the operating system")
	}

	return artifacts, nil
}

// receive unpacks one artifact into dir. The digest covers the very bytes that were unpacked, so no copy can differ.
func (a *artifact) receive(in io.Reader, dir string, room func(need int64) error) error {
	out, err := os.OpenFile(filepath.Join(dir, a.name), os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}

	defer func() { _ = out.Close() }()

	hash := sha256.New()
	body := &io.LimitedReader{R: in, N: a.size}
	tee := io.TeeReader(body, hash)

	unpacked, unpackErr := unpack(tee, out, a.limit, room)

	var full *failure
	if errors.As(unpackErr, &full) && full.Kind == kindSpace {
		return unpackErr
	}

	// Read what gzip left behind, so the digest always covers the whole file.
	_, err = io.Copy(io.Discard, tee)
	if err != nil || body.N != 0 {
		return fail(kindInput, "the release ended before %s was complete", a.name)
	}

	if hex.EncodeToString(hash.Sum(nil)) != a.sha256 {
		return fail(kindSignature, "%s does not match its signed digest", a.name)
	}

	if unpackErr != nil {
		return unpackErr
	}

	err = out.Truncate(unpacked.size)
	if err != nil {
		return err
	}

	a.unpacked = unpacked

	err = out.Sync()
	if err != nil {
		return err
	}

	return out.Close()
}

// unpack writes at most limit bytes and leaves zero blocks as holes, since most of a slot is empty.
func unpack(in io.Reader, out *os.File, limit int64, room func(need int64) error) (content, error) {
	reader, err := gzip.NewReader(in)
	if err != nil {
		return content{}, fail(kindMetadata, "a file of the release is not gzip data")
	}

	defer func() { _ = reader.Close() }()

	block := make([]byte, 1<<20)
	offset := int64(0)
	hash := sha256.New()

	for {
		n, readErr := fill(reader, block)

		if offset+int64(n) > limit {
			return content{}, fail(kindMetadata, "a file of the release unpacks to more than its slot")
		}

		if !zero(block[:n]) {
			err = room(int64(n))
			if err != nil {
				return content{}, err
			}

			_, err = out.WriteAt(block[:n], offset)
			if err != nil {
				return content{}, fail(kindSpace, "could not store the release: %v", err)
			}
		}

		_, _ = hash.Write(block[:n])
		offset += int64(n)

		if errors.Is(readErr, io.EOF) {
			break
		}

		if readErr != nil {
			return content{}, fail(kindMetadata, "a file of the release is damaged")
		}
	}

	if offset == 0 {
		return content{}, fail(kindMetadata, "a file of the release is empty")
	}

	return content{sha256: hex.EncodeToString(hash.Sum(nil)), size: offset}, nil
}

// fill reads a whole block. Unlike io.ReadFull it keeps a clean end apart from data that was cut short.
func fill(in io.Reader, block []byte) (int, error) {
	n := 0

	for n < len(block) {
		count, err := in.Read(block[n:])
		n += count

		if err != nil {
			return n, err
		}
	}

	return n, nil
}

func zero(block []byte) bool {
	for _, b := range block {
		if b != 0 {
			return false
		}
	}

	return true
}
