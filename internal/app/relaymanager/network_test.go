package relaymanager

import (
	"context"
	"errors"
	"slices"
	"strings"
	"testing"
)

func TestConntrackDrainRespectsPortZoneAndProofContinuity(t *testing.T) {
	m := Mapping{LocalIP: "192.0.2.1", Interface: "eth0", TargetIP: "198.51.100.10",
		ListenPort: 30012, TargetPort: 51820}
	flow := "ipv4 2 udp 17 20 src=203.0.113.2 dst=192.0.2.1 sport=10000 dport=30012 " +
		"src=198.51.100.10 dst=192.0.2.1 sport=51820 dport=10000 zone=5 mark=0 use=1\n"
	for _, tc := range []struct {
		name      string
		mayDelete bool
		output    string
		want      error
		deletes   int
	}{
		{name: "lost continuous proof", output: flow, want: tupleUnverified},
		{name: "different ingress same target", mayDelete: true, output: strings.Replace(flow, "30012", "30011", 1), want: tupleUnverified},
		{name: "directional zone rejected", mayDelete: true, output: strings.Replace(flow, "zone=", "zone-orig=", 1), want: tupleUnverified},
		{name: "exact flow", mayDelete: true, output: flow, deletes: 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			current := tc.output
			deletes := 0
			n := linuxNetwork{run: func(_ context.Context, name string, args ...string) (string, error) {
				switch name {
				case "ss", "iptables":
					return "", nil
				case "nft":
					return `{"nftables":[]}`, nil
				case "conntrack":
					if args[0] == "-L" {
						return current, nil
					}
					for _, expected := range [][2]string{{"--orig-dst", m.LocalIP}, {"--dport", "30012"},
						{"--reply-src", m.TargetIP}, {"--reply-port-src", "51820"}, {"--zone", "5"},
						{"--orig-src", "203.0.113.2"}, {"--sport", "10000"}, {"--reply-port-dst", "10000"}} {
						i := slices.Index(args, expected[0])
						if i == -1 || i+1 == len(args) || args[i+1] != expected[1] {
							t.Fatalf("delete scope lacks %q: %v", expected, args)
						}
					}
					deletes++
					current = ""
					return "", nil
				default:
					t.Fatalf("unexpected command %s", name)
					return "", nil
				}
			}}
			if err := n.drain(t.Context(), m, tc.mayDelete, func() error { return nil }); !errors.Is(err, tc.want) {
				t.Fatalf("drain error %v, want %v", err, tc.want)
			}
			if deletes != tc.deletes {
				t.Fatalf("deleted %d flows, want %d", deletes, tc.deletes)
			}
		})
	}
}

func TestAvailableRecognizesDockerDNATAndUDPListeners(t *testing.T) {
	for _, tc := range []struct {
		name      string
		rules     string
		listeners string
		want      error
	}{
		{name: "docker port range", rules: "-A DOCKER -p udp -m udp --dport 30010:30015 -j DNAT", want: conflict},
		{name: "docker separate port", rules: "-A DOCKER -p udp -m udp --dport 30020 -j DNAT"},
		{name: "bound IPv6 socket", listeners: "UNCONN 0 0 [::]:30012 [::]:*", want: conflict},
		{name: "other ingress chain", rules: "-A CUSTOM -p udp -m multiport --dports 30012,30021 -j REDIRECT", want: conflict},
	} {
		t.Run(tc.name, func(t *testing.T) {
			n := linuxNetwork{run: func(_ context.Context, name string, _ ...string) (string, error) {
				switch name {
				case "ss":
					return tc.listeners, nil
				case "iptables":
					return tc.rules, nil
				case "nft":
					return `{"nftables":[]}`, nil
				default:
					t.Fatalf("unexpected command %s", name)
					return "", nil
				}
			}}
			if err := n.available(t.Context(), 30012); !errors.Is(err, tc.want) {
				t.Fatalf("available error %v, want %v", err, tc.want)
			}
		})
	}
}

func TestWindowDeletesOnlyNewEntriesWithExactID(t *testing.T) {
	m := Mapping{LocalIP: "192.0.2.1", Interface: "eth0", TargetIP: "198.51.100.10", ListenPort: 30012, TargetPort: 51820}
	old := "ipv4 2 udp 17 20 src=203.0.113.2 dst=192.0.2.1 sport=10000 dport=30012 " +
		"src=192.0.2.1 dst=203.0.113.2 sport=30012 dport=10000 zone=5 id=99\n"
	fresh := strings.ReplaceAll(strings.ReplaceAll(old, "10000", "10001"), "id=99", "id=100")
	for _, tc := range []struct {
		name      string
		after     string
		verifyErr error
		want      error
		count     int
	}{
		{name: "only new tuple", after: old + fresh, count: 1},
		{name: "ambiguous", after: old + strings.Replace(fresh, "id=100", "", 1), want: tupleUnverified},
		{name: "new port owner", after: old + fresh, verifyErr: conflict, want: conflict},
	} {
		t.Run(tc.name, func(t *testing.T) {
			current := old
			deletes := 0
			n := linuxNetwork{run: func(context.Context, string, ...string) (string, error) { return current, nil },
				deleteFlow: func(_ context.Context, f flow) error {
					if f.id != "100" || f.zone != "5" || f.original[2] != "10001" || f.reply[3] != "10001" {
						t.Fatalf("unexpected deletion %+v", f)
					}
					current = old
					deletes++
					return nil
				}}
			before, err := n.untranslated(t.Context(), m)
			if err != nil {
				t.Fatal(err)
			}
			current = tc.after
			err = n.finishWindow(t.Context(), m, before, func() error { return tc.verifyErr })
			if !errors.Is(err, tc.want) || deletes != tc.count {
				t.Fatalf("err=%v, deletes=%d", err, deletes)
			}
		})
	}
}
