package main

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"slices"
)

// attempt is a version this machine tried, with the digest of the signed release it came from.
type attempt struct {
	Version string `json:"version"`
	Digest  string `json:"digest,omitempty"`
	Reason  string `json:"reason,omitempty"`
}

// staged is what the inactive slot was written with.
type staged struct {
	attempt

	// Image is the SHA-256 of the unpacked boot image.
	Image string `json:"image,omitempty"`
}

// trial is the restart the owner approved last, with what worked before it.
type trial struct {
	attempt

	Probes []probe `json:"probes"`
	// Faults are the health checks that failed before it.
	Faults []string `json:"faults,omitempty"`
}

// history is what the helper remembers across versions, in a file only root can open. Another version of the helper reads
// it after an update and after a rollback, so a field may be added but never change its meaning.
type history struct {
	// Confirmed is the newest version that ever ran healthy here.
	Confirmed string    `json:"confirmed,omitempty"`
	Staged    *staged   `json:"staged,omitempty"`
	Trial     *trial    `json:"trial,omitempty"`
	Failed    []attempt `json:"failed,omitempty"`
	// Retired are the update keys a confirmed version withdrew.
	Retired [][]byte `json:"retired_keys,omitempty"`
}

// maxRecord bounds the record that rescue media leaves on the ESP.
const maxRecord = 64 << 10

func (m *machine) historyFile() string {
	return filepath.Join(m.records, "update-history.json")
}

// history never fails: without its memory the machine must still take a newer version.
func (m *machine) history(s *state) *history {
	h := &history{}

	data, err := os.ReadFile(m.historyFile())
	if err == nil && json.Unmarshal(data, h) != nil {
		h = &history{}
	}

	// It is newer than the trial in the history, since every approved restart and every confirmation removes it.
	outside := m.outside()
	if outside != nil && (outside.Version == s.version || outside.Version == s.inactive.version) {
		h.Trial = outside
	}

	return h
}

func (m *machine) outsideFile() string {
	return filepath.Join(m.boot, "arca-os2-trial.json")
}

// outside is the record of a version that rescue media put on trial. The media cannot reach the history, which is
// encrypted, and nobody signs the record, so it says only what to check.
func (m *machine) outside() *trial {
	info, err := os.Lstat(m.outsideFile())
	if err != nil || !info.Mode().IsRegular() || info.Size() > maxRecord {
		return nil
	}

	data, err := os.ReadFile(m.outsideFile())
	if err != nil {
		return nil
	}

	t := &trial{}

	err = json.Unmarshal(data, t)
	if err != nil || !versionPattern.MatchString(t.Version) || !digestPattern.MatchString(t.Digest) {
		return nil
	}

	return t
}

// forgetOutside removes that record before anything else depends on the history.
func (m *machine) forgetOutside() error {
	err := os.Remove(m.outsideFile())
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}

	if err != nil {
		return err
	}

	return m.flush(m.esp)
}

// waiting is the staged version that an approved restart starts. Without the record of its release nobody could approve
// it, so it counts as not staged and can be staged again.
func (h *history) waiting(s *state) string {
	if h.Staged == nil || h.Staged.Version != s.pending() {
		return ""
	}

	return h.Staged.Version
}

// remember replaces the file in one step, so a cut leaves the old one or the new one.
func (m *machine) remember(h *history) error {
	data, err := json.Marshal(h)
	if err != nil {
		return err
	}

	partial := m.historyFile() + ".new"

	file, err := os.OpenFile(partial, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}

	defer func() { _ = file.Close() }()

	_, err = file.Write(data)
	if err != nil {
		return err
	}

	err = file.Sync()
	if err != nil {
		return err
	}

	err = os.Rename(partial, m.historyFile())
	if err != nil {
		return err
	}

	return m.flush(m.records)
}

// learn adds the versions whose boot images say that they used up their tries.
func (h *history) learn(s *state) {
	for _, e := range s.entries {
		if e.version <= s.version || !e.failed() || h.failure(e.version) != nil {
			continue
		}

		failed := attempt{Version: e.version, Reason: "it did not start"}

		if h.Trial != nil && h.Trial.Version == e.version {
			failed.Digest = h.Trial.Digest

			if h.Trial.Reason != "" {
				failed.Reason = h.Trial.Reason
			}
		}

		h.Failed = append(h.Failed, failed)
	}
}

func (h *history) failure(version string) *attempt {
	for i := range h.Failed {
		if h.Failed[i].Version == version {
			return &h.Failed[i]
		}
	}

	return nil
}

func (h *history) forget(drop func(version string) bool) {
	h.Failed = slices.DeleteFunc(h.Failed, func(a attempt) bool { return drop(a.Version) })
}
