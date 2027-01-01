package relaymanager

import (
	"context"
	"errors"
	"maps"
	"slices"
	"sync"
	"time"
)

func (m *manager) background(ctx context.Context) {
	m.reconcile(ctx)
	m.refreshDNS(ctx)
	ticker := time.NewTicker(time.Minute)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			m.reconcile(ctx)
			m.refreshDNS(ctx)
		}
	}
}

func (m *manager) availableForBackground() bool {
	return !m.staged && !m.frozen() && !m.offline && !m.failed
}

func (m *manager) reconcile(ctx context.Context) {
	m.mu.Lock()
	ids := slices.Sorted(maps.Keys(m.s.Entries))
	// DNS work is internal to the manager and never hands off ownership.
	dnsTransactions := make([]transaction, 0)
	if m.availableForBackground() {
		for _, tx := range m.s.Transactions {
			if tx.Action == "dns" && tx.pending() {
				dnsTransactions = append(dnsTransactions, tx)
			}
		}
	}
	m.mu.Unlock()
	for _, tx := range dnsTransactions {
		m.handle(ctx, Request{V: Version, Op: "recover", ID: tx.ID, Tx: tx.Tx})
	}
	for _, id := range ids {
		if ctx.Err() != nil {
			return
		}
		m.reconcileEntry(ctx, id)
	}
}

func (m *manager) reconcileEntry(ctx context.Context, id string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if !m.availableForBackground() {
		return
	}
	e, exists := m.s.Entries[id]
	if _, pending := m.pending(id); !exists || pending {
		return
	}
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	err := m.withNetwork(ctx, func() error {
		if err := m.guards(e, false); err != nil {
			return err
		}
		route, err := m.net.route(ctx, e.Mapping.TargetIP, e.ListenPort, e.Mapping.TargetPort)
		if err != nil || route != e.Mapping {
			// A persisted tuple proves only the exact ingress that we had applied.
			// Reconcile must never invent a replacement from a changed route.
			if removeErr := m.net.remove(ctx, e.Token, e.Mapping); removeErr != nil {
				return removeErr
			}
			return routeInvalid
		}
		err = m.net.verify(ctx, e.Token, e.Mapping)
		if errors.Is(err, failure("RULES_MISSING")) {
			return m.net.install(ctx, e.Token, e.Mapping)
		}
		return err
	})
	if err != nil {
		m.health[id] = codeOf(err, "NETWORK_UNAVAILABLE")
	}
}

type dnsJob struct {
	entry    Entry
	revision uint64
}

func (m *manager) dnsJobs() []dnsJob {
	m.mu.Lock()
	defer m.mu.Unlock()
	if !m.availableForBackground() {
		return nil
	}
	var jobs []dnsJob
	for _, id := range slices.Sorted(maps.Keys(m.s.Entries)) {
		e := m.s.Entries[id]
		host, _, err := parseTarget(e.Target)
		if _, pending := m.pending(id); err == nil && !pending && !ipv4(host) {
			jobs = append(jobs, dnsJob{entry: e, revision: m.entryRevision(id)})
		}
	}
	return jobs
}

func (m *manager) entryRevision(id string) uint64 {
	var rev uint64
	for _, tx := range m.s.Transactions {
		if tx.ID == id {
			rev = max(rev, tx.Revision)
		}
	}
	return rev
}

func (m *manager) refreshDNS(ctx context.Context) {
	jobs := m.dnsJobs()
	input := make(chan dnsJob)
	var workers sync.WaitGroup
	for range min(len(jobs), 4) {
		workers.Go(func() {
			for job := range input {
				if ctx.Err() != nil {
					return
				}
				e := job.entry
				addresses, port, err := m.resolve(ctx, e.Target, e.Mapping.TargetIP)
				m.finishDNS(ctx, job, addresses, port, err)
			}
		})
	}
	defer workers.Wait()
	defer close(input)
	for _, job := range jobs {
		select {
		case <-ctx.Done():
			return
		case input <- job:
		}
	}
}

func (m *manager) finishDNS(ctx context.Context, job dnsJob, candidates []string, port uint16, lookupErr error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	e := job.entry
	current, found := m.s.Entries[e.ID]
	if !m.availableForBackground() || !found || current != e || m.entryRevision(e.ID) != job.revision || ctx.Err() != nil {
		return
	}
	if _, pending := m.pending(e.ID); pending {
		return
	}
	if lookupErr != nil {
		m.health[e.ID] = "DNS_UNAVAILABLE"
		return
	}
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	var mapping Mapping
	err := m.withNetwork(ctx, func() error {
		var err error
		mapping, err = m.chooseRoute(ctx, candidates, e.ListenPort, port)
		return err
	})
	if err != nil {
		m.health[e.ID] = codeOf(err, "ROUTE_INVALID")
		return
	}
	if mapping == e.Mapping {
		delete(m.health, e.ID)
		return
	}
	if err := m.guards(e, false); err != nil {
		m.health[e.ID] = codeOf(err, "HOST_UNVERIFIED")
		return
	}
	suffix, err := randomHex()
	if err != nil {
		m.health[e.ID] = "INTERNAL_ERROR"
		return
	}
	next := e
	next.Mapping = mapping
	tx := transaction{Tx: "dns-" + suffix, ID: e.ID, Action: "dns", Phase: prepared,
		Old: &e, Next: &next, Revision: m.s.Revision}
	tx.PlanHash, err = planHash(tx)
	if err != nil || m.put(tx) != nil {
		return
	}
	out := m.applyChange(ctx, tx)
	if out.Code != "OK" && !m.failed {
		m.recover(ctx, Request{ID: e.ID, Tx: tx.Tx})
		m.health[e.ID] = out.Code
	}
}
