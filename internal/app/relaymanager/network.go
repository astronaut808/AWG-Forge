package relaymanager

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"runtime"
	"strconv"
	"strings"
	"time"
)

type network interface {
	lock(context.Context) (func(), error)
	route(context.Context, string, uint16, uint16) (Mapping, error)
	available(context.Context, uint16, ...string) error
	rules(context.Context, string, Mapping) ([4]bool, error)
	verify(context.Context, string, Mapping) error
	install(context.Context, string, Mapping) error
	remove(context.Context, string, Mapping, ...func() error) error
	clean(context.Context, string, Mapping) error
	switchWindow(context.Context, string, Mapping, Mapping) (func(string) error, error)
}

type linuxNetwork struct {
	deleteFlow func(context.Context, flow) error
	run        func(context.Context, string, ...string) (string, error)
}

func newNetwork() network { return linuxNetwork{run: runCommand, deleteFlow: kernelDelete} }

func (linuxNetwork) lock(ctx context.Context) (func(), error) {
	if runtime.GOOS != "linux" {
		return nil, netUnavailable
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	f, err := os.Open("/proc/self/ns/net")
	if err != nil {
		return nil, netUnavailable
	}
	if err := flock(ctx, f); err != nil {
		_ = f.Close()
		return nil, netUnavailable
	}
	return func() { _ = f.Close() }, nil
}

type commandOutput struct{ bytes.Buffer }

func (out *commandOutput) Write(p []byte) (int, error) {
	if out.Len()+len(p) > 4<<20 {
		return 0, errors.New("network command result too large")
	}
	return out.Buffer.Write(p)
}

func runCommand(ctx context.Context, name string, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	var out commandOutput
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Stdout = &out
	cmd.WaitDelay = time.Second
	if err := cmd.Run(); err != nil {
		return "", fmt.Errorf("%s: %w", name, err)
	}
	return out.String(), nil
}

func (n linuxNetwork) route(ctx context.Context, target string, listen, port uint16) (Mapping, error) {
	forward, err := os.ReadFile("/proc/sys/net/ipv4/ip_forward")
	if err != nil {
		return Mapping{}, netUnavailable
	}
	if strings.TrimSpace(string(forward)) != "1" {
		return Mapping{}, forwardingOff
	}
	if !ipv4(target) {
		return Mapping{}, routeInvalid
	}
	output, err := n.run(ctx, "ip", "-j", "-4", "route", "get", target)
	if err != nil {
		return Mapping{}, routeInvalid
	}
	var routes []struct {
		Type      string `json:"type"`
		Interface string `json:"dev"`
		LocalIP   string `json:"prefsrc"`
	}
	if json.Unmarshal([]byte(output), &routes) != nil || len(routes) != 1 ||
		(routes[0].Type != "" && routes[0].Type != "unicast") {
		return Mapping{}, routeInvalid
	}
	m := Mapping{LocalIP: routes[0].LocalIP, Interface: routes[0].Interface, TargetIP: target,
		TargetPort: port, ListenPort: listen}
	if !m.valid() {
		return Mapping{}, routeInvalid
	}
	return m, nil
}

const ownerPrefix = "awg-forge-relay-"

type kernelRule struct {
	table string
	chain string
	args  []string
}

func ruleSet(token string, mapping Mapping) [4]kernelRule {
	port := strconv.Itoa(int(mapping.ListenPort))
	remotePort := strconv.Itoa(int(mapping.TargetPort))
	owner := ownerPrefix + token
	forward := []string{"-p", "udp", "-m", "conntrack", "--ctstate", "DNAT", "--ctorigdst", mapping.LocalIP,
		"--ctorigdstport", port, "--ctreplsrc", mapping.TargetIP, "--ctreplsrcport", remotePort}
	spec := func(prefix []string, direction, suffix string, action ...string) []string {
		args := append(prefix, forward...)
		args = append(args, "--ctdir", direction, "-m", "comment", "--comment", owner+"-"+suffix, "-j")
		return append(args, action...)
	}
	return [4]kernelRule{
		{"nat", "PREROUTING", []string{"-i", mapping.Interface, "-d", mapping.LocalIP, "-p", "udp",
			"--dport", port, "-m", "comment", "--comment", owner + "-dnat", "-j", "DNAT",
			"--to-destination", mapping.TargetIP + ":" + remotePort}},
		{"nat", "POSTROUTING", spec([]string{"-o", mapping.Interface}, "ORIGINAL", "snat", "SNAT", "--to-source", mapping.LocalIP)},
		{"filter", "FORWARD", spec([]string{"-i", mapping.Interface, "-o", mapping.Interface}, "ORIGINAL", "out", "ACCEPT")},
		{"filter", "FORWARD", spec([]string{"-i", mapping.Interface, "-o", mapping.Interface}, "REPLY", "reply", "ACCEPT")},
	}
}

func (n linuxNetwork) tables(ctx context.Context) (string, string, error) {
	version, err := n.run(ctx, "iptables", "-V")
	if err != nil || !strings.Contains(version, "(nf_tables)") {
		return "", "", netUnavailable
	}
	nat, err := n.run(ctx, "iptables", "-w", "2", "-t", "nat", "-S")
	if err != nil {
		return "", "", netUnavailable
	}
	filter, err := n.run(ctx, "iptables", "-w", "2", "-t", "filter", "-S")
	if err != nil {
		return "", "", netUnavailable
	}
	return nat, filter, nil
}

func argument(rule []string, names ...string) string {
	for i := 2; i+1 < len(rule); i++ {
		for _, name := range names {
			if rule[i] == name {
				return strings.Trim(rule[i+1], `"`)
			}
		}
	}
	return ""
}

func (n linuxNetwork) rules(ctx context.Context, token string, m Mapping) ([4]bool, error) {
	var present [4]bool
	if !validID(token) || !m.valid() {
		return present, invalidRequest
	}
	nat, filter, err := n.tables(ctx)
	if err != nil {
		return present, err
	}
	specs := ruleSet(token, m)
	prefix := ownerPrefix + token + "-"
	for _, table := range []struct{ name, listing string }{{"nat", nat}, {"filter", filter}} {
		for raw := range strings.SplitSeq(table.listing, "\n") {
			line := strings.Fields(raw)
			if len(line) < 3 || line[0] != "-A" {
				continue
			}
			comment := argument(line, "--comment")
			if !strings.HasPrefix(comment, prefix) {
				continue
			}
			match := false
			for i, spec := range specs {
				if table.name != spec.table || line[1] != spec.chain || comment != argument(append([]string{"-A", spec.chain}, spec.args...), "--comment") {
					continue
				}
				if present[i] || n.rule(ctx, "-C", spec) != nil {
					return present, foreignOwner
				}
				present[i] = true
				match = true
				break
			}
			if !match {
				return present, foreignOwner
			}
		}
	}
	return present, nil
}

func (n linuxNetwork) rule(ctx context.Context, op string, spec kernelRule) error {
	args := append([]string{"-w", "2", "-t", spec.table, op, spec.chain}, spec.args...)
	if _, err := n.run(ctx, "iptables", args...); err != nil {
		return netUnavailable
	}
	return nil
}

func negated(rule []string, names ...string) bool {
	for i := 2; i+1 < len(rule); i++ {
		for _, name := range names {
			if rule[i] == name && (rule[i-1] == "!" || rule[i+1] == "!") {
				return true
			}
		}
	}
	return false
}

func portInRule(value string, port uint16) bool {
	if value == "" {
		return true
	}
	p := uint64(port)
	for item := range strings.SplitSeq(value, ",") {
		low, high, rangePort := strings.Cut(item, ":")
		if !rangePort {
			high = low
		}
		start, errLow := strconv.ParseUint(low, 10, 16)
		end, errHigh := strconv.ParseUint(high, 10, 16)
		if errLow != nil || errHigh != nil || start > end || (start <= p && p <= end) {
			return true
		}
	}
	return false
}

func (n linuxNetwork) available(ctx context.Context, port uint16, allowed ...string) error {
	listeners, err := n.run(ctx, "ss", "-Haun", "sport = :"+strconv.Itoa(int(port)))
	if err != nil {
		return netUnavailable
	}
	if strings.TrimSpace(listeners) != "" {
		return conflict
	}
	nat, err := n.run(ctx, "iptables", "-w", "2", "-t", "nat", "-S")
	if err != nil {
		return netUnavailable
	}
	for raw := range strings.SplitSeq(nat, "\n") {
		line := strings.Fields(raw)
		if len(line) < 3 || line[0] != "-A" {
			continue
		}
		jump, proto := argument(line, "-j", "--jump"), argument(line, "-p", "--protocol")
		explicit := argument(line, "--dport", "--destination-port", "--dports", "--destination-ports")
		// PREROUTING and Docker jumps may match the port in a child chain.
		ingress := line[1] == "PREROUTING" || strings.HasPrefix(line[1], "DOCKER")
		natTarget := jump == "DNAT" || jump == "REDIRECT" || jump == "NETMAP"
		if !natTarget && (!ingress || explicit == "") {
			continue
		}
		if proto != "" && proto != "udp" && proto != "17" && proto != "all" &&
			!negated(line, "-p", "--protocol") {
			continue
		}
		comment := argument(line, "--comment")
		owned := false
		for _, owner := range allowed {
			owned = owned || comment == ownerPrefix+owner+"-dnat"
		}
		if !owned && (portInRule(explicit, port) || negated(line, "--dport", "--destination-port", "--dports", "--destination-ports")) {
			return conflict
		}
	}
	return n.checkOtherNAT(ctx)
}

func (n linuxNetwork) checkOtherNAT(ctx context.Context) error {
	out, err := n.run(ctx, "nft", "-j", "list", "ruleset")
	if err != nil {
		return netUnavailable
	}
	var listing struct {
		Items []struct {
			Chain *struct{ Family, Table, Name, Hook, Type string }
			Rule  *struct{ Family, Table, Chain string }
		} `json:"nftables"`
	}
	if json.Unmarshal([]byte(out), &listing) != nil || listing.Items == nil {
		return netUnavailable
	}
	for _, base := range listing.Items {
		c := base.Chain
		if c == nil || (c.Family != "ip" && c.Family != "inet") || c.Hook != "prerouting" || c.Type != "nat" ||
			(c.Family == "ip" && c.Table == "nat" && c.Name == "PREROUTING") {
			continue
		}
		for _, item := range listing.Items {
			r := item.Rule
			if r != nil && r.Family == c.Family && r.Table == c.Table && r.Chain == c.Name {
				return foreignOwner
			}
		}
	}
	return nil
}

func (n linuxNetwork) verify(ctx context.Context, token string, m Mapping) error {
	rules, err := n.rules(ctx, token, m)
	if err != nil {
		return err
	}
	if rules != [4]bool{true, true, true, true} {
		return failure("RULES_MISSING")
	}
	if err := n.available(ctx, m.ListenPort, token); err != nil {
		return err
	}
	resolved, err := n.route(ctx, m.TargetIP, m.ListenPort, m.TargetPort)
	if err != nil {
		return err
	}
	if m != resolved {
		return routeInvalid
	}
	return nil
}

func (n linuxNetwork) install(ctx context.Context, token string, m Mapping) error {
	found, err := n.rules(ctx, token, m)
	if err != nil {
		return err
	}
	if err := n.available(ctx, m.ListenPort, token); err != nil {
		return err
	}
	actual, err := n.route(ctx, m.TargetIP, m.ListenPort, m.TargetPort)
	if err != nil {
		return err
	}
	if actual != m {
		return routeInvalid
	}
	spec := ruleSet(token, m)
	for _, i := range []int{3, 2, 1, 0} {
		if found[i] {
			continue
		}
		op := "-A"
		if i == 1 {
			op = "-I"
		}
		if err := n.rule(ctx, op, spec[i]); err != nil {
			return err
		}
	}
	return n.verify(ctx, token, m)
}

func (n linuxNetwork) remove(ctx context.Context, token string, m Mapping, proofs ...func() error) error {
	check := func() error {
		for _, verify := range proofs {
			if err := verify(); err != nil {
				return err
			}
		}
		return nil
	}
	if err := check(); err != nil {
		return err
	}
	found, err := n.rules(ctx, token, m)
	if err != nil {
		return err
	}
	if err := n.available(ctx, m.ListenPort, token); err != nil {
		return err
	}
	spec := ruleSet(token, m)
	if found[0] {
		if err := check(); err != nil {
			return err
		}
		if err := n.rule(ctx, "-D", spec[0]); err != nil {
			return err
		}
	}
	if err := n.available(ctx, m.ListenPort); err != nil {
		return err
	}
	if err := n.drain(ctx, m, found[0], check); err != nil {
		return err
	}
	for _, i := range []int{1, 2, 3} {
		if found[i] {
			if err := n.available(ctx, m.ListenPort); err != nil {
				return err
			}
			if err := check(); err != nil {
				return err
			}
			if err := n.rule(ctx, "-D", spec[i]); err != nil {
				return err
			}
		}
	}
	return nil
}

func (n linuxNetwork) clean(ctx context.Context, token string, m Mapping) error {
	found, err := n.rules(ctx, token, m)
	if err != nil {
		return err
	}
	if found != [4]bool{} {
		return foreignOwner
	}
	if err := n.available(ctx, m.ListenPort); err != nil {
		return err
	}
	return n.drain(ctx, m, false, nil)
}
