package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

// fallBack uses up the tries of the version on trial. systemd-boot starts running again.
func (f *fixture) fallBack(version string, running string) {
	f.t.Helper()

	for left := 3; left > 0; left-- {
		f.start(version, left)
	}

	f.boot(running)
	f.healthy()
}

func TestAVersionThatFailedNeedsTheOwnersRetry(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	f.healthy()
	require.NoError(t, f.stage(versionB))

	_, err := f.run(nil, "reboot", versionB)
	require.NoError(t, err)
	require.Equal(t, []string{versionA + ".efi", versionB + "+3-0.efi"}, f.images())
	f.fallBack(versionB, versionA)

	failed := []any{map[string]any{"version": versionB, "digest": newRelease(versionB).digest(), "reason": "it did not start"}}
	status := f.status()
	require.Equal(t, failed, status["failed"])
	require.Equal(t, false, status["trying"])
	require.Nil(t, status["pending"])
	f.refused(kindState, f.stage(versionB))
	f.refused(kindState, f.send("retry", newRelease(versionC)))

	// The failure is remembered after a newer version took the slot.
	require.NoError(t, f.stage(versionC))
	require.Equal(t, failed, f.status()["failed"])
	f.refused(kindState, f.stage(versionB))
	require.NoError(t, f.send("retry", newRelease(versionB)))
	require.Equal(t, versionB, f.status()["pending"])
	require.Empty(t, f.status()["failed"])

	f.approve(versionB)
	require.Equal(t, versionB, f.status()["version"])
	require.Equal(t, versionA, f.status()["previous"])
}

func TestRollbackReturnsToThePreviousSlotOnly(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	f.healthy()

	_, err := f.run(nil, "rollback", versionB)
	f.refused(kindState, err)
	require.NoError(t, f.stage(versionC))
	f.approve(versionC)

	before := f.digests()

	_, err = f.run(nil, "rollback", "202512310000")
	f.refused(kindState, err)

	_, err = f.run(nil, "rollback", versionA)
	require.NoError(t, err)
	require.Equal(t, []string{versionA + "+3-0.efi", versionC + "+0.efi"}, f.images())
	require.Equal(t, before, f.digests())
	f.start(versionA, 3)
	require.Equal(t, true, f.status()["trying"])
	f.healthy()
	require.Equal(t, []string{versionA + ".efi", versionC + "+0.efi"}, f.images())

	status := f.status()
	require.Empty(t, status["failed"])
	require.Nil(t, status["pending"])
	require.Nil(t, status["previous"])

	// The source cannot bring back a release older than the one that ran here.
	require.Equal(t, versionC, status["confirmed"])
	f.refused(kindVersion, f.stage(versionB))
	require.NoError(t, f.stage(versionC))
	require.Equal(t, versionC, f.status()["pending"])
}

func TestAFailedRollbackKeepsTheNewerVersionAndCanBeTriedAgain(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	f.healthy()
	require.NoError(t, f.stage(versionB))
	f.approve(versionB)

	_, err := f.run(nil, "rollback", versionA)
	require.NoError(t, err)

	for left := 3; left > 0; left-- {
		f.start(versionA, left)
	}

	// Neither image has tries left, so systemd-boot takes the newer one and counts on.
	require.NoError(t, os.Rename(f.file(versionB+"+0.efi"), f.file(versionB+"+0-1.efi")))
	f.boot(versionB)
	require.Equal(t, false, f.status()["trying"], "a fallback must not restart again")
	f.healthy()
	require.Equal(t, []string{versionA + "+0-3.efi", versionB + ".efi"}, f.images())

	status := f.status()
	require.Equal(t, versionA, status["returned"])
	require.Equal(t, versionA, status["previous"])
	require.Empty(t, status["failed"])

	_, err = f.run(nil, "rollback", versionA)
	require.NoError(t, err)
	require.Equal(t, []string{versionA + "+3-0.efi", versionB + "+0.efi"}, f.images())
}

func TestARefusedRestartLeavesNothingThatStartsLater(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	f.healthy()
	require.NoError(t, f.stage(versionB))

	restart, err := os.ReadFile(f.systemctl)
	require.NoError(t, err)
	f.script(f.systemctl, "exit 1")

	_, err = f.run(nil, "reboot", versionB)
	f.refused(kindInternal, err)
	require.Equal(t, []string{versionA + ".efi", versionB + "+0-0.efi"}, f.images())

	f.put(f.systemctl, string(restart))
	f.approve(versionB)
	f.script(f.systemctl, "exit 1")

	_, err = f.run(nil, "rollback", versionA)
	f.refused(kindInternal, err)
	require.Equal(t, []string{versionA + ".efi", versionB + ".efi"}, f.images())
}

func TestADamagedBootImageIsNotStarted(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	f.healthy()
	require.NoError(t, f.stage(versionB))
	f.put(f.file(versionB+"+0-0.efi"), "boot image 202601020001")

	_, err := f.run(nil, "reboot", versionB)
	f.refused(kindState, err)
	require.NoFileExists(t, f.reboots)
	require.Equal(t, []string{versionA + ".efi"}, f.images())
	require.NoError(t, f.stage(versionB))
}

func (f *fixture) net(name string, content string) {
	f.t.Helper()
	f.put(filepath.Join(f.dir, "net", name), content)
}

func (f *fixture) peers(seen map[string]time.Time) {
	f.t.Helper()

	rows := make([]map[string]any, 0, len(seen))
	for id, at := range seen {
		rows = append(rows, map[string]any{"id": id, "name": id, "paired": 1, "seen": at.UnixMilli()})
	}

	data, err := json.Marshal(rows)
	require.NoError(f.t, err)
	f.net("peers", string(data))
}

// The addresses are for documentation, and the stand-in for ip answers for them.
const (
	network  = `[{"dst":"default","gateway":"192.0.2.1","dev":"eno1","protocol":"dhcp"}]`
	answered = `[{"dst":"192.0.2.1","lladdr":"02:00:00:00:00:01","state":["REACHABLE"]}]`
	silent   = `[{"dst":"192.0.2.1","state":["FAILED"]}]`
	ports    = `{"nftables":[{"metainfo":{}},{"set":{"name":"ingress_tcp","elem":[443,{"range":[8000,8010]}]}}]}`
)

func TestAVersionIsConfirmedOnlyWhenTheMachineIsAsReachableAsBefore(t *testing.T) {
	t.Parallel()

	working := func(f *fixture) {
		f.net("routes-4", network)
		f.net("192.0.2.1", answered)
		f.net("ingress_tcp", ports)
		f.peers(map[string]time.Time{"one": time.Now(), "two": time.Now(), "off": time.Now().Add(-time.Hour)})
	}

	for name, test := range map[string]struct {
		before func(f *fixture)
		after  func(f *fixture)
		reason string
	}{
		"everything works": {before: working},
		"no network card": {before: working, reason: "the network gateway does not answer", after: func(f *fixture) {
			f.net("routes-4", "[]")
		}},
		"a card that sends nothing": {before: working, reason: "the network gateway does not answer", after: func(f *fixture) {
			f.net("192.0.2.1", silent)
		}},
		"a closed port": {before: working, reason: "the perimeter closed a port that was open", after: func(f *fixture) {
			f.net("ingress_tcp", `{"nftables":[{"set":{"elem":[443]}}]}`)
		}},
		"no link": {before: working, reason: "no paired machine has connected over Arca Link", after: func(f *fixture) {
			f.peers(map[string]time.Time{"one": time.Now().Add(-time.Minute), "two": time.Now().Add(-time.Minute)})
		}},
		"only a machine that was not connected before": {before: working, reason: "no paired machine has connected over Arca Link", after: func(f *fixture) {
			f.peers(map[string]time.Time{"off": time.Now().Add(time.Minute)})
		}},
		"one of two linked machines": {before: working, after: func(f *fixture) {
			f.peers(map[string]time.Time{"one": time.Now().Add(-time.Minute), "two": time.Now().Add(time.Second)})
		}},
		"a machine without network and link": {before: func(*fixture) {}},
		"a gateway that never answered": {before: func(f *fixture) {
			f.net("routes-4", network)
			f.net("192.0.2.1", silent)
		}},
		"a lost route without a gateway": {reason: "the default network route is gone", before: func(f *fixture) {
			f.net("routes-6", `[{"dst":"default","dev":"wg0"}]`)
		}, after: func(f *fixture) {
			f.net("routes-6", "[]")
		}},
		"a second gateway": {reason: "the network gateway does not answer", before: func(f *fixture) {
			f.net("routes-4", `[{"dst":"default","nexthops":[{"gateway":"192.0.2.1","dev":"eno1"},{"gateway":"192.0.2.2","dev":"eno2"}]}]`)
			f.net("192.0.2.1", answered)
			f.net("192.0.2.2", answered)
		}, after: func(f *fixture) {
			f.net("routes-4", network)
		}},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			f := newFixture(t)
			f.healthy()
			require.NoError(t, f.stage(versionB))
			test.before(f)

			_, err := f.run(nil, "reboot", versionB)
			require.NoError(t, err)

			boot := time.Now()
			f.started = func() time.Time { return boot }
			f.start(versionB, 3)

			if test.reason == "" && test.after == nil {
				f.peers(map[string]time.Time{"one": boot.Add(time.Second)})
			}

			if test.after != nil {
				test.after(f)
			}

			_, err = f.run(nil, "check")
			if test.reason == "" {
				require.NoError(t, err)

				return
			}

			f.refused(kindState, err)
			require.Equal(t, test.reason, err.Error())

			// The owner reads the reason after the machine fell back.
			require.NoError(t, os.Rename(f.file(versionB+"+2-1.efi"), f.file(versionB+"+0-3.efi")))
			f.boot(versionA)
			f.healthy()

			first, ok := f.status()["failed"].([]any)
			require.True(t, ok)
			require.Equal(t, map[string]any{"version": versionB, "digest": newRelease(versionB).digest(), "reason": test.reason}, first[0])
		})
	}
}

func TestTheCheckWaitsForASlowNetworkAndSkipsWhatItDoesNotKnow(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	f.healthy()
	require.NoError(t, f.stage(versionB))
	f.net("routes-4", network)
	f.net("192.0.2.1", answered)

	_, err := f.run(nil, "reboot", versionB)
	require.NoError(t, err)

	// A newer version may have recorded more than this one can check.
	s, err := f.read()
	require.NoError(t, err)

	h := f.history(s)
	h.Trial.Probes = append(h.Trial.Probes, probe{Kind: "something new"})
	require.NoError(t, f.remember(h))

	f.net("routes-4", "[]")
	f.start(versionB, 3)
	f.limit = 30 * time.Second

	go func() {
		time.Sleep(200 * time.Millisecond)

		_ = os.WriteFile(filepath.Join(f.dir, "net", "routes-4"), []byte(network), 0o600)
	}()

	begun := time.Now()
	_, err = f.run(nil, "check")
	require.NoError(t, err)
	require.Greater(t, time.Since(begun), 200*time.Millisecond)

	// Without a record nobody can say that the machine is as reachable as before.
	require.NoError(t, os.Remove(f.historyFile()))

	_, err = f.run(nil, "check")
	f.refused(kindState, err)
}

// outside puts a version on trial as rescue media does: without this helper, and with the record of the trial on the ESP.
func (f *fixture) outside(version string, record string) string {
	f.t.Helper()
	f.healthy()
	require.NoError(f.t, f.stage(version))
	require.NoError(f.t, os.Remove(f.historyFile()))
	require.NoError(f.t, os.Rename(f.file(version+"+0-0.efi"), f.file(version+"+3-0.efi")))

	file := filepath.Join(f.machine.boot, "arca-os2-trial.json")
	if record != "" {
		f.put(file, record)
	}

	return file
}

func TestAVersionStagedFromOutsideHasItsRecordOnTheESP(t *testing.T) {
	t.Parallel()

	digest := newRelease(versionB).digest()
	record := `{"version":"` + versionB + `","digest":"` + digest + `","reason":"read this","probes":[{"kind":"something new"},{"kind":"network"}]}`

	for name, test := range map[string]struct {
		record  string
		refused bool
	}{
		"its record":               {record: record},
		"no record":                {refused: true},
		"the record of another":    {record: strings.Replace(record, versionB, versionC, 1), refused: true},
		"a version that is none":   {record: strings.Replace(record, versionB, "../"+versionB, 1), refused: true},
		"a digest that is none":    {record: strings.Replace(record, digest, "0", 1), refused: true},
		"half a record":            {record: record[:60], refused: true},
		"more than a record needs": {record: record + strings.Repeat(" ", maxRecord), refused: true},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			f := newFixture(t)
			file := f.outside(versionB, test.record)
			f.net("routes-4", network)
			f.net("192.0.2.1", answered)
			f.start(versionB, 3)

			_, err := f.run(nil, "check")
			if test.refused {
				f.refused(kindState, err)
				require.ErrorContains(t, err, "nothing says what worked")

				return
			}

			require.NoError(t, err)
			require.Equal(t, true, f.status()["trying"])
			f.healthy()
			require.NoFileExists(t, file)
			require.Equal(t, versionB, f.status()["confirmed"])
			require.NoError(t, f.stage(versionC))
		})
	}
}

func TestAFailedVersionFromOutsideSaysWhy(t *testing.T) {
	t.Parallel()

	digest := newRelease(versionB).digest()
	record := `{"version":"` + versionB + `","digest":"` + digest + `","probes":[{"kind":"network"}]}`

	f := newFixture(t)
	file := f.outside(versionB, record)
	f.net("routes-4", network)
	f.net("192.0.2.1", silent)
	f.start(versionB, 3)

	_, err := f.run(nil, "check")
	f.refused(kindState, err)
	require.EqualError(t, err, "the network gateway does not answer")

	// The version before may have no helper, so the media reads the reason from the same file.
	left, err := os.ReadFile(file)
	require.NoError(t, err)
	require.JSONEq(t, `{"version":"`+versionB+`","digest":"`+digest+`","reason":"the network gateway does not answer","probes":[{"kind":"network"}]}`, string(left))

	require.NoError(t, os.Rename(f.file(versionB+"+2-1.efi"), f.file(versionB+"+0-3.efi")))
	f.boot(versionA)
	f.healthy()
	require.Equal(t, []any{map[string]any{"version": versionB, "digest": digest, "reason": "the network gateway does not answer"}}, f.status()["failed"])
	require.NoFileExists(t, file)

	// A restart that the owner approves here has a record of its own.
	require.NoError(t, f.stage(versionC))
	f.put(file, record)

	_, err = f.run(nil, "reboot", versionC)
	require.NoError(t, err)
	require.NoFileExists(t, file)
	f.net("192.0.2.1", answered)
	f.start(versionC, 3)
	f.healthy()
	require.Equal(t, versionC, f.status()["confirmed"])
}

// FAT writes a new name before it removes the old one, so a cut leaves both, the new one empty or full.
func TestARenameThatWasCutIsRepaired(t *testing.T) {
	t.Parallel()

	for _, full := range []bool{false, true} {
		cut := func(f *fixture, kept string, name string) {
			content := []byte{}

			if full {
				var err error

				content, err = os.ReadFile(f.file(kept))
				require.NoError(f.t, err)
			}

			f.put(f.file(name), string(content))
		}

		t.Run(fmt.Sprintf("confirming, full %v", full), func(t *testing.T) {
			t.Parallel()

			f := newFixture(t)
			f.healthy()
			require.NoError(t, f.stage(versionB))

			_, err := f.run(nil, "reboot", versionB)
			require.NoError(t, err)
			f.start(versionB, 3)
			cut(f, versionB+"+2-1.efi", versionB+".efi")
			f.healthy()
			require.Equal(t, []string{versionA + ".efi", versionB + ".efi"}, f.images())
			require.Equal(t, false, f.status()["trying"])

			image, err := os.ReadFile(f.file(versionB + ".efi"))
			require.NoError(t, err)
			require.Equal(t, "boot image "+versionB, string(image))

			// A confirmed version can meet the same state, and neither an update nor a rollback may stop at it.
			cut(f, versionB+".efi", versionB+"+1-2.efi")
			cut(f, versionA+".efi", versionA+"+3-0.efi")

			_, err = f.run(nil, "rollback", versionA)
			require.NoError(t, err)
			require.Equal(t, []string{versionA + "+3-0.efi", versionB + "+0.efi"}, f.images())
		})

		t.Run(fmt.Sprintf("arming, full %v", full), func(t *testing.T) {
			t.Parallel()

			f := newFixture(t)
			f.healthy()
			require.NoError(t, f.stage(versionB))
			cut(f, versionB+"+0-0.efi", versionB+"+3-0.efi")
			require.Equal(t, versionB, f.status()["pending"])
			f.approve(versionB)
			cut(f, versionB+".efi", versionB+"+1-2.efi")
			require.NoError(t, f.stage(versionC))
			f.approve(versionC)
			require.Equal(t, []string{versionB + "+1-2.efi", versionB + ".efi", versionC + ".efi"}, f.images())
		})
	}
}

// Two names with the same blocks are for the check at the next start: removing one here would free the blocks of the other.
func TestTwoNamesOfOneBootImageAreLeftToTheBootCheck(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	f.place = func(string) int { return 7 }
	f.put(f.file(versionA+"+3-0.efi"), "boot image "+versionA)

	_, err := f.run(nil, "confirm")
	f.refused(kindState, err)
	require.ErrorContains(t, err, "restart the machine")
	require.Equal(t, []string{versionA + "+3-0.efi", versionA + ".efi"}, f.images())
}

func TestALostLoaderConfigurationDoesNotEndUpdates(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	require.NoError(t, os.Remove(f.loader))
	require.NoError(t, f.stage(versionB))
	require.NoFileExists(t, f.loader)

	// Nor does one that cannot be read, such as a folder in its place.
	require.NoError(t, os.Remove(f.file(versionB+"+0-0.efi")))
	require.NoError(t, os.Mkdir(f.loader, 0o700))
	require.NoError(t, f.stage(versionB))
}

// The version before a trial says itself what it lacks, so the next one is not blamed for that and nothing else.
func TestAFaultThatTheVersionBeforeHadIsKnown(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	known := func(fault string) error {
		_, err := f.run(nil, "known", fault)

		return err
	}

	f.net("faults", "kvm\nengine-nosuid\nnot a name\n")
	f.healthy()
	require.NoError(t, f.stage(versionB))
	f.refused(kindState, known("kvm"))

	_, err := f.run(nil, "reboot", versionB)
	require.NoError(t, err)
	// The restart is approved, but the version that has the fault still runs.
	f.refused(kindState, known("kvm"))

	s, err := f.read()
	require.NoError(t, err)
	require.Equal(t, []string{"kvm", "engine-nosuid"}, f.history(s).Trial.Faults)

	f.net("faults", "engine-mount\n")
	f.start(versionB, 3)
	require.NoError(t, known("kvm"))
	require.NoError(t, known("engine-nosuid"))

	for _, other := range []string{"engine-mount", "engine", "not"} {
		f.refused(kindState, known(other))
	}

	f.refused(kindInput, known("KVM is gone"))

	// A cut after the boot image got its name and before the history was written: the next start confirms again.
	require.NoError(t, os.Rename(f.file(versionB+"+2-1.efi"), f.file(versionB+".efi")))
	require.NoError(t, known("kvm"))
	f.healthy()
	f.refused(kindState, known("kvm"))

	// When the list could not be finished, nobody knows what the version before lacked, so the next one is not blamed.
	f.script(f.health, "echo kvm; exit 1")
	require.NoError(t, f.stage(versionC))
	_, err = f.run(nil, "reboot", versionC)
	require.NoError(t, err)
	f.start(versionC, 3)
	require.NoError(t, known("kvm"))
	require.NoError(t, known("engine-mount"))
}

// A program that a health check started can outlive it and hold its output open.
func TestALeftOverProgramDoesNotHoldBackTheRestart(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	start := time.Now()

	f.script(f.health, "echo kvm; sleep 30 &")
	require.Equal(t, []string{"kvm"}, f.faults())

	f.script(f.health, "echo kvm; sleep 30")
	require.Empty(t, output(100*time.Millisecond, f.health))
	require.Less(t, time.Since(start), 15*time.Second)
}

func TestALostBootImageDoesNotEndUpdates(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	f.healthy()
	require.NoError(t, f.stage(versionB))
	f.approve(versionB)
	require.NoError(t, os.Truncate(f.file(versionB+".efi"), 0))

	err := f.stage(versionC)
	f.refused(kindState, err)
	require.ErrorContains(t, err, "roll back to "+versionA)
	require.Equal(t, err.Error(), f.status()["blocked"])

	_, err = f.run(nil, "rollback", versionA)
	require.NoError(t, err)
	f.start(versionA, 3)
	f.healthy()
	require.NoError(t, f.stage(versionC))

	// With no older version either, the new one is better than a machine that cannot start.
	require.NoError(t, os.Remove(f.file(versionC+"+0-0.efi")))
	require.NoError(t, os.Remove(f.file(versionA+".efi")))
	require.NoError(t, f.stage(versionC))
}

func TestUnreadableRecordsDoNotEndUpdates(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	f.put(f.historyFile(), `{"confirmed":`)
	f.healthy()
	require.Equal(t, versionA, f.status()["confirmed"])

	// A cut leaves the old record or the new one, so the old one is never written to.
	record, err := os.ReadFile(f.historyFile())
	require.NoError(t, err)
	require.NoError(t, os.Link(f.historyFile(), filepath.Join(f.dir, "old")))
	require.NoError(t, f.stage(versionB))

	old, err := os.ReadFile(filepath.Join(f.dir, "old"))
	require.NoError(t, err)
	require.Equal(t, string(record), string(old))
	require.NoError(t, os.Remove(f.file(versionB+"+0-0.efi")))

	f.put(f.historyFile(), "")
	require.NoError(t, f.stage(versionB))

	// Nobody can say which release was staged, so it is not started, and the same one can be staged again.
	f.put(f.historyFile(), "")
	require.Nil(t, f.status()["pending"])

	_, err = f.run(nil, "reboot", versionB)
	f.refused(kindState, err)
	require.NoError(t, f.stage(versionB))
	require.Equal(t, versionB, f.status()["pending"])
}
