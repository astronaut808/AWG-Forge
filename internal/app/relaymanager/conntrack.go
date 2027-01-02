package relaymanager

import (
	"context"
	"strconv"
	"strings"
)

type flow struct {
	original [4]string
	reply    [4]string
	zone     string
	id       string
}

func scopedFlow(line string, mapping Mapping) (flow, bool) {
	var f flow
	fields := strings.Fields(line)
	if len(fields) == 0 || (fields[0] != "udp" &&
		(len(fields) < 3 || fields[0] != "ipv4" || fields[2] != "udp")) {
		return f, false
	}
	seen := map[string]int{}
	f.zone = "0"
	for _, keyValue := range fields {
		key, value, found := strings.Cut(keyValue, "=")
		if !found {
			continue
		}
		if key == "id" {
			id, err := strconv.ParseUint(value, 10, 32)
			if err != nil || seen[key] != 0 {
				return f, false
			}
			f.id = strconv.FormatUint(id, 10)
			seen[key]++
			continue
		}
		if key == "zone" {
			zone, err := strconv.ParseUint(value, 10, 16)
			if err != nil || seen[key] != 0 {
				return f, false
			}
			f.zone = strconv.FormatUint(zone, 10)
			seen[key]++
			continue
		}
		var index int
		switch key {
		case "src":
			index = 0
		case "dst":
			index = 1
		case "sport":
			index = 2
		case "dport":
			index = 3
		case "zone-orig", "zone-reply":
			return f, false
		default:
			continue
		}
		switch seen[key] {
		case 0:
			f.original[index] = value
		case 1:
			f.reply[index] = value
		default:
			return f, false
		}
		seen[key]++
	}
	for _, tuple := range [][4]string{f.original, f.reply} {
		for _, addr := range tuple[:2] {
			if !ipv4(addr) {
				return f, false
			}
		}
		for _, port := range tuple[2:] {
			p, err := strconv.ParseUint(port, 10, 16)
			if err != nil || p == 0 {
				return f, false
			}
		}
	}
	return f, f.original[1] == mapping.LocalIP && f.original[3] == strconv.Itoa(int(mapping.ListenPort)) &&
		f.reply[0] == mapping.TargetIP && f.reply[2] == strconv.Itoa(int(mapping.TargetPort))
}

func (n linuxNetwork) drain(ctx context.Context, mapping Mapping, mayDelete bool, proof func() error) error {
	scope := []string{"-f", "ipv4", "-p", "udp", "--dst-nat", "--orig-dst", mapping.LocalIP,
		"--dport", strconv.Itoa(int(mapping.ListenPort)), "--reply-src", mapping.TargetIP,
		"--reply-port-src", strconv.Itoa(int(mapping.TargetPort))}
	read := append([]string{"-L", "-o", "extended"}, scope...)
	out, err := n.run(ctx, "conntrack", read...)
	if err != nil {
		return tupleUnverified
	}
	var flows []flow
	for line := range strings.SplitSeq(strings.TrimSpace(out), "\n") {
		if line == "" {
			continue
		}
		f, ok := scopedFlow(line, mapping)
		if !mayDelete || !ok {
			return tupleUnverified
		}
		flows = append(flows, f)
	}
	for _, f := range flows {
		if err := n.available(ctx, mapping.ListenPort); err != nil {
			return err
		}
		if err := proof(); err != nil {
			return err
		}
		args := append([]string{"-D"}, scope...)
		args = append(args, "--orig-src", f.original[0], "--sport", f.original[2], "--reply-dst",
			f.reply[1], "--reply-port-dst", f.reply[3], "--zone", f.zone)
		// A flow can expire after the listing. Verify the complete scope below.
		_, _ = n.run(ctx, "conntrack", args...)
	}
	out, err = n.run(ctx, "conntrack", read...)
	if err != nil || strings.TrimSpace(out) != "" {
		return tupleUnverified
	}
	return nil
}

func (n linuxNetwork) untranslated(ctx context.Context, m Mapping) (map[flow]bool, error) {
	port := strconv.Itoa(int(m.ListenPort))
	out, err := n.run(ctx, "conntrack", "-L", "-o", "extended,id", "-f", "ipv4", "-p", "udp",
		"--orig-dst", m.LocalIP, "--dport", port, "--reply-src", m.LocalIP, "--reply-port-src", port)
	if err != nil {
		return nil, tupleUnverified
	}
	scope := m
	scope.TargetIP, scope.TargetPort = m.LocalIP, m.ListenPort
	flows := map[flow]bool{}
	for line := range strings.SplitSeq(strings.TrimSpace(out), "\n") {
		if line == "" {
			continue
		}
		f, ok := scopedFlow(line, scope)
		if !ok || f.id == "" || f.reply[1] != f.original[0] || f.reply[3] != f.original[2] || flows[f] {
			return nil, tupleUnverified
		}
		flows[f] = true
	}
	return flows, nil
}

// The returned proof lives only for the current network-lock section.
// It cannot be replayed from the journal after an interrupted switch.
func (n linuxNetwork) switchWindow(ctx context.Context, token string, old, next Mapping) (func(string) error, error) {
	rules, err := n.rules(ctx, token, old)
	if err != nil {
		return nil, err
	}
	if !rules[0] {
		return func(string) error { return nil }, nil
	}
	if err := n.available(ctx, old.ListenPort, token); err != nil {
		return nil, err
	}
	if next.ListenPort != old.ListenPort {
		if err := n.available(ctx, next.ListenPort); err != nil {
			return nil, err
		}
	}
	before, err := n.untranslated(ctx, next)
	if err != nil {
		return nil, err
	}
	return func(owner string) error {
		return n.finishWindow(ctx, next, before, func() error { return n.verify(ctx, owner, next) })
	}, nil
}

func (n linuxNetwork) finishWindow(ctx context.Context, next Mapping, before map[flow]bool, verify func() error) error {
	if err := verify(); err != nil {
		return err
	}
	after, err := n.untranslated(ctx, next)
	if err != nil {
		return err
	}
	for f := range after {
		if before[f] {
			continue
		}
		if err := verify(); err != nil {
			return err
		}
		if err := n.deleteFlow(ctx, f); err != nil {
			return tupleUnverified
		}
	}
	remaining, err := n.untranslated(ctx, next)
	if err != nil {
		return err
	}
	for f := range remaining {
		if !before[f] {
			return tupleUnverified
		}
	}
	return nil
}
