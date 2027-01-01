package relaymanager

import (
	"context"
	"fmt"
	"maps"
	"slices"
)

func (m *manager) upgrade(ctx context.Context, req Request) Response {
	if req.Tx == "" || !digestValid(req.Image) {
		return m.result(string(invalidRequest), "ERROR")
	}
	current := m.s.Upgrade
	if current != nil && req.Tx == current.Tx && req.Image == current.Image {
		if req.Op == "upgrade-commit" && current.Phase == committed {
			return m.upgradeResult(current, "OK")
		}
		if req.Op == "upgrade-abort" && current.Phase == rolledBack {
			return m.upgradeResult(current, "OK")
		}
		if req.Op == "upgrade-prepare" {
			return m.upgradeResult(current, "OK")
		}
	}
	if !m.cas(req) {
		return m.result(string(stalePlan), "ERROR")
	}
	switch req.Op {
	case "upgrade-prepare":
		if m.staged || m.offline || m.frozen() || !digestValid(m.s.Image) || m.s.Image == req.Image {
			return m.result("UPGRADE_INCOMPATIBLE", "ERROR")
		}
		for _, tx := range m.s.Transactions {
			if tx.pending() {
				return m.transactionResult(tx, recovery)
			}
		}
		if err := m.store.write("upgrade-backup.json", m.s); err != nil {
			return m.result("UPGRADE_BACKUP_FAILED", "ERROR")
		}
		if err := m.change(func(s *state) {
			s.Upgrade = &upgrade{Tx: req.Tx, From: s.Image, Image: req.Image,
				Revision: s.Revision, Phase: prepared}
		}); err != nil {
			return m.result("STORE_UNCERTAIN", recovery)
		}
	case "upgrade-verify", "upgrade-commit":
		if !m.staged || m.offline || !matchingUpgrade(current, req) || m.image != req.Image ||
			m.s.Image != current.From || m.s.Revision != current.Revision {
			return m.result("UPGRADE_INCOMPATIBLE", "ERROR")
		}
		if err := m.verifyUpgrade(ctx); err != nil {
			return m.upgradeResult(current, codeOf(err, "UPGRADE_VERIFICATION_FAILED"))
		}
		if req.Op == "upgrade-verify" {
			return m.upgradeResult(current, "OK")
		}
		if err := m.change(func(s *state) {
			s.PreviousImage = s.Image
			s.Image = req.Image
			u := *current
			u.Phase, u.Revision = committed, s.Revision
			s.Upgrade = &u
		}); err != nil {
			return m.result("STORE_UNCERTAIN", recovery)
		}
		m.staged = false
	case "upgrade-abort":
		if m.staged || !matchingUpgrade(current, req) || (!m.offline && m.image != current.From) {
			return m.result("UPGRADE_INCOMPATIBLE", "ERROR")
		}
		if err := m.change(func(s *state) {
			u := *current
			u.Phase, u.Revision = rolledBack, s.Revision
			s.Upgrade = &u
		}); err != nil {
			return m.result("STORE_UNCERTAIN", recovery)
		}
	default:
		return m.result(string(invalidRequest), "ERROR")
	}
	return m.upgradeResult(m.s.Upgrade, "OK")
}

func matchingUpgrade(u *upgrade, req Request) bool {
	return u != nil && u.Phase == prepared && u.Tx == req.Tx && u.Image == req.Image
}

func (m *manager) upgradeResult(u *upgrade, code string) Response {
	out := m.result(code, u.Phase)
	out.Tx, out.Committed = u.Tx, u.Phase == committed
	return out
}

func (m *manager) verifyUpgrade(ctx context.Context) error {
	return m.withNetwork(ctx, func() error {
		for _, id := range slices.Sorted(maps.Keys(m.s.Entries)) {
			e := m.s.Entries[id]
			if err := m.guards(e, false); err != nil {
				return err
			}
			if err := m.net.verify(ctx, e.Token, e.Mapping); err != nil {
				return fmt.Errorf("verify relay %s: %w", id, err)
			}
		}
		return nil
	})
}
