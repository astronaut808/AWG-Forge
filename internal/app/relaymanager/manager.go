package relaymanager

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"maps"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"time"
)

type manager struct {
	mu      sync.Mutex
	s       state
	store   *stateStore
	net     network
	hostDir string
	image   string
	staged  bool
	offline bool
	failed  bool
	health  map[string]string
	lookup  func(context.Context, string, string) ([]netip.Addr, error)
}

func openManager(ctx context.Context, dir, hostDir, image string, staged, offline bool) (*manager, error) {
	if image != "" && !digestValid(image) {
		return nil, errors.New("invalid relay manager image digest")
	}
	store, err := openStore(ctx, dir)
	if err != nil {
		return nil, err
	}
	snapshot, err := store.load()
	if err != nil {
		store.close()
		return nil, err
	}
	m := &manager{s: snapshot, store: store, net: newNetwork(), hostDir: hostDir,
		image: image, staged: staged, offline: offline, health: map[string]string{},
		lookup: net.DefaultResolver.LookupNetIP}
	for id, entry := range m.s.Entries {
		host, _, err := parseTarget(entry.Target)
		if err == nil && !ipv4(host) {
			m.health[id] = "DNS_UNVERIFIED"
		}
	}
	if offline {
		return m, nil
	}
	if staged {
		u := m.s.Upgrade
		if image != "" && m.s.Image == image {
			m.staged = false
		} else if u == nil || u.Phase != prepared || u.Image != image || u.Revision != m.s.Revision {
			store.close()
			return nil, errors.New("no compatible staged upgrade")
		}
	} else if m.s.Image != "" && m.s.Image != image {
		store.close()
		return nil, errors.New("relay manager image does not match state")
	} else if m.s.Image == "" && image != "" {
		if err := m.change(func(s *state) { s.Image = image }); err != nil {
			store.close()
			return nil, err
		}
	}
	return m, nil
}

func (m *manager) change(update func(*state)) error {
	next := m.s
	next.Entries = maps.Clone(next.Entries)
	next.Tombstones = maps.Clone(next.Tombstones)
	next.Transactions = maps.Clone(next.Transactions)
	next.ReservedTokens = maps.Clone(next.ReservedTokens)
	next.Revision++
	update(&next)
	next.compact()
	if err := next.validate(); err != nil {
		return err
	}
	if err := m.store.write("state.json", next); err != nil {
		// If rename took effect but directory sync failed, a fresh lease holder must
		// sync and re-read durable state before making another network mutation.
		m.failed = true
		return err
	}
	m.s = next
	return nil
}

func (m *manager) result(code, phase string) Response {
	return Response{V: Version, Schema: Version, Code: code, Phase: phase,
		Revision: m.s.Revision, Image: m.s.Image, PreviousImage: m.s.PreviousImage,
		Staged: m.staged, Frozen: m.frozen()}
}

func (m *manager) frozen() bool {
	return m.s.Upgrade != nil && m.s.Upgrade.Phase == prepared
}

func (m *manager) transactionResult(tx transaction, code string) Response {
	out := m.result(code, tx.Phase)
	out.Tx, out.PlanHash, out.Nonce, out.Step = tx.Tx, tx.PlanHash, tx.Nonce, tx.Step
	out.Committed = tx.Committed
	return out
}

func (m *manager) handle(ctx context.Context, req Request) Response {
	m.mu.Lock()
	defer m.mu.Unlock()
	if req.V != Version {
		return m.result("INCOMPATIBLE_VERSION", "ERROR")
	}
	if (req.ID != "" && !validID(req.ID)) || (req.Tx != "" && !validTx(req.Tx)) {
		return m.result(string(invalidRequest), "ERROR")
	}
	if m.failed {
		return m.result("STORE_UNCERTAIN", recovery)
	}
	switch req.Op {
	case "health":
		phase := "READY"
		if m.offline {
			phase = "OFFLINE"
		} else if m.staged || m.frozen() {
			phase = prepared
		}
		return m.result("OK", phase)
	case "list", "status", "diagnose":
		return m.inspect(ctx, req)
	case "upgrade-prepare", "upgrade-verify", "upgrade-commit", "upgrade-abort":
		return m.upgrade(ctx, req)
	}
	if m.staged || m.frozen() {
		return m.result("WRITER_FROZEN", prepared)
	}
	switch req.Op {
	case "prepare":
		return m.prepare(ctx, req)
	case "apply", "remove":
		return m.execute(ctx, req)
	case "recover":
		return m.recover(ctx, req)
	case "migration":
		return m.migration(ctx, req)
	default:
		return m.result(string(invalidRequest), "ERROR")
	}
}

func (m *manager) pending(id string) (transaction, bool) {
	for _, tx := range m.s.Transactions {
		if tx.ID == id && tx.pending() {
			return tx, true
		}
	}
	return transaction{}, false
}

func (m *manager) inspect(ctx context.Context, req Request) Response {
	if req.Tx != "" {
		tx, exists := m.s.Transactions[req.Tx]
		if !exists || (req.ID != "" && req.ID != tx.ID) {
			return m.result("RELAY_UNKNOWN", "ERROR")
		}
		return m.transactionResult(tx, "OK")
	}
	if req.Op == "status" && req.ID == "" {
		phase := "READY"
		if m.offline {
			phase = "OFFLINE"
		} else if m.staged || m.frozen() {
			phase = prepared
		}
		return m.result("OK", phase)
	}
	out := m.result("OK", "READY")
	entries := maps.Clone(m.s.Entries)
	for _, tx := range m.s.Transactions {
		if _, exists := entries[tx.ID]; tx.pending() && !exists {
			entry := tx.Next
			if entry == nil {
				entry = tx.Old
			}
			if entry != nil {
				entries[tx.ID] = *entry
			}
		}
	}
	if req.ID != "" {
		e, found := entries[req.ID]
		if !found {
			if tx, found := m.s.Tombstones[req.ID]; found {
				out.Entry = &EntryView{Entry: tx, Status: "REMOVED", Code: "RELAY_REMOVED"}
				out.Code, out.Phase = out.Entry.Code, out.Entry.Status
				return out
			}
			return m.result("RELAY_UNKNOWN", "ERROR")
		}
		out.Entry = new(EntryView)
		*out.Entry = m.view(ctx, e)
		switch out.Entry.Status {
		case "ERROR", recovery, "OFFLINE":
			out.Phase, out.Code = out.Entry.Status, out.Entry.Code
			if out.Code == "OK" {
				out.Code = "WRITER_UNAVAILABLE"
			}
		}
		if req.Op == "diagnose" {
			out.Advice = diagnostic(out.Entry)
		}
		return out
	}
	if req.Op != "list" {
		return m.result(string(invalidRequest), "ERROR")
	}
	for _, id := range slices.Sorted(maps.Keys(entries)) {
		out.Entries = append(out.Entries, m.view(ctx, entries[id]))
	}
	return out
}

func diagnostic(view *EntryView) string {
	switch view.Status {
	case recovery:
		return "relay recover --id " + view.ID
	case "OFFLINE":
		return "CHECK_MANAGER"
	case "DEGRADED":
		return "CHECK_DNS"
	case "ERROR":
		switch view.Code {
		case string(conflict), string(foreignOwner):
			return "CHECK_UDP_OWNER"
		case string(forwardingOff), string(routeInvalid):
			return "CHECK_IPV4_FORWARDING_AND_ROUTE"
		default:
			return "CHECK_RULES_AND_MANAGER"
		}
	default:
		return "CHECK_EXIT_HANDSHAKE"
	}
}

func (m *manager) view(ctx context.Context, e Entry) EntryView {
	out := EntryView{Entry: e, Status: "ACTIVE", Code: "OK"}
	if tx, pending := m.pending(e.ID); pending {
		out.Status = recovery
		out.Code = tx.Code
		if out.Code == "" {
			out.Code = "TRANSACTION_PENDING"
		}
		return out
	}
	if m.offline {
		out.Status = "OFFLINE"
		return out
	}
	if err := m.withNetwork(ctx, func() error { return m.net.verify(ctx, e.Token, e.Mapping) }); err != nil {
		out.Status, out.Code = "ERROR", codeOf(err, "NETWORK_UNAVAILABLE")
	} else if reason := m.health[e.ID]; reason != "" {
		out.Status, out.Code = "DEGRADED", reason
	}
	return out
}

func (m *manager) withNetwork(ctx context.Context, run func() error) error {
	unlock, err := m.net.lock(ctx)
	if err != nil {
		return err
	}
	defer unlock()
	return run()
}

func (m *manager) cas(req Request) bool {
	return req.ExpectedRevision != nil && *req.ExpectedRevision == m.s.Revision
}

func (m *manager) put(tx transaction) error {
	return m.change(func(s *state) {
		tx.Revision = s.Revision
		s.Transactions[tx.Tx] = tx
	})
}

func (m *manager) transactionFailure(tx transaction, err error) Response {
	tx.Phase, tx.Code = recovery, codeOf(err, "NETWORK_UNAVAILABLE")
	if m.failed || m.put(tx) != nil {
		return m.transactionResult(tx, "STORE_UNCERTAIN")
	}
	return m.transactionResult(tx, tx.Code)
}

func (m *manager) resolve(ctx context.Context, target string, preferred string) ([]string, uint16, error) {
	host, port, err := parseTarget(target)
	if err != nil {
		return nil, 0, err
	}
	if ipv4(host) {
		return []string{host}, port, nil
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	addresses, err := m.lookup(ctx, "ip4", host)
	if err != nil {
		return nil, 0, dnsUnavailable
	}
	candidates := make([]string, 0, len(addresses))
	for _, addr := range addresses {
		if ipv4(addr.String()) {
			candidates = append(candidates, addr.String())
		}
	}
	slices.Sort(candidates)
	candidates = slices.Compact(candidates)
	if i := slices.Index(candidates, preferred); i > 0 {
		copy(candidates[1:i+1], candidates[:i])
		candidates[0] = preferred
	}
	if len(candidates) == 0 {
		return nil, 0, dnsUnavailable
	}
	return candidates, port, nil
}

func (m *manager) chooseRoute(ctx context.Context, candidates []string, listen, port uint16) (Mapping, error) {
	var err error = routeInvalid
	for _, candidate := range candidates {
		var mapping Mapping
		mapping, err = m.net.route(ctx, candidate, listen, port)
		if err == nil {
			return mapping, nil
		}
		if ctx.Err() != nil {
			break
		}
	}
	return Mapping{}, err
}

func planHash(tx transaction) (string, error) {
	payload, err := json.Marshal(tx)
	if err != nil {
		return "", err
	}
	digest := sha256.Sum256(payload)
	return hex.EncodeToString(digest[:]), nil
}

func (m *manager) prepare(ctx context.Context, req Request) Response {
	if req.Tx == "" || req.ID == "" {
		return m.result(string(invalidRequest), "ERROR")
	}
	if prior, exists := m.s.Transactions[req.Tx]; exists {
		if prior.ID != req.ID || prior.Action != req.Action ||
			(req.Legacy != nil && (prior.Legacy == nil || *req.Legacy != *prior.Legacy)) ||
			(prior.Next != nil && (req.Token != prior.Next.Token || req.Target != prior.Next.Target || req.ListenPort != prior.Next.ListenPort)) {
			return m.result(string(stalePlan), "ERROR")
		}
		return m.transactionResult(prior, "OK")
	}
	if !m.cas(req) {
		return m.result(string(stalePlan), "ERROR")
	}
	if tx, busy := m.pending(req.ID); busy {
		return m.transactionResult(tx, recovery)
	}
	tx := transaction{Tx: req.Tx, ID: req.ID, Action: req.Action, Phase: prepared, Revision: m.s.Revision}
	old, installed := m.s.Entries[req.ID]
	tomb, removed := m.s.Tombstones[req.ID]
	if installed {
		tx.Old = &old
	}
	switch req.Action {
	case "remove":
		if removed && !installed {
			err := m.withNetwork(ctx, func() error {
				if err := m.guards(tomb, false); err != nil {
					return err
				}
				return m.net.clean(ctx, tomb.Token, tomb.Mapping)
			})
			if err != nil {
				return m.result(codeOf(err, "NETWORK_UNAVAILABLE"), recovery)
			}
			tx.Phase, tx.Committed = committed, true
			return m.transactionResult(tx, "OK")
		}
		if !installed {
			return m.result("RELAY_UNKNOWN", "ERROR")
		}
	case "migrate-to-legacy":
		if m.offline || !installed || old.Legacy == nil || (req.Legacy != nil && *req.Legacy != *old.Legacy) {
			return m.result("LEGACY_BACKUP_UNVERIFIED", "ERROR")
		}
		tx.Legacy, tx.Step = old.Legacy, "snapshot"
	case "migrate-to-shared", "apply":
		if m.offline {
			return m.result("OFFLINE_OPERATION_FORBIDDEN", "ERROR")
		}
		if !validID(req.Token) || req.Token == req.ID || req.ListenPort == 0 ||
			(installed && old.Token != req.Token) || (removed && tomb.Token != req.Token) {
			return m.result(string(invalidRequest), "ERROR")
		}
		if err := m.reserve(req.ID, req.Token, req.ListenPort); err != nil {
			return m.result(codeOf(err, "PORT_CONFLICT"), "ERROR")
		}
		tx.Next = &Entry{ID: req.ID, Token: req.Token, ListenPort: req.ListenPort, Target: req.Target}
		if installed {
			tx.Next.Legacy = old.Legacy
		}
		allowed := []string{req.Token}
		var candidates []string
		var port uint16
		if req.Action == "migrate-to-shared" {
			if installed || req.Legacy == nil || !req.Legacy.valid() {
				return m.result("LEGACY_BACKUP_UNVERIFIED", "ERROR")
			}
			tx.Legacy, tx.Next.Legacy, tx.Step = req.Legacy, req.Legacy, "snapshot"
			tx.Next.Mapping = req.Legacy.Mapping
			allowed = append(allowed, req.ID)
		} else {
			var err error
			candidates, port, err = m.resolve(ctx, req.Target, old.Mapping.TargetIP)
			if err != nil {
				return m.result(codeOf(err, "DNS_UNAVAILABLE"), "ERROR")
			}
		}
		err := m.withNetwork(ctx, func() error {
			if err := m.legacyReservations(req.ID, req.ListenPort); err != nil {
				return err
			}
			if req.Action == "migrate-to-shared" {
				if err := m.net.verify(ctx, req.ID, tx.Legacy.Mapping); err != nil {
					return err
				}
				return m.tokenUnused(ctx, req.Token, tx.Next.Mapping)
			}
			if err := m.net.available(ctx, req.ListenPort, allowed...); err != nil {
				return err
			}
			mapping, err := m.chooseRoute(ctx, candidates, req.ListenPort, port)
			tx.Next.Mapping = mapping
			if err == nil && !installed {
				err = m.tokenUnused(ctx, req.Token, mapping)
			}
			return err
		})
		if err != nil {
			return m.result(codeOf(err, "NETWORK_UNAVAILABLE"), "ERROR")
		}
		if !tx.Next.valid() {
			return m.result(string(invalidRequest), "ERROR")
		}
	default:
		return m.result(string(invalidRequest), "ERROR")
	}
	if tx.Step != "" {
		nonce, err := randomHex()
		if err != nil {
			return m.result("INTERNAL_ERROR", "ERROR")
		}
		tx.Nonce = nonce
	}
	hash, err := planHash(tx)
	if err != nil {
		return m.result("INTERNAL_ERROR", "ERROR")
	}
	tx.PlanHash = hash
	if err := m.put(tx); err != nil {
		return m.result("STORE_UNCERTAIN", recovery)
	}
	return m.transactionResult(tx, "OK")
}

func (m *manager) tokenUnused(ctx context.Context, token string, mapping Mapping) error {
	found, err := m.net.rules(ctx, token, mapping)
	if err != nil {
		return err
	}
	if found != [4]bool{} {
		return foreignOwner
	}
	return nil
}

func (m *manager) reserve(id, token string, port uint16) error {
	if _, reserved := m.s.ReservedTokens[id]; reserved {
		return foreignOwner
	}
	if owner, reserved := m.s.ReservedTokens[token]; reserved && owner != id {
		return foreignOwner
	}
	check := func(e Entry, active bool) error {
		if e.ID != id && (e.Token == id || e.Token == token || e.ID == token) {
			return foreignOwner
		}
		if e.ID != id && active && e.ListenPort == port {
			return conflict
		}
		return nil
	}
	for _, set := range []map[string]Entry{m.s.Entries, m.s.Tombstones} {
		for _, e := range set {
			_, active := m.s.Entries[e.ID]
			if err := check(e, active); err != nil {
				return err
			}
		}
	}
	for _, tx := range m.s.Transactions {
		for _, e := range []*Entry{tx.Old, tx.Next} {
			if e != nil {
				if err := check(*e, tx.pending()); err != nil {
					return err
				}
			}
		}
	}
	return nil
}

func (m *manager) execute(ctx context.Context, req Request) Response {
	tx, exists := m.s.Transactions[req.Tx]
	if !exists || tx.ID != req.ID || tx.Action != req.Op || tx.PlanHash != req.PlanHash {
		return m.result(string(stalePlan), "ERROR")
	}
	if tx.Committed {
		return m.transactionResult(tx, "OK")
	}
	if tx.Phase != prepared || !m.cas(req) {
		return m.transactionResult(tx, string(stalePlan))
	}
	owner := tx.Next
	if owner == nil {
		owner = tx.Old
	}
	if err := m.guards(*owner, false); err != nil {
		return m.transactionFailure(tx, err)
	}
	out := m.applyChange(ctx, tx)
	if out.Code != "OK" && !m.failed {
		failed := out.Code
		out = m.recover(ctx, req)
		if out.Phase == rolledBack {
			out.Code = failed
		}
	}
	return out
}

func (m *manager) applyChange(ctx context.Context, tx transaction) Response {
	err := m.withNetwork(ctx, func() error {
		owner := tx.Next
		if owner == nil {
			owner = tx.Old
		}
		if err := m.guards(*owner, false); err != nil {
			return err
		}
		if tx.Old != nil && tx.Old.ListenPort != owner.ListenPort {
			if err := m.legacyReservations(tx.ID, tx.Old.ListenPort); err != nil {
				return err
			}
		}
		if tx.Old == nil {
			if err := m.tokenUnused(ctx, tx.Next.Token, tx.Next.Mapping); err != nil {
				return err
			}
		}
		tx.Phase, tx.Step = applying, "remove-old"
		if err := m.put(tx); err != nil {
			return err
		}
		unchanged := tx.Old != nil && tx.Next != nil && tx.Old.Mapping == tx.Next.Mapping
		var finish func(string) error
		if tx.Old != nil && tx.Next != nil && !unchanged {
			var err error
			finish, err = m.net.switchWindow(ctx, tx.Old.Token, tx.Old.Mapping, tx.Next.Mapping)
			if err != nil {
				return err
			}
		}
		if tx.Old != nil && !unchanged {
			if err := m.net.remove(ctx, tx.Old.Token, tx.Old.Mapping); err != nil {
				return err
			}
		}
		if tx.Next != nil {
			tx.Step = "install-new"
			if err := m.put(tx); err != nil {
				return err
			}
			if err := m.net.install(ctx, tx.Next.Token, tx.Next.Mapping); err != nil {
				return err
			}
			if finish != nil {
				if err := finish(tx.Next.Token); err != nil {
					return err
				}
			}
		}
		return m.commit(tx, "")
	})
	if err != nil {
		return m.transactionFailure(tx, err)
	}
	return m.transactionResult(m.s.Transactions[tx.Tx], "OK")
}

func (m *manager) commit(tx transaction, nextStep string) error {
	tx.Phase, tx.Code, tx.Step, tx.Committed = committed, "", nextStep, true
	delete(m.health, tx.ID)
	return m.change(func(s *state) {
		if tx.Next == nil {
			delete(s.Entries, tx.ID)
			s.Tombstones[tx.ID] = *tx.Old
		} else {
			s.Entries[tx.ID] = *tx.Next
			delete(s.Tombstones, tx.ID)
		}
		tx.Revision = s.Revision
		s.Transactions[tx.Tx] = tx
	})
}

func (m *manager) recover(ctx context.Context, req Request) Response {
	tx, found := m.pending(req.ID)
	if !found {
		if prior, exists := m.s.Transactions[req.Tx]; exists && prior.ID == req.ID {
			return m.transactionResult(prior, "OK")
		}
		if _, active := m.s.Entries[req.ID]; active {
			return m.result("OK", "READY")
		}
		if _, removed := m.s.Tombstones[req.ID]; removed {
			return m.result("OK", committed)
		}
		return m.result("RELAY_UNKNOWN", "ERROR")
	}
	if req.Tx != "" && req.Tx != tx.Tx {
		return m.transactionResult(tx, string(stalePlan))
	}
	if strings.HasPrefix(tx.Action, "migrate-") {
		return m.transactionResult(tx, "HOST_ACTION_REQUIRED")
	}
	if tx.Step == "" {
		tx.Phase, tx.Code = rolledBack, ""
		if err := m.put(tx); err != nil {
			return m.result("STORE_UNCERTAIN", recovery)
		}
		return m.transactionResult(tx, "OK")
	}
	owner := tx.Next
	if owner == nil {
		owner = tx.Old
	}
	if err := m.guards(*owner, false); err != nil {
		return m.transactionFailure(tx, err)
	}
	err := m.withNetwork(ctx, func() error {
		if err := m.guards(*owner, false); err != nil {
			return err
		}
		if tx.Old != nil && tx.Old.ListenPort != owner.ListenPort {
			if err := m.legacyReservations(tx.ID, tx.Old.ListenPort); err != nil {
				return err
			}
		}
		if tx.Step == "install-new" && (tx.Old == nil || tx.Old.Mapping != tx.Next.Mapping) {
			if err := m.net.remove(ctx, tx.Next.Token, tx.Next.Mapping); err != nil {
				return err
			}
			tx.Step = "remove-old"
			if err := m.put(tx); err != nil {
				return err
			}
		}
		if tx.Old != nil {
			if err := m.net.install(ctx, tx.Old.Token, tx.Old.Mapping); err != nil {
				return err
			}
		}
		tx.Phase, tx.Code, tx.Step = rolledBack, "", ""
		return m.put(tx)
	})
	if err != nil {
		return m.transactionFailure(tx, err)
	}
	return m.transactionResult(tx, "OK")
}
