package relaymanager

import (
	"bytes"
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

func reopenWriter(t *testing.T, m *manager, image string, staged, offline bool) *manager {
	t.Helper()
	dir := m.store.root.Name()
	m.store.close()
	next, err := openManager(t.Context(), dir, m.hostDir, image, staged, offline)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(next.store.close)
	next.net = m.net
	return next
}

// Model the durable boundary before rename with a complete but unpublished
// draft. Reopening must select only state.json, even when both files are valid.
func TestUnpublishedJournalDoesNotReplaceState(t *testing.T) {
	m, n := newTestManager(t)
	before := m.s
	prepareApply(t, m, "apply", idB, tokenB, "198.51.100.10:51820", 30012)
	draft := m.s
	if err := m.store.write("state.json", before); err != nil {
		t.Fatal(err)
	}
	if err := m.store.write(".state-0123456789abcdef0123456789abcdef", draft); err != nil {
		t.Fatal(err)
	}
	m = reopenWriter(t, m, before.Image, false, false)
	if !reflect.DeepEqual(m.s, before) || len(n.active) != 0 {
		t.Fatal("unpublished journal was treated as durable")
	}
}

func TestCRUDRecoveryAtJournalBoundaries(t *testing.T) {
	for _, tc := range []struct {
		name, op, step                                string
		existing, removed, installed, done, unchanged bool
	}{
		{name: "create prepared", op: "apply"},
		{name: "create before old-owner check", op: "apply", step: "remove-old"},
		{name: "create before activation", op: "apply", step: "install-new"},
		{name: "create after activation", op: "apply", step: "install-new", installed: true},
		{name: "create committed", op: "apply", done: true},
		{name: "update prepared", op: "apply", existing: true},
		{name: "update before removing old", op: "apply", existing: true, step: "remove-old"},
		{name: "update after removing old", op: "apply", existing: true, step: "remove-old", removed: true},
		{name: "update before activation", op: "apply", existing: true, step: "install-new", removed: true},
		{name: "update after activation", op: "apply", existing: true, step: "install-new", removed: true, installed: true},
		{name: "update committed", op: "apply", existing: true, done: true},
		{name: "unchanged mapping", op: "apply", existing: true, step: "install-new", unchanged: true},
		{name: "remove prepared", op: "remove", existing: true},
		{name: "remove before cleanup", op: "remove", existing: true, step: "remove-old"},
		{name: "remove after cleanup", op: "remove", existing: true, step: "remove-old", removed: true},
		{name: "remove committed", op: "remove", existing: true, done: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m, n := newTestManager(t)
			if tc.existing {
				old := prepareApply(t, m, "initial", idB, tokenB, "198.51.100.10:51820", 30012)
				call(t, m, Request{Op: "apply", Tx: old.Tx, ID: idB, PlanHash: old.PlanHash}, "OK")
			}
			req := Request{Op: "prepare", Action: tc.op, Tx: "change", ID: idB}
			if tc.op == "apply" {
				req.Token, req.ListenPort, req.Target = tokenB, 30013, "198.51.100.20:51820"
			}
			if tc.unchanged {
				req.ListenPort, req.Target = 30012, "198.51.100.10:51820"
			}
			plan := call(t, m, req, "OK")
			tx := m.s.Transactions[plan.Tx]
			want, phase := tx.Old, rolledBack
			if tc.done {
				call(t, m, Request{Op: tc.op, Tx: plan.Tx, ID: idB, PlanHash: plan.PlanHash}, "OK")
				want, phase = tx.Next, committed
			} else if tc.step != "" {
				// Stop at the same journal boundary as applyChange, then model
				// whether its kernel operation had already taken effect.
				tx.Phase, tx.Step = applying, tc.step
				if err := m.put(tx); err != nil {
					t.Fatal(err)
				}
				if tc.removed {
					delete(n.active, tokenB)
				}
				if tc.installed {
					n.active[tokenB] = tx.Next.Mapping
				}
			}
			m = reopenWriter(t, m, m.s.Image, false, false)
			m.reconcile(t.Context())
			recoverReq := Request{Op: "recover", ID: idB, Tx: plan.Tx}
			res := call(t, m, recoverReq, "OK")
			m = reopenWriter(t, m, m.s.Image, false, false)
			replay := call(t, m, recoverReq, "OK")
			entry, active := m.s.Entries[idB]
			_, tombstone := m.s.Tombstones[idB]
			mapping, installed := n.active[tokenB]
			if tc.unchanged && len(n.deletes) != 0 {
				t.Fatal("recovery removed an unchanged mapping")
			}
			if res.Phase != phase || res.Committed != tc.done || !reflect.DeepEqual(replay, res) ||
				tombstone != (tc.done && tc.op == "remove") || active != (want != nil) || installed != active ||
				(active && (!reflect.DeepEqual(entry, *want) || mapping != want.Mapping)) {
				t.Fatalf("unexpected recovered result %+v, replay=%+v, entry=%+v, kernel=%+v", res, replay, entry, mapping)
			}
		})
	}
}

func TestUpgradeInterruptedBeforeCommit(t *testing.T) {
	for _, point := range []string{"backup only", "frozen writer", "staged verification failed", "verified before commit"} {
		t.Run(point, func(t *testing.T) {
			m, n := newTestManager(t)
			oldImage, nextImage := m.s.Image, testImage('b')
			a := prepareApply(t, m, "active", idA, tokenA, "198.51.100.10:51820", 30011)
			call(t, m, Request{Op: "apply", ID: idA, Tx: a.Tx, PlanHash: a.PlanHash}, "OK")
			before := m.s
			req := Request{Op: "upgrade-prepare", Tx: "upgrade", Image: nextImage}
			if point == "backup only" {
				if err := m.store.write("upgrade-backup.json", before); err != nil {
					t.Fatal(err)
				}
				m = reopenWriter(t, m, oldImage, false, false)
				if m.frozen() || !reflect.DeepEqual(m.s, before) {
					t.Fatal("backup alone changed the authoritative state")
				}
				return
			}
			freeze := call(t, m, req, "OK")
			data, err := os.ReadFile(filepath.Join(m.store.root.Name(), "upgrade-backup.json"))
			if err != nil {
				t.Fatal(err)
			}
			var backup state
			if err := decodeStrict(bytes.NewReader(data), &backup); err != nil || !reflect.DeepEqual(backup, before) {
				t.Fatal("upgrade backup differs from the pre-freeze state")
			}
			m = reopenWriter(t, m, oldImage, false, false)
			call(t, m, Request{Op: "prepare", Action: "remove", ID: idA, Tx: "blocked"}, "WRITER_FROZEN")
			if point != "frozen writer" {
				m = reopenWriter(t, m, nextImage, true, false)
				req.Op = "upgrade-verify"
				if point == "staged verification failed" {
					n.bound[30011] = true
					call(t, m, req, string(conflict))
					req.Op = "upgrade-commit"
					call(t, m, req, string(conflict))
					delete(n.bound, 30011)
				} else {
					call(t, m, req, "OK")
					req.Op = "upgrade-commit"
					req.ExpectedRevision = new(freeze.Revision - 1)
					call(t, m, req, string(stalePlan))
					req.ExpectedRevision = nil
				}
				if !m.staged || !m.frozen() || m.s.Revision != freeze.Revision || m.s.Image != oldImage {
					t.Fatal("uncommitted candidate published state")
				}
			}
			m = reopenWriter(t, m, "", false, true)
			req.Op = "upgrade-abort"
			abort := call(t, m, req, "OK")
			m = reopenWriter(t, m, oldImage, false, false)
			replay := call(t, m, req, "OK")
			if abort.Phase != rolledBack || !reflect.DeepEqual(abort, replay) || m.frozen() ||
				m.s.Image != oldImage || !reflect.DeepEqual(m.s.Entries, before.Entries) || n.active[tokenA] != before.Entries[idA].Mapping {
				t.Fatalf("upgrade rollback changed the previous configuration: %+v", replay)
			}
		})
	}
}
