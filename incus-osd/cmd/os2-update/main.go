// Package main is the root step of an Arca OS 2 update.
//
// Arca runs it through sudo. It trusts nothing Arca sends: the signature is checked with the key in the read-only
// image, and only a newer release for this image's profile is ever written, to the slot that is not running.
package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"regexp"
	"time"
)

const usage = `Usage: os-update status
       os-update stage VERSION CHANNEL DIGEST   read a signed release from stdin and write it to the inactive slot
       os-update retry VERSION CHANNEL DIGEST   the same, for a version whose boot failed on this machine
       os-update reboot VERSION                 restart into the staged version
       os-update rollback VERSION               restart into the previous version
       os-update known FAULT                    say whether the version before a trial had this fault of boot-ok too
       os-update check                          wait until a version on trial is as reachable as the one before it
       os-update confirm                        keep the running version
DIGEST is the SHA-256 of the signed update.json that the owner approved.
`

// The kinds of refusal the caller can tell apart.
const (
	kindBusy      = "busy"
	kindInput     = "input"
	kindInternal  = "internal"
	kindMetadata  = "metadata"
	kindSignature = "signature"
	kindSpace     = "space"
	kindState     = "state"
	kindVersion   = "version"
)

// arguments are the verbs and what follows each.
var arguments = map[string][]*regexp.Regexp{
	"status": {}, "check": {}, "confirm": {},
	"known":  {faultPattern},
	"reboot": {versionPattern}, "rollback": {versionPattern},
	"stage": {versionPattern, channelPattern, digestPattern},
	"retry": {versionPattern, channelPattern, digestPattern},
}

type failure struct {
	Kind    string
	Message string
}

func (f *failure) Error() string {
	return f.Message
}

func fail(kind string, format string, args ...any) error {
	return &failure{Kind: kind, Message: fmt.Sprintf(format, args...)}
}

// notef tells what could not be checked. The kernel log keeps it, because Arca reads the answer on stdout only.
func (m *machine) notef(format string, args ...any) {
	line := "arca-os2-update: " + fmt.Sprintf(format, args...) + "\n"
	_, _ = os.Stderr.WriteString(line)

	log, err := os.OpenFile(m.log, os.O_WRONLY|os.O_APPEND, 0)
	if err != nil {
		return
	}

	_, _ = log.WriteString(line)
	_ = log.Close()
}

func main() {
	// The initrd of rescue media calls this verb, never a running system.
	if len(os.Args) == 2 && os.Args[1] == "media" {
		_ = os.Setenv("PATH", "/usr/sbin:/usr/bin")

		os.Exit(installedMedia().start())
	}

	// A unit calls this one before it mounts /boot.
	if len(os.Args) == 2 && os.Args[1] == "check-boot" {
		_ = os.Setenv("PATH", "/usr/sbin:/usr/bin")

		err := installed().checkBoot(&bootVolume{
			fsck: "/usr/sbin/fsck.fat", run: "/run/arca-os2/check-boot", node: "/dev/arca-os2-esp", readCopy: readFAT, mount: mountVolume, unmount: unmountVolume,
		}, 4*time.Minute)
		if err != nil {
			_, _ = fmt.Fprintf(os.Stderr, "arca-os2-update: %v\n", err)

			os.Exit(1)
		}

		os.Exit(0)
	}

	os.Exit(start(installed(), os.Args[1:]))
}

func start(m *machine, args []string) int {
	// Nothing below may depend on the caller's environment.
	os.Clearenv()

	err := os.Setenv("PATH", "/usr/sbin:/usr/bin")
	if err == nil {
		err = run(m, args, os.Stdin, os.Stdout)
	}

	if err != nil {
		known := &failure{Kind: kindInternal, Message: err.Error()}
		_ = errors.As(err, &known)
		answer, _ := json.Marshal(map[string]string{"error": known.Kind, "message": known.Message}) //nolint:errchkjson
		_, _ = fmt.Fprintf(os.Stdout, "%s\n", answer)
		_, _ = fmt.Fprintf(os.Stderr, "arca-os2-update: %s\n", known.Message)

		return 1
	}

	return 0
}

func run(m *machine, args []string, in io.Reader, out io.Writer) error {
	verb, version := "", ""
	if len(args) > 0 {
		verb = args[0]
	}

	patterns, ok := arguments[verb]
	if !ok || len(args) != len(patterns)+1 {
		return fail(kindInput, "%s", usage)
	}

	for i, pattern := range patterns {
		if !pattern.MatchString(args[i+1]) {
			return fail(kindInput, "%s", usage)
		}
	}

	if len(patterns) > 0 {
		version = args[1]
	}

	switch verb {
	case "status":
		s, err := m.read()
		if err != nil {
			return err
		}

		return json.NewEncoder(out).Encode(m.report(s))
	case "known":
		err := m.known(args[1])
		if err != nil {
			return err
		}

		return json.NewEncoder(out).Encode(map[string]any{"schema": 1, "known": args[1]})
	default:
	}

	release, err := m.acquire()
	if err != nil {
		return err
	}

	defer release()

	switch verb {
	case "stage", "retry":
		err = m.stage(request{version: version, channel: args[2], digest: args[3], retry: verb == "retry"}, in)
	case "reboot":
		err = m.restart(version)
	case "rollback":
		err = m.rollback(version)
	case "check":
		err = m.check()
	default:
		err = m.confirm()
	}

	if err != nil {
		return err
	}

	return json.NewEncoder(out).Encode(map[string]any{"schema": 1, "done": verb, "version": version})
}
