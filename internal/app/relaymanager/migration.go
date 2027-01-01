package relaymanager

import (
	"context"
	"strings"
)

func (m *manager) migration(ctx context.Context, req Request) Response {
	tx, exists := m.s.Transactions[req.Tx]
	if m.offline || !exists || tx.ID != req.ID || !strings.HasPrefix(tx.Action, "migrate-") {
		return m.result(string(stalePlan), "ERROR")
	}
	if !tx.pending() {
		return m.transactionResult(tx, "OK")
	}
	if !m.cas(req) || tx.PlanHash != req.PlanHash || tx.Nonce == "" || tx.Nonce != req.Nonce ||
		(req.Step != tx.Step && req.Step != "abort" && req.Step != "restore" && req.Step != "cancel-legacy") {
		return m.transactionResult(tx, string(stalePlan))
	}
	fact := req.Host
	if fact == nil || tx.Legacy == nil || fact.ContainerID != tx.Legacy.ContainerID ||
		fact.BackupHash != tx.Legacy.BackupHash || fact.ComposeHash != tx.Legacy.ComposeHash {
		return m.transactionResult(tx, string(hostUnverified))
	}
	owner := tx.Next
	if owner == nil {
		owner = tx.Old
	}
	err := m.withNetwork(ctx, func() error {
		if err := m.guards(*owner, true); err != nil {
			return err
		}
		if tx.Action == "migrate-to-shared" {
			return m.forward(ctx, &tx, req.Step, fact.State)
		}
		return m.reverse(ctx, &tx, req.Step, fact.State)
	})
	if err != nil {
		nonce, nonceErr := randomHex()
		if nonceErr == nil {
			tx.Nonce = nonce
		}
		return m.transactionFailure(tx, err)
	}
	return m.transactionResult(m.s.Transactions[tx.Tx], "OK")
}

func (m *manager) nextStep(tx *transaction, step string) error {
	tx.Step, tx.Code = step, ""
	nonce, err := randomHex()
	if err != nil {
		return err
	}
	tx.Nonce = nonce
	return m.put(*tx)
}

func (m *manager) forward(ctx context.Context, tx *transaction, step, host string) error {
	old := tx.Legacy.Mapping
	switch step {
	case "snapshot":
		if host != "frozen" {
			return hostUnverified
		}
		if err := m.legacyFiles(tx.ID, tx.Legacy, true); err != nil {
			return err
		}
		if err := m.net.verify(ctx, tx.ID, old); err != nil {
			return err
		}
		if err := m.tokenUnused(ctx, tx.Next.Token, tx.Next.Mapping); err != nil {
			return err
		}
		tx.Phase = applying
		return m.nextStep(tx, "activate")
	case "activate":
		if host != "stopped" || tx.Committed {
			return hostUnverified
		}
		if err := m.legacyFiles(tx.ID, tx.Legacy, true); err != nil {
			return err
		}
		var finish func(string) error
		if tx.Progress == "" {
			var err error
			finish, err = m.net.switchWindow(ctx, tx.ID, old, tx.Next.Mapping)
			if err != nil {
				return err
			}
		}
		if tx.Progress != "install-shared" {
			tx.Progress = "remove-legacy"
			if err := m.put(*tx); err != nil {
				return err
			}
			if err := m.net.remove(ctx, tx.ID, old, func() error { return m.legacyFiles(tx.ID, tx.Legacy, true) }); err != nil {
				return err
			}
			tx.Progress = "install-shared"
			if err := m.put(*tx); err != nil {
				return err
			}
		}
		if err := m.net.install(ctx, tx.Next.Token, tx.Next.Mapping); err != nil {
			return err
		}
		if finish != nil {
			if err := finish(tx.Next.Token); err != nil {
				return err
			}
		}
		nonce, err := randomHex()
		if err != nil {
			return err
		}
		tx.Nonce = nonce
		return m.commit(*tx, "finalize")
	case "finalize":
		if tx.Committed {
			if host != "cleared" {
				return hostUnverified
			}
			if err := m.legacyFiles(tx.ID, tx.Legacy, false); err != nil {
				return err
			}
			if err := m.net.verify(ctx, tx.Next.Token, tx.Next.Mapping); err != nil {
				return err
			}
			tx.Phase = committed
			return m.nextStep(tx, "")
		}
		if tx.Step != "finalize" || tx.Progress != "restore-legacy" {
			return stalePlan
		}
		fallthrough
	case "abort":
		if host != "running" || tx.Committed || (tx.Progress != "" && tx.Progress != "restore-legacy") {
			return hostUnverified
		}
		if err := m.verifyRunningLegacy(ctx, *tx.Next, tx.Legacy); err != nil {
			return err
		}
		tx.Phase = rolledBack
		return m.nextStep(tx, "")
	case "restore":
		if host != "stopped" || tx.Committed || (tx.Step != "activate" && tx.Progress != "restore-legacy") {
			return hostUnverified
		}
		if tx.Progress == "install-shared" {
			if err := m.net.remove(ctx, tx.Next.Token, tx.Next.Mapping); err != nil {
				return err
			}
		}
		// Once the legacy ingress is gone, remove() only observes the old scope.
		// If we lost continuous ownership, it never forces old flows out.
		if tx.Progress != "restore-legacy" {
			if err := m.legacyFiles(tx.ID, tx.Legacy, true); err != nil {
				return err
			}
		}
		if err := m.net.remove(ctx, tx.ID, old); err != nil {
			return err
		}
		tx.Phase, tx.Progress = applying, "restore-legacy"
		return m.nextStep(tx, "finalize")
	default:
		return stalePlan
	}
}

func (m *manager) reverse(ctx context.Context, tx *transaction, step, host string) error {
	switch step {
	case "snapshot":
		if host != "stopped" {
			return hostUnverified
		}
		if err := m.legacyFiles(tx.ID, tx.Legacy, false); err != nil {
			return err
		}
		if tx.Old.Mapping != tx.Legacy.Mapping {
			return stalePlan
		}
		if err := m.net.verify(ctx, tx.Old.Token, tx.Old.Mapping); err != nil {
			return err
		}
		tx.Phase = applying
		return m.nextStep(tx, "activate")
	case "activate", "restore":
		if host != "stopped" || tx.Committed || (step == "restore" && tx.Step != "restore") {
			return hostUnverified
		}
		if err := m.legacyFiles(tx.ID, tx.Legacy, false); err != nil {
			return err
		}
		tx.Progress = "remove-shared"
		if err := m.put(*tx); err != nil {
			return err
		}
		if err := m.net.remove(ctx, tx.Old.Token, tx.Old.Mapping); err != nil {
			return err
		}
		tx.Phase = applying
		if step == "activate" {
			return m.nextStep(tx, "restore")
		}
		return m.nextStep(tx, "finalize")
	case "finalize":
		if host != "running" || tx.Progress != "remove-shared" {
			return hostUnverified
		}
		if err := m.verifyRunningLegacy(ctx, *tx.Old, tx.Legacy); err != nil {
			return err
		}
		active, err := m.net.rules(ctx, tx.Old.Token, tx.Old.Mapping)
		if err != nil {
			return err
		}
		if active != [4]bool{} {
			return foreignOwner
		}
		return m.commit(*tx, "")
	case "cancel-legacy":
		if host != "stopped" || tx.Step != "finalize" || tx.Progress != "remove-shared" {
			return hostUnverified
		}
		// Compensation is authorized only for the original backup tuple.
		// A newly resolved address requires explicit recovery, not a purge.
		proof := func() error { return m.checkLegacyFiles(tx.ID, tx.Legacy, true, true) }
		if err := proof(); err != nil {
			return err
		}
		if err := m.net.remove(ctx, tx.ID, tx.Legacy.Mapping, proof); err != nil {
			return err
		}
		tx.Phase = applying
		return m.nextStep(tx, "abort")
	case "abort":
		if host != "stopped" && host != "cleared" {
			return hostUnverified
		}
		if err := m.legacyFiles(tx.ID, tx.Legacy, false); err != nil {
			return err
		}
		if err := m.net.install(ctx, tx.Old.Token, tx.Old.Mapping); err != nil {
			return err
		}
		tx.Phase = rolledBack
		return m.nextStep(tx, "")
	default:
		return stalePlan
	}
}

// The running legacy writer can resolve a new address during its first start.
// Verify its active mapping against the unchanged Compose intent under net lock.
func (m *manager) verifyRunningLegacy(ctx context.Context, e Entry, backup *Legacy) error {
	if e.Legacy == nil || *e.Legacy != *backup {
		return stalePlan
	}
	current, err := m.resumedLegacy(e)
	if err != nil {
		return err
	}
	route, err := m.net.route(ctx, current.TargetIP, current.ListenPort, current.TargetPort)
	if err != nil {
		return err
	}
	current.Interface = route.Interface
	if current != route {
		return routeInvalid
	}
	return m.net.verify(ctx, e.ID, current)
}
