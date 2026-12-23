package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// removable lists what can hold a release: CDs first, then every other volume with their file systems, except on the disk
// that is upgraded.
func (m *media) removable(disk string) []string {
	discs, _ := filepath.Glob(filepath.Join(m.sys, "block/sr*"))
	volumes := []string{}

	for _, disc := range discs {
		volumes = append(volumes, filepath.Join(m.dev, filepath.Base(disc)))
	}

	for _, other := range m.disks() {
		if other == disk {
			continue
		}

		parts, _ := filepath.Glob(filepath.Join(m.sys, "block", filepath.Base(other), filepath.Base(other)+"*"))
		volumes = append(volumes, other)

		for _, part := range parts {
			volumes = append(volumes, filepath.Join(m.dev, filepath.Base(part)))
		}
	}

	return slices.DeleteFunc(volumes, func(volume string) bool {
		kind, _ := command("blkid", "-p", "-o", "value", "-s", "TYPE", volume).Output()

		return !slices.Contains([]string{"iso9660", "vfat"}, strings.TrimSpace(string(kind)))
	})
}

// fromMedium opens the release of version at offset, on the first volume that has it.
func (m *media) fromMedium(version string, offset int64) (io.ReadCloser, error) {
	target := filepath.Join(m.run, "medium")

	for _, volume := range m.volumes(m.read1(m.disk)) {
		err := m.attach("iso9660,vfat", volume, target, false)
		if err != nil {
			continue
		}

		file, err := os.Open(filepath.Join(target, "arca-upgrade", "ArcaOS_"+version+".release"))
		if err == nil {
			_, err = file.Seek(offset, io.SeekStart)
		}

		if err == nil {
			m.sayf("Reading the release from %s.", volume)

			return &mounted{File: file, detach: func() error { return m.detach(target) }}, nil
		}

		err = m.detach(target)
		if err != nil {
			return nil, err
		}
	}

	return nil, fail(kindInput, "no medium holds the release arca-upgrade/ArcaOS_%s.release", version)
}

// eject lets go of the CD of the media. One that stays connected could start again and again, and the machine never would.
func (m *media) eject() {
	const lockDoor, ejectDisc = 0x5329, 0x5309 // CDROM_LOCKDOOR and CDROMEJECT of linux/cdrom.h.

	discs, _ := filepath.Glob(filepath.Join(m.sys, "block/sr*"))
	for _, disc := range discs {
		volume := filepath.Join(m.dev, filepath.Base(disc))

		label, _ := command("blkid", "-p", "-o", "value", "-s", "LABEL", volume).Output()
		if strings.TrimSpace(string(label)) != "ARCA_UPGRADE" {
			continue
		}

		drive, err := os.OpenFile(volume, os.O_RDONLY|unix.O_NONBLOCK, 0)
		if err != nil {
			continue
		}

		_ = unix.IoctlSetInt(int(drive.Fd()), lockDoor, 0)

		err = unix.IoctlSetInt(int(drive.Fd()), ejectDisc, 0)
		if err == nil {
			m.sayf("Ejected the CD.")
		}

		_ = drive.Close()
	}
}

// mounted is a file that takes its volume with it when it is closed.
type mounted struct {
	*os.File

	detach func() error
}

func (f *mounted) Close() error {
	return errors.Join(f.File.Close(), f.detach())
}

// source reads one release to its end over a way that breaks off: a virtual CD that comes back as another device, or a
// slow line. It goes on where it was, since the digest covers everything that arrives.
type source struct {
	open   func(offset int64) (io.ReadCloser, error)
	giveUp time.Duration
	pause  time.Duration
	say    func(format string, args ...any)

	in     io.ReadCloser
	read   int64
	failed error
}

func (r *source) Read(block []byte) (int, error) {
	const step = 50 << 20

	for until := time.Now().Add(r.giveUp); r.failed == nil; time.Sleep(r.pause) {
		var err error
		if r.in == nil {
			r.in, err = r.open(r.read)
		}

		if err == nil {
			var n int

			n, err = r.in.Read(block)
			if (r.read+int64(n))/step > r.read/step {
				r.say("Reading and checking the release: %d MiB", (r.read+int64(n))>>20)
			}

			r.read += int64(n)

			if n > 0 || err == nil || errors.Is(err, io.EOF) {
				return n, err
			}

			r.say("The release broke off after %d MiB. Trying to go on.", r.read>>20)
			_ = r.Close()
		}

		if time.Now().After(until) {
			r.failed = fail(kindInput, "the release could not be read: %v", err)
		}
	}

	return 0, r.failed
}

func (r *source) Close() error {
	if r.in == nil {
		return nil
	}

	in := r.in
	r.in = nil

	return in.Close()
}

// connect gives the machine an address: the one in the settings, or one from a DHCP server.
func (m *media) connect(want mediaRequest) error {
	network := "[Match]\nType=ether\n\n[Network]\nDHCP=yes\n"
	if want.card != "" {
		network = "[Match]\nMACAddress=" + want.card + "\n\n[Network]\nDHCP=yes\n"
	}

	if want.address != "" {
		network = strings.TrimSuffix(network, "DHCP=yes\n") + "Address=" + want.address + "\nGateway=" + want.gateway + "\n"
	}

	err := os.MkdirAll(m.networks, 0o755) //nolint:gosec // systemd-networkd runs as its own user.
	if err != nil {
		return err
	}

	err = os.WriteFile(filepath.Join(m.networks, "05-arca-upgrade.network"), []byte(network), 0o644) //nolint:gosec
	if err != nil {
		return err
	}

	err = command(m.systemctl, "restart", "systemd-networkd.service").Run()
	if err != nil {
		return fail(kindInternal, "the network of the medium does not start")
	}

	return nil
}

// fetch needs no encryption: whatever arrives must carry the signature and the approved digest.
func fetch(address string, offset int64) (io.ReadCloser, error) {
	client := http.Client{Transport: &http.Transport{
		DialContext: func(ctx context.Context, network string, address string) (net.Conn, error) {
			conn, err := (&net.Dialer{Timeout: 10 * time.Second}).DialContext(ctx, network, address)

			return impatient{conn}, err
		},
	}}

	request, err := http.NewRequest(http.MethodGet, address, nil) //nolint:noctx
	if err != nil {
		return nil, err
	}

	if offset > 0 {
		request.Header.Set("Range", fmt.Sprintf("bytes=%d-", offset))
	}

	answer, err := client.Do(request)
	if err != nil {
		return nil, err
	}

	switch {
	case answer.StatusCode == http.StatusOK:
		// This server always starts at the beginning.
		_, err = io.CopyN(io.Discard, answer.Body, offset)
	case answer.StatusCode == http.StatusPartialContent && offset > 0:
	default:
		err = fail(kindInput, "the server %s answers %q", address, answer.Status)
	}

	if err != nil {
		_ = answer.Body.Close()

		return nil, err
	}

	return answer.Body, nil
}

// impatient ends a connection that went silent, which a lost line does without a word.
type impatient struct {
	net.Conn
}

func (c impatient) Read(block []byte) (int, error) {
	err := c.SetReadDeadline(time.Now().Add(30 * time.Second))
	if err != nil {
		return 0, err
	}

	return c.Conn.Read(block)
}

// cards lists the network cards with the hardware address that the settings take.
func (m *media) cards() []string {
	links, _ := filepath.Glob(filepath.Join(m.sys, "class/net/*/device"))
	cards := make([]string, 0, len(links))

	for _, link := range links {
		dir := filepath.Dir(link)
		cards = append(cards, filepath.Base(dir)+" "+m.read1(filepath.Join(dir, "address")))
	}

	return cards
}
