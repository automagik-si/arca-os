package main

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"os"
	"os/exec"
	"slices"
	"strconv"
	"strings"
	"time"
)

// A paired machine connects every 30 seconds, so one that was seen in this time is connected.
const linkFresh = 90 * time.Second

// probe is one way this machine was reachable before a restart. The version that starts next reads it, which can be an
// older one after a rollback, so it skips a kind it does not know.
type probe struct {
	Kind string `json:"kind"`
	// Address is the gateway of a default route, or the address family of a route without one that answers.
	Address string `json:"address,omitempty"`
	// Set and Open are a set of the perimeter and what it lets in.
	Set  string   `json:"set,omitempty"`
	Open []string `json:"open,omitempty"`
	// Peers are the paired machines that were connected over Arca Link, with the time each was last seen.
	Peers map[string]int64 `json:"peers,omitempty"`
}

type route struct {
	family  string
	gateway string
	device  string
}

func output(wait time.Duration, name string, args ...string) []byte {
	out, err := capture(wait, name, args...)
	if err != nil {
		return nil
	}

	return out
}

func capture(wait time.Duration, name string, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), wait)
	defer cancel()

	program := exec.CommandContext(ctx, name, args...) //nolint:gosec
	// What the program started can hold its output open for longer.
	program.WaitDelay = time.Second

	out, err := program.Output()
	if errors.Is(err, exec.ErrWaitDelay) {
		err = nil
	}

	return out, err
}

// routes lists the default routes, one per gateway.
func (m *machine) routes() []route {
	type hop struct {
		Gateway string `json:"gateway"`
		Device  string `json:"dev"`
	}

	routes := []route{}

	for _, family := range []string{"4", "6"} {
		var found []struct {
			hop

			Hops []hop `json:"nexthops"`
		}

		_ = json.Unmarshal(output(5*time.Second, m.ip, "-json", "-"+family, "route", "show", "default"), &found)

		for _, r := range found {
			for _, h := range append(r.Hops, r.hop) {
				if h.Device != "" {
					routes = append(routes, route{family: "ipv" + family, gateway: h.Gateway, device: h.Device})
				}
			}
		}
	}

	return routes
}

// answers asks the gateway for its hardware address, which needs a working network card but no host beyond it.
func (m *machine) answers(r route) bool {
	if r.gateway == "" {
		return false
	}

	address := r.gateway
	if strings.HasPrefix(address, "fe80:") {
		address += "%" + r.device
	}

	m.knock(address)

	var found []struct {
		State []string `json:"state"`
	}

	_ = json.Unmarshal(output(5*time.Second, m.ip, "-json", "neigh", "show", "to", r.gateway, "dev", r.device), &found)

	return len(found) == 1 && (slices.Contains(found[0].State, "REACHABLE") || slices.Contains(found[0].State, "PERMANENT"))
}

// knock sends one byte to the discard port, so the kernel has to resolve the address.
func knock(address string) {
	conn, err := net.Dial("udp", net.JoinHostPort(address, "9")) //nolint:noctx
	if err == nil {
		_, _ = conn.Write([]byte{0})
		_ = conn.Close()
	}
}

// open lists what a set of the perimeter lets in.
func (m *machine) open(set string) []string {
	var dump struct {
		Tables []struct {
			Set struct {
				Elements []json.RawMessage `json:"elem"`
			} `json:"set"`
		} `json:"nftables"`
	}

	_ = json.Unmarshal(output(5*time.Second, m.nft, "-j", "list", "set", "inet", "arca_perimeter", set), &dump)

	open := []string{}

	for _, table := range dump.Tables {
		for _, element := range table.Set.Elements {
			open = append(open, string(element))
		}
	}

	return open
}

// peers gives the time each paired machine last connected over Arca Link.
func (m *machine) peers() map[string]int64 {
	var rows []struct {
		ID   string `json:"id"`
		Seen int64  `json:"seen"`
	}

	_ = json.Unmarshal(output(10*time.Second, m.link[0], m.link[1:]...), &rows)

	peers := map[string]int64{}
	for _, row := range rows {
		peers[row.ID] = row.Seen
	}

	return peers
}

// observe records what works now. What does not work is left out, so the next version is not blamed for it.
func (m *machine) observe() []probe {
	probes := []probe{}
	quiet := m.routes()

	for until := time.Now().Add(m.patience); len(quiet) > 0; time.Sleep(m.pause) {
		quiet = slices.DeleteFunc(quiet, func(r route) bool {
			answered := m.answers(r)
			if answered {
				probes = append(probes, probe{Kind: "gateway", Address: r.gateway})
			}

			return answered
		})

		if time.Now().After(until) {
			break
		}
	}

	for _, r := range quiet {
		probes = append(probes, probe{Kind: "route", Address: r.family})
	}

	for _, set := range []string{"ingress_tcp", "ingress_udp", "fabric_ifaces", "fabric_tcp", "fabric_udp"} {
		open := m.open(set)
		if len(open) > 0 {
			probes = append(probes, probe{Kind: "perimeter", Set: set, Open: open})
		}
	}

	peers := m.peers()
	for id, seen := range peers {
		if time.Since(time.UnixMilli(seen)) > linkFresh {
			delete(peers, id)
		}
	}

	if len(peers) > 0 {
		probes = append(probes, probe{Kind: "link", Peers: peers})
	}

	return probes
}

// unlisted stands for every fault: nobody knows what else this version lacks, so the next one is not blamed for it.
const unlisted = "unlisted"

// faults are the names of the health checks that fail now.
func (m *machine) faults() []string {
	out, err := capture(30*time.Second, m.health, "faults")
	faults := slices.DeleteFunc(strings.Split(string(out), "\n"), func(name string) bool { return !faultPattern.MatchString(name) })

	if err != nil {
		m.notef("the health checks of this version could not be finished: %v", err)

		return append(faults, unlisted)
	}

	return faults
}

// known says whether the version before this one had a fault as well. It does not ask for the trial to go on, so that a
// confirmation that was cut short can be finished.
func (m *machine) known(fault string) error {
	s, err := m.read()
	if err != nil {
		return err
	}

	h := m.history(s)
	if h.Trial == nil || h.Trial.Version != s.version || !slices.Contains(h.Trial.Faults, fault) && !slices.Contains(h.Trial.Faults, unlisted) {
		return fail(kindState, "the version before did not have the fault %s", fault)
	}

	return nil
}

// missing says in words what worked before the restart and does not work now, or nothing.
func (m *machine) missing(p probe) string {
	switch p.Kind {
	case "gateway":
		for _, r := range m.routes() {
			if r.gateway == p.Address && m.answers(r) {
				return ""
			}
		}

		return "the network gateway does not answer"
	case "network":
		// Rescue media cannot see which gateway answered before, so any one counts.
		if !slices.ContainsFunc(m.routes(), m.answers) {
			return "the network gateway does not answer"
		}
	case "route":
		if !slices.ContainsFunc(m.routes(), func(r route) bool { return r.family == p.Address }) {
			return "the default network route is gone"
		}
	case "perimeter":
		open := m.open(p.Set)
		if slices.ContainsFunc(p.Open, func(element string) bool { return !slices.Contains(open, element) }) {
			return "the perimeter closed a port that was open"
		}
	case "link":
		// One of them is enough: the others may be off, and the check must not depend on one machine out of several.
		// The recorded time does not count again when the clock went back.
		now := m.peers()
		for id, before := range p.Peers {
			if now[id] != before && now[id] > m.started().UnixMilli() {
				return ""
			}
		}

		return "no paired machine has connected over Arca Link"
	default:
	}

	return ""
}

// check holds back the confirmation of a version on trial until the machine is as reachable as before the restart.
func (m *machine) check() error {
	s, err := m.read()
	if err != nil {
		return err
	}

	h := m.history(s)
	if !s.trying(h) {
		return nil
	}

	if h.Trial == nil {
		return fail(kindState, "nothing says what worked before this version started")
	}

	waiting := slices.Clone(h.Trial.Probes)
	reason := ""

	for until := time.Now().Add(m.limit); ; time.Sleep(m.pause) {
		// The first one names the cause: without a gateway there is no Arca Link either.
		reason = ""
		waiting = slices.DeleteFunc(waiting, func(p probe) bool {
			words := m.missing(p)
			if reason == "" {
				reason = words
			}

			return words == ""
		})

		if len(waiting) == 0 {
			return nil
		}

		if time.Now().After(until) {
			break
		}
	}

	h.Trial.Reason = reason
	_ = m.remember(h)

	// The version before can be too old to know this helper. The media then reads the reason.
	if m.outside() != nil {
		record, _ := json.Marshal(h.Trial) //nolint:errchkjson
		_ = m.replace(m.outsideFile(), record)
	}

	return fail(kindState, "%s", reason)
}

// bootTime follows the clock when it is set after the start.
func bootTime() time.Time {
	data, _ := os.ReadFile("/proc/uptime")
	seconds, _, _ := strings.Cut(string(data), " ")

	up, err := strconv.ParseFloat(seconds, 64)
	if err != nil {
		return time.Now()
	}

	return time.Now().Add(-time.Duration(up * float64(time.Second)))
}
