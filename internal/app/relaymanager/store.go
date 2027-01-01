package relaymanager

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"syscall"
	"time"
)

const maxState = 16 << 20

type state struct {
	Schema         int                    `json:"schema"`
	Revision       uint64                 `json:"revision"`
	Image          string                 `json:"image,omitempty"`
	PreviousImage  string                 `json:"previous_image,omitempty"`
	Entries        map[string]Entry       `json:"entries"`
	Tombstones     map[string]Entry       `json:"tombstones"`
	ReservedTokens map[string]string      `json:"reserved_tokens,omitempty"`
	Transactions   map[string]transaction `json:"transactions"`
	Upgrade        *upgrade               `json:"upgrade,omitempty"`
}

type transaction struct {
	Tx        string  `json:"tx"`
	ID        string  `json:"id"`
	Action    string  `json:"action"`
	Phase     string  `json:"phase"`
	PlanHash  string  `json:"plan_hash"`
	Nonce     string  `json:"nonce,omitempty"`
	Step      string  `json:"step,omitempty"`
	Progress  string  `json:"progress,omitempty"`
	Revision  uint64  `json:"revision"`
	Committed bool    `json:"committed"`
	Old       *Entry  `json:"old,omitempty"`
	Next      *Entry  `json:"next,omitempty"`
	Legacy    *Legacy `json:"legacy,omitempty"`
	Code      string  `json:"code,omitempty"`
}

func (tx transaction) pending() bool {
	return tx.Phase != rolledBack && (tx.Phase != committed || tx.Step != "")
}

type upgrade struct {
	Tx       string `json:"tx"`
	From     string `json:"from"`
	Image    string `json:"image"`
	Revision uint64 `json:"revision"`
	Phase    string `json:"phase"`
}

type stateStore struct {
	root *os.Root
	lock *os.File
}

func privateFile(info fs.FileInfo, mode fs.FileMode, dir bool) bool {
	stat, ok := info.Sys().(*syscall.Stat_t)
	return ok && stat.Uid == uint32(os.Geteuid()) && info.IsDir() == dir &&
		info.Mode().Perm() == mode && (dir || (info.Mode().IsRegular() && stat.Nlink == 1))
}

func openStore(ctx context.Context, path string) (*stateStore, error) {
	if !filepath.IsAbs(path) {
		return nil, errors.New("state directory must be absolute")
	}
	clean := filepath.Clean(path)
	info, err := os.Lstat(clean)
	if err != nil {
		return nil, fmt.Errorf("inspect state directory: %w", err)
	}
	realPath, err := filepath.EvalSymlinks(clean)
	if err != nil || !privateFile(info, 0o700, true) {
		return nil, errors.New("unsafe state directory")
	}
	// /var is a platform symlink on macOS, where only offline inspection is supported.
	if realPath != clean && (runtime.GOOS != "darwin" || realPath != "/private"+clean) {
		return nil, errors.New("unsafe state directory path")
	}
	root, err := os.OpenRoot(clean)
	if err != nil {
		return nil, err
	}
	f, err := root.OpenFile(".writer.lock", os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0o600)
	if err != nil {
		_ = root.Close()
		return nil, err
	}
	store := &stateStore{root: root, lock: f}
	info, err = f.Stat()
	if err != nil || !privateFile(info, 0o600, false) {
		store.close()
		return nil, errors.New("unsafe state writer lock")
	}
	if err := flock(ctx, f); err != nil {
		store.close()
		return nil, fmt.Errorf("acquire state writer lease: %w", err)
	}
	if err := syncRoot(root); err != nil {
		store.close()
		return nil, err
	}
	return store, nil
}

func (s *stateStore) close() {
	_ = s.lock.Close()
	_ = s.root.Close()
}

func flock(ctx context.Context, f *os.File) error {
	timer := time.NewTicker(50 * time.Millisecond)
	defer timer.Stop()
	for {
		if err := ctx.Err(); err != nil {
			return err
		}
		err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
		if !errors.Is(err, syscall.EWOULDBLOCK) && !errors.Is(err, syscall.EINTR) {
			return err
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-timer.C:
		}
	}
}

func (s *stateStore) load() (state, error) {
	f, err := s.root.OpenFile("state.json", os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if errors.Is(err, fs.ErrNotExist) {
		return state{Schema: Version, Entries: map[string]Entry{}, Tombstones: map[string]Entry{},
			Transactions: map[string]transaction{}}, nil
	}
	if err != nil {
		return state{}, err
	}
	defer func() { _ = f.Close() }()
	info, err := f.Stat()
	if err != nil || !privateFile(info, 0o600, false) || info.Size() > maxState {
		return state{}, errors.New("unsafe state file")
	}
	var snapshot state
	if err := decodeStrict(f, &snapshot); err != nil {
		return state{}, errors.New("invalid state file")
	}
	return snapshot, snapshot.validate()
}

func (s state) validate() error {
	if s.Schema != Version || s.Entries == nil || s.Tombstones == nil || s.Transactions == nil ||
		(s.Image != "" && !digestValid(s.Image)) || (s.PreviousImage != "" && !digestValid(s.PreviousImage)) {
		return errors.New("incompatible state schema")
	}
	for _, entries := range []map[string]Entry{s.Entries, s.Tombstones} {
		for id, entry := range entries {
			if id != entry.ID || !entry.valid() {
				return errors.New("invalid persisted relay entry")
			}
		}
	}
	for token, id := range s.ReservedTokens {
		if !validID(token) || !validID(id) || token == id {
			return errors.New("invalid reserved relay token")
		}
	}
	for key, tx := range s.Transactions {
		if key != tx.Tx || !validTx(key) || !validID(tx.ID) || !validHash(tx.PlanHash) || !tx.validPhase() ||
			(tx.Old != nil && (tx.Old.ID != tx.ID || !tx.Old.valid())) ||
			(tx.Next != nil && (tx.Next.ID != tx.ID || !tx.Next.valid())) ||
			(tx.Legacy != nil && !tx.Legacy.valid()) {
			return errors.New("invalid persisted transaction")
		}
	}
	if u := s.Upgrade; u != nil && (!validTx(u.Tx) || !digestValid(u.From) || !digestValid(u.Image)) {
		return errors.New("invalid persisted upgrade")
	}
	return nil
}

func (tx transaction) validPhase() bool {
	switch tx.Phase {
	case prepared, applying, committed, rolledBack, recovery:
	default:
		return false
	}
	switch tx.Action {
	case "apply":
		return tx.Next != nil
	case "remove":
		return tx.Old != nil && tx.Next == nil
	case "dns":
		return tx.Old != nil && tx.Next != nil
	case "migrate-to-shared":
		return tx.Old == nil && tx.Next != nil && tx.Legacy != nil && validTx(tx.Nonce)
	case "migrate-to-legacy":
		return tx.Old != nil && tx.Next == nil && tx.Legacy != nil && validTx(tx.Nonce)
	default:
		return false
	}
}

func randomHex() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	return hex.EncodeToString(b[:]), nil
}

func syncRoot(root *os.Root) error {
	d, err := root.Open(".")
	if err != nil {
		return err
	}
	defer func() { _ = d.Close() }()
	return d.Sync()
}

func (s *stateStore) write(name string, value state) error {
	payload, err := json.Marshal(value)
	if err != nil {
		return err
	}
	if len(payload) > maxState {
		return errors.New("relay state exceeds storage limit")
	}
	suffix, err := randomHex()
	if err != nil {
		return err
	}
	temp := ".state-" + suffix
	f, err := s.root.OpenFile(temp, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	defer func() { _ = s.root.Remove(temp) }()
	_, err = f.Write(payload)
	if err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	if err := s.root.Rename(temp, name); err != nil {
		return err
	}
	return syncRoot(s.root)
}

const replayLimit = 64

// Keep the newest terminal result per ID for ownership and DNS generation
// checks. Only the replay tail is evictable, even during another ID's handoff.
func (s *state) compact() {
	if len(s.Transactions) <= replayLimit {
		return
	}
	if s.ReservedTokens == nil {
		s.ReservedTokens = make(map[string]string)
	}
	latest := map[string]uint64{}
	history := make([]transaction, 0, len(s.Transactions))
	for _, tx := range s.Transactions {
		if tx.pending() {
			continue
		}
		latest[tx.ID] = max(latest[tx.ID], tx.Revision)
		history = append(history, tx)
	}
	slices.SortFunc(history, func(a, b transaction) int {
		if a.Revision > b.Revision {
			return -1
		}
		if a.Revision < b.Revision {
			return 1
		}
		return 0
	})
	for _, tx := range history[min(len(history), replayLimit):] {
		if latest[tx.ID] != tx.Revision {
			if tx.Next != nil {
				s.ReservedTokens[tx.Next.Token] = tx.ID
			}
			delete(s.Transactions, tx.Tx)
		}
	}
}
