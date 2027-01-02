package relaymanager

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"
)

const (
	idA    = "000000000000000a"
	idB    = "000000000000000b"
	tokenA = "100000000000000a"
	tokenB = "100000000000000b"
)

type fakeNetwork struct {
	active         map[string]Mapping
	bound          map[uint16]bool
	installFailure string
	deletes        []string
	locked         bool
}

func (n *fakeNetwork) lock(context.Context) (func(), error) {
	if n.locked {
		return nil, errors.New("already locked")
	}
	n.locked = true
	return func() { n.locked = false }, nil
}

func (n *fakeNetwork) route(_ context.Context, ip string, listen, port uint16) (Mapping, error) {
	if !n.locked {
		return Mapping{}, netUnavailable
	}
	return Mapping{LocalIP: "192.0.2.1", Interface: "eth0", TargetIP: ip, ListenPort: listen, TargetPort: port}, nil
}

func (n *fakeNetwork) available(_ context.Context, port uint16, owners ...string) error {
	if !n.locked {
		return netUnavailable
	}
	if n.bound[port] {
		return conflict
	}
	for token, mapping := range n.active {
		allowed := false
		for _, owner := range owners {
			allowed = allowed || owner == token
		}
		if mapping.ListenPort == port && !allowed {
			return conflict
		}
	}
	return nil
}

func (n *fakeNetwork) rules(_ context.Context, token string, want Mapping) ([4]bool, error) {
	if !n.locked {
		return [4]bool{}, netUnavailable
	}
	actual, exists := n.active[token]
	if exists && actual != want {
		return [4]bool{}, foreignOwner
	}
	return [4]bool{exists, exists, exists, exists}, nil
}

func (n *fakeNetwork) verify(ctx context.Context, token string, m Mapping) error {
	if n.active[token] != m {
		return failure("RULES_MISSING")
	}
	return n.available(ctx, m.ListenPort, token)
}

func (n *fakeNetwork) install(ctx context.Context, token string, m Mapping) error {
	if err := n.available(ctx, m.ListenPort, token); err != nil {
		return err
	}
	n.active[token] = m
	if n.installFailure == token {
		n.installFailure = ""
		return netUnavailable
	}
	return nil
}

func (n *fakeNetwork) remove(ctx context.Context, token string, m Mapping, proofs ...func() error) error {
	if _, err := n.rules(ctx, token, m); err != nil {
		return err
	}
	if err := n.available(ctx, m.ListenPort, token); err != nil {
		return err
	}
	for _, verify := range proofs {
		if err := verify(); err != nil {
			return err
		}
	}
	delete(n.active, token)
	n.deletes = append(n.deletes, token)
	return nil
}

func (n *fakeNetwork) switchWindow(context.Context, string, Mapping, Mapping) (func(string) error, error) {
	return func(string) error { return nil }, nil
}

func (n *fakeNetwork) clean(ctx context.Context, token string, m Mapping) error {
	found, err := n.rules(ctx, token, m)
	if err != nil {
		return err
	}
	if found != [4]bool{} {
		return foreignOwner
	}
	return n.available(ctx, m.ListenPort)
}

func newTestManager(t *testing.T) (*manager, *fakeNetwork) {
	t.Helper()
	host, dir := t.TempDir(), t.TempDir()
	for _, path := range []string{host, dir} {
		if err := os.Chmod(path, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	m, err := openManager(t.Context(), dir, host, testImage('a'), false, false)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { m.store.close() })
	n := &fakeNetwork{active: map[string]Mapping{}, bound: map[uint16]bool{}}
	m.net = n
	m.lookup = func(context.Context, string, string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("198.51.100.10")}, nil
	}
	for _, owner := range []string{idA, idB, tokenA, tokenB} {
		if err := os.MkdirAll(filepath.Join(host, owner, "compose.next.yaml"), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	return m, n
}

func testImage(ch byte) string { return "sha256:" + strings.Repeat(string(ch), 64) }

func prepareApply(t *testing.T, m *manager, tx, id, token, target string, port uint16) Response {
	t.Helper()
	return call(t, m, Request{Op: "prepare", Action: "apply", Tx: tx, ID: id, Token: token, Target: target, ListenPort: port}, "OK")
}

func call(t *testing.T, m *manager, req Request, wantCode string) Response {
	t.Helper()
	req.V = Version
	if req.ExpectedRevision == nil {
		req.ExpectedRevision = new(m.s.Revision)
	}
	res := m.handle(t.Context(), req)
	if res.Code != wantCode {
		t.Fatalf("%s/%s returned %+v, want code %s", req.Op, req.Step, res, wantCode)
	}
	return res
}

func TestHotCRUDAndRollbackLeaveIndependentOwner(t *testing.T) {
	m, n := newTestManager(t)
	target := "198.51.100.10:51820"
	a := prepareApply(t, m, "apply-a", idA, tokenA, target, 30011)
	call(t, m, Request{Op: "apply", Tx: a.Tx, ID: idA, PlanHash: a.PlanHash}, "OK")
	aMapping := n.active[tokenA]
	b := prepareApply(t, m, "apply-b", idB, tokenB, target, 30012)
	n.installFailure = tokenB
	res := call(t, m, Request{Op: "apply", Tx: b.Tx, ID: idB, PlanHash: b.PlanHash}, string(netUnavailable))
	if res.Committed || res.Phase != rolledBack || len(n.active) != 1 || n.active[tokenA] != aMapping {
		t.Fatalf("failed apply changed independently owned mapping: %+v %+v", res, n.active)
	}
	b = prepareApply(t, m, "retry-b", idB, tokenB, target, 30012)
	bResult := call(t, m, Request{Op: "apply", Tx: b.Tx, ID: idB, PlanHash: b.PlanHash}, "OK")
	call(t, m, Request{Op: "apply", Tx: b.Tx, ID: idB, PlanHash: b.PlanHash, ExpectedRevision: new(b.Revision)}, "OK")
	if !bResult.Committed || len(n.active) != 2 {
		t.Fatalf("apply failed: %+v %+v", bResult, n.active)
	}
	rm := call(t, m, Request{Op: "prepare", Action: "remove", Tx: "remove-b", ID: idB}, "OK")
	call(t, m, Request{Op: "remove", Tx: rm.Tx, ID: idB, PlanHash: rm.PlanHash}, "OK")
	replay := call(t, m, Request{Op: "prepare", Action: "remove", Tx: "remove-again", ID: idB}, "OK")
	if !replay.Committed || len(n.active) != 1 || n.active[tokenA] != aMapping {
		t.Fatalf("replayed remove changed A or B tombstone: %+v %v", replay, n.active)
	}
	for _, owner := range n.deletes {
		if owner != tokenB {
			t.Fatalf("unexpected deletion of %s", owner)
		}
	}
}

func TestDurableRecoveryPreservesNewPortOwner(t *testing.T) {
	m, n := newTestManager(t)
	b := prepareApply(t, m, "apply-b", idB, tokenB, "198.51.100.10:51820", 30012)
	call(t, m, Request{Op: "apply", Tx: b.Tx, ID: idB, PlanHash: b.PlanHash}, "OK")
	move := prepareApply(t, m, "move-b", idB, tokenB, "198.51.100.20:51820", 30013)
	journal := m.s.Transactions[move.Tx]
	journal.Phase, journal.Step = applying, "remove-old"
	if err := m.put(journal); err != nil {
		t.Fatal(err)
	}
	delete(n.active, tokenB)
	n.bound[journal.Old.ListenPort] = true
	durable, err := m.store.load()
	if err != nil {
		t.Fatal(err)
	}
	m.s = durable
	res := call(t, m, Request{Op: "recover", Tx: move.Tx, ID: idB}, string(conflict))
	if res.Phase != recovery || len(n.active) != 0 || !n.bound[journal.Old.ListenPort] {
		t.Fatalf("recovery touched new UDP owner: %+v", res)
	}
	m = reopenWriter(t, m, m.s.Image, false, false)
	if pending := m.s.Transactions[move.Tx]; pending.Phase != recovery || pending.Step != "remove-old" || pending.Committed {
		t.Fatalf("lost interrupted stage: %+v", pending)
	}
	call(t, m, Request{Op: "recover", Tx: move.Tx, ID: idB}, string(conflict))
	delete(n.bound, journal.Old.ListenPort)
	res = call(t, m, Request{Op: "recover", Tx: move.Tx, ID: idB}, "OK")
	if res.Phase != rolledBack || n.active[tokenB] != journal.Old.Mapping {
		t.Fatalf("recovery did not restore old route: %+v %+v", res, n.active)
	}
}

func TestDNSStaleResultCannotRestoreRemovedRelay(t *testing.T) {
	m, n := newTestManager(t)
	b := prepareApply(t, m, "apply-b", idB, tokenB, "relay.example:51820", 30012)
	call(t, m, Request{Op: "apply", Tx: b.Tx, ID: idB, PlanHash: b.PlanHash}, "OK")
	job := m.dnsJobs()[0]
	m.finishDNS(t.Context(), job, nil, 0, dnsUnavailable)
	res := call(t, m, Request{Op: "status", ID: idB}, "OK")
	if res.Entry.Status != "DEGRADED" || n.active[tokenB] != job.entry.Mapping {
		t.Fatalf("DNS outage did not retain mapping: %+v", res)
	}
	rm := call(t, m, Request{Op: "prepare", Action: "remove", Tx: "remove-b", ID: idB}, "OK")
	call(t, m, Request{Op: "remove", Tx: rm.Tx, ID: idB, PlanHash: rm.PlanHash}, "OK")
	m.finishDNS(t.Context(), job, []string{"198.51.100.20"}, 51820, nil)
	if _, exists := m.s.Entries[idB]; exists || len(n.active) != 0 {
		t.Fatal("late DNS result reinstalled removed mapping")
	}
}

func TestConcurrentPrepareWhileDNSLookupIsInFlight(t *testing.T) {
	m, n := newTestManager(t)
	a := prepareApply(t, m, "apply-a", idA, tokenA, "198.51.100.11:51820", 30011)
	call(t, m, Request{Op: "apply", Tx: a.Tx, ID: idA, PlanHash: a.PlanHash}, "OK")
	wantA := m.s.Entries[idA]
	b := prepareApply(t, m, "apply-b", idB, tokenB, "relay.example:51820", 30012)
	applied := call(t, m, Request{Op: "apply", Tx: b.Tx, ID: idB, PlanHash: b.PlanHash}, "OK")

	started, release := make(chan struct{}), make(chan struct{})
	var delivered bool
	m.lookup = func(ctx context.Context, _, _ string) ([]netip.Addr, error) {
		close(started)
		select {
		case <-release:
			delivered = true
			return []netip.Addr{netip.MustParseAddr("198.51.100.20")}, nil
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	var workers sync.WaitGroup
	workers.Go(func() { m.refreshDNS(t.Context()) })
	finish := sync.OnceFunc(func() {
		close(release)
		workers.Wait()
	})
	defer finish()
	select {
	case <-started:
	case <-time.After(5 * time.Second):
		t.Fatal("DNS lookup did not start")
	}

	requests := []Request{
		{V: Version, Op: "prepare", Action: "remove", Tx: "remove-b", ID: idB, ExpectedRevision: &applied.Revision},
		{V: Version, Op: "prepare", Action: "apply", Tx: "update-b", ID: idB, ExpectedRevision: &applied.Revision,
			Token: tokenB, Target: "198.51.100.30:51820", ListenPort: 30012},
	}
	start := make(chan struct{})
	results := make([]Response, len(requests))
	var prepares sync.WaitGroup
	for i, req := range requests {
		prepares.Go(func() {
			<-start
			results[i] = m.handle(t.Context(), req)
		})
	}
	close(start)
	prepares.Wait()
	winner := 0
	if results[1].Code == "OK" {
		winner = 1
	}
	plan := results[winner]
	if plan.Code != "OK" || results[1-winner].Code != "STALE_PLAN" {
		t.Fatalf("expected one winning plan and one stale plan: %+v", results)
	}
	result := call(t, m, Request{Op: requests[winner].Action, Tx: plan.Tx, ID: idB,
		PlanHash: plan.PlanHash, ExpectedRevision: &plan.Revision}, "OK")
	m.mu.Lock()
	want := m.s
	m.mu.Unlock()
	finish()

	if !delivered {
		t.Fatal("DNS lookup timed out before the winner committed")
	}
	if !result.Committed || !reflect.DeepEqual(m.s, want) {
		t.Fatalf("late DNS changed the committed state: %+v", m.s)
	}
	m = reopenWriter(t, m, want.Image, false, false)
	if !reflect.DeepEqual(m.s, want) || m.s.Entries[idA] != wantA || n.active[tokenA] != wantA.Mapping {
		t.Fatalf("reopen lost the winner or changed A: %+v", m.s)
	}
	entry, exists := m.s.Entries[idB]
	mapping, active := n.active[tokenB]
	if winner == 0 {
		if exists || active || m.s.Tombstones[idB].Token != tokenB {
			t.Fatal("late DNS restored removed B")
		}
	} else if !exists || !active || entry.Mapping != mapping || mapping.TargetIP != "198.51.100.30" {
		t.Fatal("late DNS replaced updated B")
	}
}

func TestLeaseAndPrivateState(t *testing.T) {
	m, _ := newTestManager(t)
	dir := m.store.root.Name()
	ctx, cancel := context.WithTimeout(t.Context(), 65*time.Millisecond)
	defer cancel()
	if _, err := openStore(ctx, dir); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("expected exclusive store lease, got %v", err)
	}
	info, err := os.Stat(filepath.Join(dir, "state.json"))
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("state was not private: %v %v", info, err)
	}
	if err := os.Chmod(filepath.Join(dir, "state.json"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := m.store.load(); err == nil {
		t.Fatal("accepted nonprivate state")
	}
}

func TestUpgradeStageCASReplayAndLaterRollbackState(t *testing.T) {
	m, n := newTestManager(t)
	imageA, imageB := testImage('a'), testImage('b')
	b := prepareApply(t, m, "apply-b", idB, tokenB, "relay.example:51820", 30012)
	call(t, m, Request{Op: "apply", Tx: b.Tx, ID: idB, PlanHash: b.PlanHash}, "OK")
	oldB := m.s.Entries[idB]
	if jobs := m.dnsJobs(); len(jobs) != 1 || jobs[0].entry != oldB {
		t.Fatalf("expected a DNS job for B: %+v", jobs)
	}
	freeze := call(t, m, Request{Op: "upgrade-prepare", Tx: "a-to-b", Image: imageB}, "OK")
	call(t, m, Request{Op: "prepare", Action: "apply", ID: idA, Tx: "too-early"}, "WRITER_FROZEN")
	dir := m.store.root.Name()
	m.store.close()
	stage, err := openManager(t.Context(), dir, m.hostDir, imageB, true, false)
	if err != nil {
		t.Fatal(err)
	}
	defer stage.store.close()
	stage.net = n
	if jobs := stage.dnsJobs(); len(jobs) != 0 {
		t.Fatalf("staged writer scheduled DNS jobs: %+v", jobs)
	}
	call(t, stage, Request{Op: "prepare", Action: "apply", ID: idA, Tx: "staged"}, "WRITER_FROZEN")
	call(t, stage, Request{Op: "upgrade-verify", Tx: freeze.Tx, Image: imageB}, "OK")
	res := call(t, stage, Request{Op: "upgrade-commit", Tx: freeze.Tx, Image: imageB}, "OK")
	if !res.Committed || res.Staged || res.Image != imageB {
		t.Fatalf("upgrade never published durable commit: %+v", res)
	}
	stage = reopenWriter(t, stage, imageB, true, false)
	replay := call(t, stage, Request{Op: "upgrade-commit", Tx: freeze.Tx, Image: imageB, ExpectedRevision: new(freeze.Revision)}, "OK")
	if !reflect.DeepEqual(replay, res) || stage.staged || stage.frozen() {
		t.Fatalf("restart after lost commit reply changed the result: %+v", replay)
	}
	a := prepareApply(t, stage, "apply-a", idA, tokenA, "198.51.100.10:51820", 30011)
	call(t, stage, Request{Op: "apply", Tx: a.Tx, ID: idA, PlanHash: a.PlanHash}, "OK")
	wantA := stage.s.Entries[idA]
	stage.lookup = func(context.Context, string, string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("198.51.100.20")}, nil
	}
	stage.refreshDNS(t.Context())
	wantB := stage.s.Entries[idB]
	if wantB.Mapping.TargetIP != "198.51.100.20" || n.active[tokenB] != wantB.Mapping {
		t.Fatalf("DNS did not remap B: %+v", wantB)
	}
	journal := stage.s.Transactions
	var remap transaction
	for _, tx := range journal {
		if tx.ID == idB && tx.Action == "dns" {
			remap = tx
		}
	}
	if !remap.Committed || remap.Old == nil || *remap.Old != oldB || remap.Next == nil || *remap.Next != wantB {
		t.Fatalf("missing committed DNS remap: %+v", remap)
	}
	call(t, stage, Request{Op: "upgrade-commit", Tx: freeze.Tx, Image: imageB, ExpectedRevision: new(freeze.Revision)}, "OK")
	stage.store.close()

	restarted, err := openManager(t.Context(), dir, m.hostDir, imageB, true, false)
	if err != nil {
		t.Fatal(err)
	}
	restarted.net = n
	rollback := call(t, restarted, Request{Op: "upgrade-prepare", Tx: "b-to-a", Image: imageA}, "OK")
	restarted.store.close()

	previous, err := openManager(t.Context(), dir, m.hostDir, imageA, true, false)
	if err != nil {
		t.Fatal(err)
	}
	defer previous.store.close()
	previous.net = n
	call(t, previous, Request{Op: "upgrade-commit", Tx: rollback.Tx, Image: imageA}, "OK")
	if previous.s.Image != imageA || !reflect.DeepEqual(previous.s.Transactions, journal) ||
		previous.s.Entries[idA] != wantA || previous.s.Entries[idB] != wantB ||
		len(n.active) != 2 || n.active[tokenA] != wantA.Mapping || n.active[tokenB] != wantB.Mapping {
		t.Fatalf("rollback discarded intervening CRUD or DNS remap: %+v", previous.s)
	}
}

func prepareLegacyMigration(t *testing.T, m *manager, n *fakeNetwork) (*Legacy, Response) {
	t.Helper()
	legacy := &Legacy{Image: testImage('b'), ContainerID: strings.Repeat("b", 64),
		BackupHash: strings.Repeat("a", 64), Mapping: Mapping{
			LocalIP: "192.0.2.1", Interface: "eth0", TargetIP: "198.51.100.10", ListenPort: 30012, TargetPort: 51820}}
	dir := filepath.Join(m.hostDir, idB)
	compose := []byte("services: {}\n")
	hash := sha256.Sum256(compose)
	legacy.ComposeHash = hex.EncodeToString(hash[:])
	if err := os.WriteFile(filepath.Join(dir, "compose.yaml"), compose, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(dir, "runtime"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "runtime", "mapping"),
		[]byte(fmt.Sprintf("%s %d %s %d\n", legacy.Mapping.LocalIP, legacy.Mapping.ListenPort,
			legacy.Mapping.TargetIP, legacy.Mapping.TargetPort)), 0o600); err != nil {
		t.Fatal(err)
	}
	n.active[idB] = legacy.Mapping
	res := call(t, m, Request{Op: "prepare", Action: "migrate-to-shared", ID: idB, Tx: "forward", Token: tokenB,
		ListenPort: 30012, Target: "198.51.100.10:51820", Legacy: legacy}, "OK")
	return legacy, res
}

func TestMigrationRequiresMatchingFenceAndCommitsBeforeHostCleanup(t *testing.T) {
	m, n := newTestManager(t)
	legacy, res := prepareLegacyMigration(t, m, n)
	dir := filepath.Join(m.hostDir, idB)
	compose, err := os.ReadFile(filepath.Join(dir, "compose.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	advance := func(step, host, want string) {
		t.Helper()
		res = call(t, m, Request{Op: "migration", Step: step, ID: idB, Tx: "forward", Nonce: res.Nonce, PlanHash: res.PlanHash,
			Host: &HostFact{State: host, ContainerID: legacy.ContainerID, BackupHash: legacy.BackupHash, ComposeHash: legacy.ComposeHash}}, want)
	}
	advance("snapshot", "frozen", "OK")
	advance("activate", "running", string(hostUnverified))
	if n.active[idB] != legacy.Mapping {
		t.Fatal("removed legacy ingress without a stopped writer observation")
	}
	advance("activate", "stopped", "OK")
	if !res.Committed || res.Step != "finalize" || n.active[tokenB] != legacy.Mapping {
		t.Fatalf("failed to commit handoff: %+v", res)
	}
	advance("finalize", "cleared", string(foreignOwner))
	if err := os.Remove(filepath.Join(dir, "compose.yaml")); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(filepath.Join(dir, "runtime", "mapping")); err != nil {
		t.Fatal(err)
	}
	advance("finalize", "cleared", "OK")
	if !res.Committed || res.Step != "" || res.Phase != committed {
		t.Fatalf("failed to finish committed migration: %+v", res)
	}

	res = call(t, m, Request{Op: "prepare", Action: "migrate-to-legacy", ID: idB, Tx: "reverse", Legacy: legacy}, "OK")
	advance = func(step, host, want string) {
		t.Helper()
		res = call(t, m, Request{Op: "migration", Step: step, ID: idB, Tx: "reverse", Nonce: res.Nonce, PlanHash: res.PlanHash,
			Host: &HostFact{State: host, ContainerID: legacy.ContainerID, BackupHash: legacy.BackupHash, ComposeHash: legacy.ComposeHash}}, want)
	}
	advance("snapshot", "stopped", "OK")
	advance("activate", "stopped", "OK")
	advance("restore", "stopped", "OK")
	// The attempted legacy launch installed its rules but stopped before the
	// installer could verify the transfer. Compensation must remove them first.
	if err := os.WriteFile(filepath.Join(dir, "compose.yaml"), compose, 0o600); err != nil {
		t.Fatal(err)
	}
	n.active[idB] = legacy.Mapping
	advance("cancel-legacy", "stopped", "OK")
	if err := os.Remove(filepath.Join(dir, "compose.yaml")); err != nil {
		t.Fatal(err)
	}
	advance("abort", "stopped", "OK")
	if res.Committed || res.Phase != rolledBack || len(n.active) != 1 || n.active[tokenB] != legacy.Mapping {
		t.Fatalf("reverse compensation did not restore shared ownership: %+v %+v", res, n.active)
	}
}

func TestOfflineNDJSONRejectsUnknownFields(t *testing.T) {
	m, _ := newTestManager(t)
	opts := Options{StateDir: m.store.root.Name(), HostDir: m.hostDir}
	m.store.close()
	var output bytes.Buffer
	err := Offline(t.Context(), opts, strings.NewReader("{\"v\":1,\"op\":\"health\",\"unknown\":true}\n"), &output)
	var res Response
	if json.Unmarshal(output.Bytes(), &res) != nil || res.Code != string(invalidRequest) || err == nil {
		t.Fatalf("unexpected wire response: %s (%v)", output.Bytes(), err)
	}
}

func TestLegacyReservationsWithoutIngress(t *testing.T) {
	for _, path := range []string{"compose.yaml", "compose.next.yaml", "runtime/mapping", "runtime/mapping.next", "runtime/invalid"} {
		t.Run(path, func(t *testing.T) {
			m, n := newTestManager(t)
			dir := filepath.Join(m.hostDir, idA)
			if err := os.Remove(filepath.Join(dir, "compose.next.yaml")); err != nil {
				t.Fatal(err)
			}
			if err := os.Mkdir(filepath.Join(dir, "runtime"), 0o700); err != nil {
				t.Fatal(err)
			}
			payload := "192.0.2.1 30012 198.51.100.10 51820\n"
			if strings.HasPrefix(path, "compose") {
				payload = fmt.Sprintf("    command: [\"relay\",\"serve\",%q,\"30012\",\"relay.example\",\"51820\",\"auto\",\"auto\"]\n", idA)
			}
			want := string(conflict)
			if path == "runtime/invalid" {
				payload, path, want = "truncated", "runtime/mapping", string(hostUnverified)
			}
			if err := os.WriteFile(filepath.Join(dir, path), []byte(payload), 0o600); err != nil {
				t.Fatal(err)
			}
			call(t, m, Request{Op: "prepare", Action: "apply", ID: idB, Tx: "b", Token: tokenB,
				ListenPort: 30012, Target: "198.51.100.10:51820"}, want)
			if len(n.active) != 0 || len(m.s.Transactions) != 0 {
				t.Fatal("legacy conflict allowed mutation")
			}
		})
	}
}

func TestLegacyDNSChange(t *testing.T) {
	for _, tc := range []struct {
		name, target, step, want, phase string
		reverse, restart                bool
	}{
		{name: "abort before cleanup", target: "relay.example", step: "abort", want: "OK", phase: rolledBack},
		{name: "forward compensation", target: "relay.example", restart: true, step: "finalize", want: "OK", phase: rolledBack},
		{name: "reverse finalize", target: "relay.example", reverse: true, step: "finalize", want: "OK", phase: committed},
		{name: "reverse cancellation", target: "relay.example", reverse: true, step: "cancel-legacy", want: string(stalePlan), phase: recovery},
		{name: "static abort", target: "198.51.100.10", step: "abort", want: string(stalePlan), phase: recovery},
		{name: "static reverse", target: "198.51.100.10", reverse: true, step: "finalize", want: string(stalePlan), phase: recovery},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m, n := newTestManager(t)
			dir := filepath.Join(m.hostDir, idA)
			compose := fmt.Sprintf("    command: [\"relay\",\"serve\",%q,\"30011\",%q,\"51820\",\"auto\",\"auto\"]\n", idA, tc.target)
			sum := sha256.Sum256([]byte(compose))
			legacy := &Legacy{Image: testImage('b'), ContainerID: strings.Repeat("b", 64), ComposeHash: hex.EncodeToString(sum[:]),
				BackupHash: strings.Repeat("a", 64), Mapping: Mapping{LocalIP: "192.0.2.1", Interface: "eth0",
					TargetIP: "198.51.100.10", ListenPort: 30011, TargetPort: 51820}}
			if err := os.Mkdir(filepath.Join(dir, "runtime"), 0o700); err != nil {
				t.Fatal(err)
			}
			composePath, mappingPath := filepath.Join(dir, "compose.yaml"), filepath.Join(dir, "runtime", "mapping")
			startLegacy := func(mapping Mapping) {
				t.Helper()
				if err := os.WriteFile(composePath, []byte(compose), 0o600); err != nil {
					t.Fatal(err)
				}
				payload := fmt.Sprintf("%s %d %s %d\n", mapping.LocalIP, mapping.ListenPort, mapping.TargetIP, mapping.TargetPort)
				if err := os.WriteFile(mappingPath, []byte(payload), 0o600); err != nil {
					t.Fatal(err)
				}
				n.active[idA] = mapping
			}
			startLegacy(legacy.Mapping)
			res := call(t, m, Request{Op: "prepare", Action: "migrate-to-shared", Tx: "forward", ID: idA, Token: tokenA,
				ListenPort: 30011, Target: tc.target + ":51820", Legacy: legacy}, "OK")
			advance := func(step, host, want string) {
				t.Helper()
				res = call(t, m, Request{Op: "migration", Step: step, ID: idA, Tx: res.Tx, PlanHash: res.PlanHash, Nonce: res.Nonce,
					Host: &HostFact{State: host, ComposeHash: legacy.ComposeHash, ContainerID: legacy.ContainerID, BackupHash: legacy.BackupHash}}, want)
			}
			if tc.restart || tc.reverse {
				advance("snapshot", "frozen", "OK")
				if tc.restart {
					advance("restore", "stopped", "OK")
				} else {
					advance("activate", "stopped", "OK")
					for _, path := range []string{composePath, mappingPath} {
						if err := os.Remove(path); err != nil {
							t.Fatal(err)
						}
					}
					advance("finalize", "cleared", "OK")
					res = call(t, m, Request{Op: "prepare", Action: "migrate-to-legacy", ID: idA, Tx: "reverse", Legacy: legacy}, "OK")
					advance("snapshot", "stopped", "OK")
					advance("activate", "stopped", "OK")
					advance("restore", "stopped", "OK")
				}
			}
			current := legacy.Mapping
			current.TargetIP = "198.51.100.20"
			startLegacy(current)
			deletes := len(n.deletes)
			host := "running"
			if tc.step == "cancel-legacy" {
				host = "stopped"
			}
			advance(tc.step, host, tc.want)
			if res.Phase != tc.phase || n.active[idA] != current || len(n.deletes) != deletes {
				t.Fatalf("unexpected result %+v, active=%+v", res, n.active)
			}
		})
	}
}

func TestBoundedReplayPreservesPendingMigration(t *testing.T) {
	m, n := newTestManager(t)
	legacy := &Legacy{Image: testImage('b'), ContainerID: strings.Repeat("b", 64), ComposeHash: strings.Repeat("c", 64),
		BackupHash: strings.Repeat("a", 64), Mapping: Mapping{LocalIP: "192.0.2.1", Interface: "eth0",
			TargetIP: "198.51.100.10", ListenPort: 30011, TargetPort: 51820}}
	n.active[idA] = legacy.Mapping
	a := call(t, m, Request{Op: "prepare", Action: "migrate-to-shared", Tx: "forward", ID: idA, Token: tokenA,
		ListenPort: 30011, Target: "198.51.100.10:51820", Legacy: legacy}, "OK")
	tx := m.s.Transactions[a.Tx]
	if err := m.commit(tx, "finalize"); err != nil {
		t.Fatal(err)
	}
	delete(n.active, idA)
	n.active[tokenA] = legacy.Mapping
	var b Response
	for i := range 220 {
		b = prepareApply(t, m, fmt.Sprintf("b-%d", i), idB, tokenB, "198.51.100.10:51820", 30012)
		call(t, m, Request{Op: "apply", ID: idB, Tx: b.Tx, PlanHash: b.PlanHash}, "OK")
	}
	state, err := m.store.load()
	if err != nil {
		t.Fatal(err)
	}
	m.s = state
	if len(state.Transactions) > replayLimit+1 || !state.Transactions[a.Tx].pending() ||
		state.Entries[idA].Legacy == nil || state.ReservedTokens[tokenB] != idB {
		t.Fatalf("lost durable state or unbounded replay: %d", len(state.Transactions))
	}
	replay := call(t, m, Request{Op: "apply", ID: idB, Tx: b.Tx, PlanHash: b.PlanHash, ExpectedRevision: new(b.Revision)}, "OK")
	if !replay.Committed {
		t.Fatal("latest replay lost commit")
	}
	call(t, m, Request{Op: "prepare", Action: "apply", ID: tokenB, Tx: "collision", Token: "100000000000000c",
		ListenPort: 30013, Target: "198.51.100.10:51820"}, string(foreignOwner))
	res := call(t, m, Request{Op: "migration", Step: "finalize", ID: idA, Tx: a.Tx, Nonce: a.Nonce, PlanHash: a.PlanHash,
		Host: &HostFact{State: "cleared", ComposeHash: legacy.ComposeHash, ContainerID: legacy.ContainerID, BackupHash: legacy.BackupHash}}, "OK")
	if res.Step != "" || !res.Committed {
		t.Fatalf("failed to resume persisted migration: %+v", res)
	}
}

func TestStatusAndDiagnoseExitCodes(t *testing.T) {
	m, n := newTestManager(t)
	a := prepareApply(t, m, "a", idA, tokenA, "198.51.100.10:51820", 30011)
	diagnose := call(t, m, Request{Op: "diagnose", ID: idA}, "TRANSACTION_PENDING")
	if diagnose.Advice == "" || diagnose.Phase != recovery {
		t.Fatalf("missing recovery guidance: %+v", diagnose)
	}
	call(t, m, Request{Op: "apply", ID: idA, Tx: a.Tx, PlanHash: a.PlanHash}, "OK")
	n.bound[30011] = true
	status := call(t, m, Request{Op: "status", ID: idA}, string(conflict))
	if status.Advice != "" || status.Phase != "ERROR" {
		t.Fatalf("invalid status response: %+v", status)
	}
	delete(n.bound, 30011)
	rm := call(t, m, Request{Op: "prepare", Action: "remove", ID: idA, Tx: "rm"}, "OK")
	call(t, m, Request{Op: "remove", ID: idA, Tx: rm.Tx, PlanHash: rm.PlanHash}, "OK")
	call(t, m, Request{Op: "status", ID: idA}, "RELAY_REMOVED")
}

// Exercise the real scoped removal adapter against an interrupted kernel
// snapshot while the other routes and the namespace lease stay in the fixture.
type interruptedNetwork struct {
	*fakeNetwork
	kernel linuxNetwork
}

func (n interruptedNetwork) remove(ctx context.Context, token string, mapping Mapping, proofs ...func() error) error {
	return n.kernel.remove(ctx, token, mapping, proofs...)
}

func TestMigrationRestartAtOwnershipBoundaries(t *testing.T) {
	const ownerX = "000000000000000c"
	const ownerC = "000000000000000d"
	for _, tc := range []struct {
		name, progress, want       string
		committed, finished, bound bool
	}{
		{name: "lost ingress with residual flow", progress: "remove-legacy", want: string(tupleUnverified)},
		{name: "new owner before purge", progress: "remove-legacy", want: string(conflict)},
		{name: "new owner after cleanup", progress: "install-shared", want: string(conflict)},
		{name: "foreign bind after cleanup", progress: "install-shared", want: string(conflict), bound: true},
		{name: "commit before host cleanup", committed: true, want: "OK"},
		{name: "lost final reply", committed: true, finished: true, want: "OK"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m, n := newTestManager(t)
			a := prepareApply(t, m, "apply-a", idA, tokenA, "198.51.100.10:51820", 30011)
			call(t, m, Request{Op: "apply", Tx: a.Tx, ID: idA, PlanHash: a.PlanHash}, "OK")
			legacy, res := prepareLegacyMigration(t, m, n)
			other := n.active[tokenA]
			independent := other
			independent.ListenPort = 30013
			n.active[ownerC] = independent
			advance := func(step, host, want string) {
				t.Helper()
				res = call(t, m, Request{Op: "migration", Step: step, ID: idB, Tx: res.Tx,
					Nonce: res.Nonce, PlanHash: res.PlanHash, Host: &HostFact{State: host,
						ContainerID: legacy.ContainerID, BackupHash: legacy.BackupHash, ComposeHash: legacy.ComposeHash}}, want)
			}
			advance("snapshot", "frozen", "OK")
			if tc.committed {
				advance("activate", "stopped", "OK")
				for _, path := range []string{"compose.yaml", "runtime/mapping"} {
					if err := os.Remove(filepath.Join(m.hostDir, idB, path)); err != nil {
						t.Fatal(err)
					}
				}
				if tc.finished {
					advance("finalize", "cleared", "OK")
				}
			} else {
				tx := m.s.Transactions[res.Tx]
				tx.Progress = tc.progress
				if err := m.put(tx); err != nil {
					t.Fatal(err)
				}
				delete(n.active, idB)
				if tc.bound {
					n.bound[legacy.Mapping.ListenPort] = true
				} else if tc.want == string(conflict) {
					n.active[ownerX] = legacy.Mapping
				}
			}

			dir := m.store.root.Name()
			m.store.close()
			var err error
			m, err = openManager(t.Context(), dir, m.hostDir, testImage('a'), false, false)
			if err != nil {
				t.Fatal(err)
			}
			defer m.store.close()
			flows := "ipv4 2 udp 17 20 src=203.0.113.2 dst=192.0.2.1 sport=10000 dport=30012 " +
				"src=198.51.100.10 dst=192.0.2.1 sport=51820 dport=10000 zone=5 mark=0 use=1\n"
			kernel := linuxNetwork{run: func(_ context.Context, name string, args ...string) (string, error) {
				if !n.locked {
					t.Fatal("kernel operation outside network lock")
				}
				switch name {
				case "iptables":
					if args[0] == "-V" {
						return "iptables (nf_tables)", nil
					}
					if args[4] == "-S" && args[3] == "nat" && n.active[ownerX] != (Mapping{}) {
						return "-A PREROUTING -p udp --dport 30012 -m comment --comment awg-forge-relay-" + ownerX + "-dnat -j DNAT", nil
					}
					if args[4] != "-S" {
						t.Fatalf("unexpected firewall operation: %v", args)
					}
				case "conntrack":
					if args[0] != "-L" {
						t.Fatalf("purge after loss of continuous ownership: %v", args)
					}
					return flows, nil
				case "nft":
					return `{"nftables":[]}`, nil
				case "ss":
					if n.bound[legacy.Mapping.ListenPort] {
						return "UNCONN 0 0 0.0.0.0:30012 0.0.0.0:*", nil
					}
				default:
					t.Fatalf("unexpected command %s", name)
				}
				return "", nil
			}}
			m.net = interruptedNetwork{n, kernel}
			m.reconcile(t.Context())
			res = call(t, m, Request{Op: "status", ID: idB, Tx: res.Tx}, "OK")
			if tc.committed {
				advance("finalize", "cleared", "OK")
				if !res.Committed || res.Step != "" || n.active[tokenB] != legacy.Mapping || len(n.deletes) != 1 {
					t.Fatalf("commit replay changed ownership: %+v", res)
				}
			} else {
				advance("restore", "stopped", tc.want)
				if res.Phase != recovery || res.Committed || len(n.deletes) != 0 || n.active[idB] != (Mapping{}) ||
					n.active[tokenB] != (Mapping{}) || (tc.want == string(conflict) && !tc.bound && n.active[ownerX] != legacy.Mapping) {
					t.Fatalf("unsafe interrupted cleanup: %+v, owners %v", res, n.active)
				}
				if tc.want == string(tupleUnverified) {
					flows = ""
					advance("restore", "stopped", "OK")
					if res.Step != "finalize" || res.Committed {
						t.Fatalf("expected permission to restore legacy: %+v", res)
					}
				}
			}
			if n.bound[legacy.Mapping.ListenPort] != tc.bound {
				t.Fatal("changed the competing listener")
			}
			if n.active[tokenA] != other || m.s.Entries[idA].Mapping != other || n.active[ownerC] != independent {
				t.Fatal("changed an independent relay")
			}
		})
	}
}
