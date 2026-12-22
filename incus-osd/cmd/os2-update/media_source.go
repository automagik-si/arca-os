package main

import (
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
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

// fromMedium opens the release of version on the first volume that has it. Its signature is checked while it is read.
func (m *media) fromMedium(version string) (io.ReadCloser, error) {
	target := filepath.Join(m.run, "medium")

	for until := time.Now().Add(m.giveUp); ; time.Sleep(m.pause) {
		for _, volume := range m.volumes(m.read1(m.disk)) {
			err := m.attach("iso9660,vfat", volume, target, false)
			if err != nil {
				continue
			}

			file, err := os.Open(filepath.Join(target, "arca-upgrade", "ArcaOS_"+version+".release"))
			if err == nil {
				m.sayf("Reading the release from %s.", volume)

				return file, nil
			}

			err = m.detach(target)
			if err != nil {
				return nil, err
			}
		}

		if time.Now().After(until) {
			return nil, fail(kindInput, "no medium holds the release arca-upgrade/ArcaOS_%s.release", version)
		}
	}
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
func fetch(address string) (io.ReadCloser, error) {
	client := http.Client{Transport: &http.Transport{
		DialContext:           (&net.Dialer{Timeout: 10 * time.Second}).DialContext,
		ResponseHeaderTimeout: 30 * time.Second,
	}}

	answer, err := client.Get(address) //nolint:noctx
	if err != nil {
		return nil, err
	}

	if answer.StatusCode != http.StatusOK {
		_ = answer.Body.Close()

		return nil, fail(kindInput, "the server answers %q", answer.Status)
	}

	return answer.Body, nil
}

// cards lists the network cards with the address that the settings take.
func (m *media) cards() []string {
	links, _ := filepath.Glob(filepath.Join(m.sys, "class/net/*/device"))
	cards := make([]string, 0, len(links))

	for _, link := range links {
		dir := filepath.Dir(link)
		state := "no link"

		if m.read1(filepath.Join(dir, "carrier")) == "1" {
			state = "link up"
		}

		cards = append(cards, filepath.Base(dir)+" "+m.read1(filepath.Join(dir, "address"))+" "+state)
	}

	return cards
}
