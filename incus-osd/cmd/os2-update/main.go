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
)

const usage = `Usage: os-update status
       os-update stage VERSION     read a signed release from stdin and write it to the inactive slot
       os-update retry VERSION     the same, for a version whose boot failed on this machine
       os-update reboot VERSION    restart into the staged version
       os-update rollback VERSION  restart into the previous version
       os-update confirm           keep the running version, for firmware that hides the boot counter from Linux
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

func main() {
	// Nothing below may depend on the caller's environment.
	os.Clearenv()

	err := os.Setenv("PATH", "/usr/sbin:/usr/bin")
	if err == nil {
		err = run(installed(), os.Args[1:], os.Stdin, os.Stdout)
	}

	if err != nil {
		known := &failure{Kind: kindInternal, Message: err.Error()}
		_ = errors.As(err, &known)
		answer, _ := json.Marshal(map[string]string{"error": known.Kind, "message": known.Message}) //nolint:errchkjson
		_, _ = fmt.Fprintf(os.Stdout, "%s\n", answer)
		_, _ = fmt.Fprintf(os.Stderr, "arca-os2-update: %s\n", known.Message)

		os.Exit(1)
	}
}

func run(m *machine, args []string, in io.Reader, out io.Writer) error {
	verb, version := "", ""
	if len(args) > 0 {
		verb = args[0]
	}

	switch verb {
	case "status", "confirm":
		if len(args) != 1 {
			return fail(kindInput, "%s", usage)
		}
	case "stage", "retry", "reboot", "rollback":
		if len(args) != 2 || !versionPattern.MatchString(args[1]) {
			return fail(kindInput, "%s", usage)
		}

		version = args[1]
	default:
		return fail(kindInput, "%s", usage)
	}

	if verb == "status" {
		s, err := m.read()
		if err != nil {
			return err
		}

		return json.NewEncoder(out).Encode(m.report(s))
	}

	release, err := m.acquire()
	if err != nil {
		return err
	}

	defer release()

	switch verb {
	case "stage", "retry":
		err = m.stage(version, verb == "retry", in)
	case "reboot":
		err = m.restart(version)
	case "rollback":
		err = m.rollback(version)
	default:
		err = m.confirm()
	}

	if err != nil {
		return err
	}

	return json.NewEncoder(out).Encode(map[string]any{"schema": 1, "done": verb, "version": version})
}
