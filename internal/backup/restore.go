package backup

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/astronaut808/awg-forge/internal/config"
	"github.com/astronaut808/awg-forge/internal/storage"
)

func cleanArchivePath(archivePath string) (string, error) {
	archivePath = strings.ReplaceAll(strings.TrimSpace(archivePath), "\\", "/")
	if archivePath == "" || strings.HasPrefix(archivePath, "/") || strings.Contains(archivePath, "\x00") {
		return "", errors.New("invalid archive path")
	}
	for _, part := range strings.Split(archivePath, "/") {
		if part == ".." {
			return "", errors.New("invalid archive path")
		}
	}
	clean := path.Clean(archivePath)
	if clean == "." || strings.HasPrefix(clean, "../") || clean == ".." {
		return "", errors.New("invalid archive path")
	}
	return clean, nil
}

func safeRestorePath(root, archivePath string) (string, error) {
	clean, err := cleanArchivePath(archivePath)
	if err != nil {
		return "", err
	}
	top, _, _ := strings.Cut(clean, "/")
	if top == storage.StateLockFileName || top == storage.StateMutationLockFileName || top == storage.RestorePendingFileName {
		return "", errors.New("backup contains reserved state lock path")
	}
	if top == storage.NodeRecoveryJournalFileName {
		return "", errors.New("backup contains reserved node recovery path")
	}
	if top == "backups" {
		return "", errors.New("backup contains reserved backup history path")
	}
	if top == restoreStagingName || strings.HasPrefix(top, ".restore-tmp-") || strings.HasPrefix(top, ".restore-old-") {
		return "", errors.New("backup contains reserved restore staging path")
	}
	dst := filepath.Join(root, filepath.FromSlash(clean))
	rel, err := filepath.Rel(root, dst)
	if err != nil {
		return "", err
	}
	if rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) || filepath.IsAbs(rel) {
		return "", errors.New("invalid archive path")
	}
	return dst, nil
}

func preRestoreBackupFile(ctx context.Context, cfg config.Config, state config.State, password string) (restoreFile, error) {
	archive, err := createFromState(ctx, cfg, state, password, Options{})
	if err != nil {
		return restoreFile{}, err
	}
	path := "backups/pre-restore-" + time.Now().UTC().Format("20060102-150405.000000000") + ".afbackup"
	return restoreFile{Path: path, Data: archive.Data}, nil
}

func savePreRestoreBackup(root string, file restoreFile) error {
	if !strings.HasPrefix(file.Path, "backups/pre-restore-") || !strings.HasSuffix(file.Path, ".afbackup") {
		return errors.New("invalid pre-restore backup path")
	}
	dir := filepath.Join(root, "backups")
	info, err := os.Lstat(dir)
	if errors.Is(err, os.ErrNotExist) {
		if err := os.Mkdir(dir, 0700); err != nil {
			return err
		}
	} else if err != nil {
		return err
	} else if !info.IsDir() || info.Mode()&os.ModeSymlink != 0 || info.Mode().Perm() != 0700 {
		return errors.New("backup history directory must be private and non-symlinked")
	}
	path := filepath.Join(root, filepath.FromSlash(file.Path))
	out, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	_, writeErr := out.Write(file.Data)
	syncErr := out.Sync()
	closeErr := out.Close()
	if err := errors.Join(writeErr, syncErr, closeErr); err != nil {
		_ = os.Remove(path)
		return err
	}
	stored, err := os.Open(path)
	if err != nil {
		return err
	}
	hash := sha256.New()
	n, readErr := io.Copy(hash, stored)
	closeErr = stored.Close()
	expected := sha256.Sum256(file.Data)
	if err := errors.Join(readErr, closeErr); err != nil {
		return err
	}
	if n != int64(len(file.Data)) || !bytes.Equal(hash.Sum(nil), expected[:]) {
		_ = os.Remove(path)
		return errors.New("written pre-restore backup does not match verified archive")
	}
	return errors.Join(syncDirectory(dir), syncDirectory(root))
}

func loadRestoreTargetState(root string) (config.State, bool, error) {
	state, err := storage.New(root).Load()
	if errors.Is(err, os.ErrNotExist) {
		return config.State{}, false, nil
	}
	if err != nil {
		return config.State{}, false, err
	}
	return state, true, nil
}

func replaceRestoredState(files []restoreFile, state config.State) ([]restoreFile, error) {
	b, err := json.MarshalIndent(state, "", "  ")
	if err != nil {
		return nil, err
	}
	result := append([]restoreFile(nil), files...)
	for i := range result {
		if result[i].Path == "state.json" {
			result[i].Data = b
			return result, nil
		}
	}
	return nil, errors.New("validated backup state.json is missing")
}

const restoreStagingName = ".restore-pending"

func restoreFiles(root string, files []restoreFile) error {
	return restoreFilesWithAudit(root, files, filepath.Join(root, "audit.log"))
}

func restoreFilesWithRename(root string, files []restoreFile, rename func(string, string) error) error {
	return restoreFilesWithOperations(root, files, rename, os.RemoveAll, filepath.Join(root, "audit.log"))
}

func restoreFilesWithAudit(root string, files []restoreFile, auditPath string) error {
	return restoreFilesWithOperations(root, files, os.Rename, os.RemoveAll, auditPath)
}

func restoreFilesWithOperations(root string, files []restoreFile, rename func(string, string) error, removeAll func(string) error, auditPath string) (err error) {
	if err := os.MkdirAll(root, 0700); err != nil {
		return err
	}
	if err := os.Chmod(root, 0700); err != nil {
		return err
	}
	if err := checkRestoreStagingAbsent(root); err != nil {
		return err
	}
	preserved, err := auditRestorePreserveNames(root, auditPath)
	if err != nil {
		return err
	}
	if err := validatePreservedRootCollisions(files, preserved); err != nil {
		return err
	}

	staging := filepath.Join(root, restoreStagingName)
	if err := os.Mkdir(staging, 0700); err != nil {
		return fmt.Errorf("could not create restore staging directory: %w", err)
	}
	retain, committed := false, false
	defer func() {
		if retain {
			return
		}
		if cleanupErr := removeAll(staging); cleanupErr != nil {
			if committed {
				slog.Warn("restore completed but could not remove staging directory", "directory", staging, "error", cleanupErr)
				return
			}
			err = errors.Join(err, cleanupErr)
		}
	}()

	tmp, old := filepath.Join(staging, "new"), filepath.Join(staging, "old")
	for _, dir := range []string{tmp, old} {
		if err := os.Mkdir(dir, 0700); err != nil {
			return err
		}
	}
	for _, file := range files {
		dst, err := safeRestorePath(tmp, file.Path)
		if err != nil {
			return err
		}
		if err := os.MkdirAll(filepath.Dir(dst), 0700); err != nil {
			return err
		}
		if err := os.WriteFile(dst, file.Data, 0600); err != nil {
			return err
		}
	}

	// Keep the current state visible until its atomic replacement. Preserve a
	// recovery copy alongside the moved files if their rollback fails.
	const stateName = "state.json"
	currentState := filepath.Join(root, stateName)
	if err := copyPrivateFileIfExists(currentState, filepath.Join(old, stateName)); err != nil {
		return err
	}
	skip := append([]string{restoreStagingName, storage.StateLockFileName, storage.StateMutationLockFileName, storage.RestorePendingFileName, "backups", stateName}, preserved...)
	movedOld, moveErr := moveRootEntries(root, old, rename, skip)
	rollback := func(cause error, movedNew []string) error {
		if cleanupErr := undoMoves(root, tmp, movedNew, rename); cleanupErr != nil {
			retain = true
			return errors.Join(cause, fmt.Errorf("rollback cleanup failed; previous data retained in %s: %w", old, cleanupErr))
		}
		if rollbackErr := undoMoves(old, root, movedOld, rename); rollbackErr != nil {
			retain = true
			return errors.Join(cause, fmt.Errorf("rollback failed; previous data retained in %s: %w", old, rollbackErr))
		}
		return cause
	}
	if moveErr != nil {
		return rollback(moveErr, nil)
	}
	movedNew, moveErr := moveRootEntries(tmp, root, rename, []string{stateName})
	if moveErr != nil {
		return rollback(moveErr, movedNew)
	}
	if err := rename(filepath.Join(tmp, stateName), currentState); err != nil {
		return rollback(err, movedNew)
	}
	committed = true
	return nil
}

func auditRestorePreserveNames(root, auditPath string) ([]string, error) {
	if auditPath == "" {
		auditPath = filepath.Join(root, "audit.log")
	}
	if !filepath.IsAbs(auditPath) {
		return nil, errors.New("audit log path must be absolute during restore")
	}
	rel, err := filepath.Rel(root, auditPath)
	if err != nil {
		return nil, err
	}
	if rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) || filepath.IsAbs(rel) {
		return nil, nil
	}
	parts := strings.Split(filepath.ToSlash(rel), "/")
	if len(parts) > 1 {
		for _, managed := range []string{"tunnels", "tls", "control", "backups"} {
			if parts[0] == managed {
				return nil, errors.New("audit log path overlaps restored application data")
			}
		}
		current := root
		for _, part := range parts[:len(parts)-1] {
			current = filepath.Join(current, part)
			info, err := os.Lstat(current)
			if errors.Is(err, os.ErrNotExist) {
				return nil, nil
			}
			if err != nil {
				return nil, err
			}
			if !info.IsDir() || info.Mode()&os.ModeSymlink != 0 || info.Mode().Perm() != 0700 {
				return nil, errors.New("audit log directory must be private and non-symlinked")
			}
		}
		if _, err := privateAuditEntries(current, parts[len(parts)-1]); err != nil {
			return nil, err
		}
		return []string{parts[0]}, nil
	}
	return privateAuditEntries(root, parts[0])
}

func privateAuditEntries(dir, base string) ([]string, error) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil, err
	}
	var names []string
	for _, entry := range entries {
		if entry.Name() == base || strings.HasPrefix(entry.Name(), base+".") {
			info, err := entry.Info()
			if err != nil {
				return nil, err
			}
			if !info.Mode().IsRegular() || info.Mode().Perm() != 0600 {
				return nil, errors.New("audit log and rotations must be private regular files")
			}
			names = append(names, entry.Name())
		}
	}
	return names, nil
}

func validatePreservedRootCollisions(files []restoreFile, preserved []string) error {
	keep := map[string]bool{}
	for _, name := range preserved {
		keep[name] = true
	}
	for _, file := range files {
		clean, err := cleanArchivePath(file.Path)
		if err != nil {
			return err
		}
		if keep[strings.SplitN(clean, "/", 2)[0]] {
			return fmt.Errorf("audit log path overlaps restored file %q", clean)
		}
	}
	return nil
}

func copyPrivateFileIfExists(src, dst string) error {
	b, err := os.ReadFile(src)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	return os.WriteFile(dst, b, 0600)
}

func undoMoves(src, dst string, moved []string, rename func(string, string) error) error {
	var rollbackErr error
	for i := len(moved) - 1; i >= 0; i-- {
		name := moved[i]
		target := filepath.Join(dst, name)
		if _, err := os.Lstat(target); !errors.Is(err, os.ErrNotExist) {
			rollbackErr = errors.Join(rollbackErr, fmt.Errorf("could not safely restore %s", target))
		} else if err := rename(filepath.Join(src, name), target); err != nil {
			rollbackErr = errors.Join(rollbackErr, err)
		}
	}
	return rollbackErr
}

func moveRootEntries(src, dst string, rename func(string, string) error, skip []string) ([]string, error) {
	entries, err := os.ReadDir(src)
	if err != nil {
		return nil, err
	}
	moved := make([]string, 0, len(entries))
	for _, entry := range entries {
		name := entry.Name()
		if slices.Contains(skip, name) {
			continue
		}
		if err := rename(filepath.Join(src, name), filepath.Join(dst, name)); err != nil {
			return moved, err
		}
		moved = append(moved, name)
	}
	return moved, nil
}
