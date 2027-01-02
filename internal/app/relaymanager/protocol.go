// Package relaymanager manages the host-local shared UDP relay.
package relaymanager

import (
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/netip"
	"regexp"
	"strconv"
	"strings"
)

// Version is the local relay manager protocol and storage schema version.
const Version = 1

const (
	DefaultStateDir = "/var/lib/awg-forge-relay-manager"
	DefaultSocket   = "/run/awg-forge-relay-manager.sock"
	DefaultHostDir  = "/var/lib/awg-forge-relay-host"
	MaxRequest      = 64 << 10
)

const (
	prepared   = "PREPARED"
	applying   = "APPLYING"
	committed  = "COMMITTED"
	recovery   = "RECOVERY_REQUIRED"
	rolledBack = "ROLLED_BACK"
)

var (
	validID        = regexp.MustCompile(`^[a-f0-9]{16}$`).MatchString
	validTx        = regexp.MustCompile(`^[A-Za-z0-9_-]{1,128}$`).MatchString
	validHash      = regexp.MustCompile(`^[a-f0-9]{64}$`).MatchString
	validInterface = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9_.-]{0,14}$`).MatchString
	validLabel     = regexp.MustCompile(`^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$`).MatchString
)

// Request represents one versioned local operation. Responses carry stable codes.
type Request struct {
	V                int       `json:"v"`
	Op               string    `json:"op"`
	Action           string    `json:"action,omitempty"`
	Tx               string    `json:"tx,omitempty"`
	ID               string    `json:"id,omitempty"`
	ExpectedRevision *uint64   `json:"expected_revision,omitempty"`
	PlanHash         string    `json:"plan_hash,omitempty"`
	Token            string    `json:"token,omitempty"`
	ListenPort       uint16    `json:"listen_port,omitempty"`
	Target           string    `json:"target,omitempty"`
	Image            string    `json:"image,omitempty"`
	Legacy           *Legacy   `json:"legacy,omitempty"`
	Nonce            string    `json:"nonce,omitempty"`
	Step             string    `json:"step,omitempty"`
	Host             *HostFact `json:"host,omitempty"`
}

// Response describes the durable result and the local verification status.
type Response struct {
	V             int         `json:"v"`
	Schema        int         `json:"schema"`
	Code          string      `json:"code"`
	Advice        string      `json:"advice,omitempty"`
	Phase         string      `json:"phase"`
	Revision      uint64      `json:"revision"`
	Committed     bool        `json:"committed"`
	PlanHash      string      `json:"plan_hash,omitempty"`
	Tx            string      `json:"tx,omitempty"`
	Nonce         string      `json:"nonce,omitempty"`
	Step          string      `json:"step,omitempty"`
	Entry         *EntryView  `json:"entry,omitempty"`
	Entries       []EntryView `json:"entries,omitempty"`
	Image         string      `json:"image,omitempty"`
	PreviousImage string      `json:"previous_image,omitempty"`
	Staged        bool        `json:"staged"`
	Frozen        bool        `json:"frozen"`
}

// Mapping is the complete owned IPv4 UDP ingress and forwarding tuple.
type Mapping struct {
	LocalIP    string `json:"local_ip"`
	Interface  string `json:"interface"`
	TargetIP   string `json:"target_ip"`
	TargetPort uint16 `json:"target_port"`
	ListenPort uint16 `json:"listen_port"`
}

// Legacy records the evidence needed to verify a reversible handoff.
type Legacy struct {
	Image       string  `json:"image"`
	ContainerID string  `json:"container_id"`
	ComposeHash string  `json:"compose_hash"`
	BackupHash  string  `json:"backup_hash"`
	Mapping     Mapping `json:"mapping"`
}

// HostFact describes the host installer observation for a challenge step.
type HostFact struct {
	ContainerID string `json:"container_id"`
	ComposeHash string `json:"compose_hash"`
	BackupHash  string `json:"backup_hash"`
	State       string `json:"state"`
}

// Entry stores a relay selection and its last known usable mapping.
type Entry struct {
	ID         string  `json:"id"`
	Token      string  `json:"token"`
	ListenPort uint16  `json:"listen_port"`
	Target     string  `json:"target"`
	Mapping    Mapping `json:"mapping"`
	Legacy     *Legacy `json:"legacy,omitempty"`
}

// EntryView augments the persisted configuration with verified local health.
type EntryView struct {
	Entry
	Status string `json:"status"`
	Code   string `json:"code"`
}

type failure string

func (f failure) Error() string { return string(f) }

const (
	invalidRequest  failure = "INVALID_REQUEST"
	stalePlan       failure = "STALE_PLAN"
	conflict        failure = "PORT_CONFLICT"
	foreignOwner    failure = "FOREIGN_OWNER"
	hostUnverified  failure = "HOST_UNVERIFIED"
	netUnavailable  failure = "NETWORK_UNAVAILABLE"
	routeInvalid    failure = "ROUTE_INVALID"
	forwardingOff   failure = "FORWARDING_DISABLED"
	dnsUnavailable  failure = "DNS_UNAVAILABLE"
	tupleUnverified failure = "TUPLE_UNVERIFIED"
)

func codeOf(err error, fallback string) string {
	var f failure
	if errors.As(err, &f) {
		return string(f)
	}
	return fallback
}

func decodeStrict(r io.Reader, value any) error {
	decoder := json.NewDecoder(r)
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(value); err != nil {
		return err
	}
	var extra json.RawMessage
	if err := decoder.Decode(&extra); !errors.Is(err, io.EOF) {
		return invalidRequest
	}
	return nil
}

func parseTarget(target string) (string, uint16, error) {
	host, rawPort, err := net.SplitHostPort(target)
	port, portErr := strconv.ParseUint(rawPort, 10, 16)
	if err != nil || portErr != nil || port == 0 || strconv.FormatUint(port, 10) != rawPort {
		return "", 0, invalidRequest
	}
	if ipv4(host) {
		return host, uint16(port), nil
	}
	domain := strings.TrimSuffix(host, ".")
	if len(domain) > 253 || !strings.ContainsAny(domain, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ") {
		return "", 0, invalidRequest
	}
	for label := range strings.SplitSeq(domain, ".") {
		if !validLabel(label) {
			return "", 0, invalidRequest
		}
	}
	return host, uint16(port), nil
}

func ipv4(s string) bool {
	addr, err := netip.ParseAddr(s)
	return err == nil && addr.Is4() && addr.IsGlobalUnicast() && !addr.IsLoopback()
}

func (m Mapping) valid() bool {
	return ipv4(m.LocalIP) && ipv4(m.TargetIP) && m.LocalIP != m.TargetIP &&
		validInterface(m.Interface) && m.ListenPort > 0 && m.TargetPort > 0
}

func digestValid(image string) bool {
	_, digest, qualified := strings.Cut(image, "@")
	if qualified {
		image = digest
	}
	return strings.HasPrefix(image, "sha256:") && validHash(strings.TrimPrefix(image, "sha256:"))
}

func (l Legacy) valid() bool {
	return digestValid(l.Image) && validHash(l.ContainerID) && validHash(l.ComposeHash) &&
		validHash(l.BackupHash) && l.Mapping.valid()
}

func (e Entry) valid() bool {
	host, port, err := parseTarget(e.Target)
	return validID(e.ID) && validID(e.Token) && e.ID != e.Token && err == nil &&
		e.Mapping.valid() && e.Mapping.ListenPort == e.ListenPort && e.Mapping.TargetPort == port &&
		(!ipv4(host) || host == e.Mapping.TargetIP) && (e.Legacy == nil || e.Legacy.valid())
}
