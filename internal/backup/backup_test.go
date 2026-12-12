package backup

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/astronaut808/awg-forge/internal/app"
	"github.com/astronaut808/awg-forge/internal/config"
	"github.com/astronaut808/awg-forge/internal/webtls"
)

const testPassword = "correct horse battery staple"

func TestVerifyRejectsInvalidNonce(t *testing.T) {
	valid, err := encrypt(nil, testPassword, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	var envelope encryptedArchive
	if err := json.Unmarshal(valid, &envelope); err != nil {
		t.Fatal(err)
	}
	envelope.Nonce = ""
	damaged, err := json.Marshal(envelope)
	if err != nil {
		t.Fatal(err)
	}
	_, err = Verify(t.Context(), config.Config{}, testPassword, writeTempArchive(t, damaged))
	if err == nil || !strings.Contains(err.Error(), "nonce length") {
		t.Fatalf("verify returned %v, want malformed nonce error", err)
	}
}

func TestValidateStateSanityRejectsInvalidServerNames(t *testing.T) {
	for _, tc := range []struct {
		name  string
		state config.State
	}{
		{name: "server name", state: config.State{ServerName: "invalid-name"}},
		{name: "environment marker", state: config.State{ServerNameEnv: "invalid-name"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if err := validateStateSanity(tc.state); err == nil || !strings.Contains(err.Error(), "backup server name is invalid") {
				t.Fatalf("validateStateSanity() error = %v", err)
			}
		})
	}
}

func TestValidateStateSanityRejectsInvalidWarpParams(t *testing.T) {
	state := config.State{Warp: config.Warp{
		PrivateKey:     "backup-private-key",
		PeerPublicKey:  "backup-peer-key",
		Endpoint:       "warp.example:2408",
		AddressV4:      "172.16.0.2",
		ProtocolParams: config.ProtocolParams{"I3": "<rd -1>"},
	}}
	if err := validateStateSanity(state); err == nil || !strings.Contains(err.Error(), "I3") {
		t.Fatalf("expected WARP I3 validation error, got %v", err)
	}
}

func TestBackupRestoreRoundTripEncrypted(t *testing.T) {
	cfg := testConfig(t)
	svc := app.New(cfg)
	client, err := svc.AddClient("phone")
	if err != nil {
		t.Fatal(err)
	}
	archive, err := Create(context.Background(), cfg, svc, testPassword, Options{})
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(archive.Data), client.PrivateKey) || strings.Contains(string(archive.Data), client.PresharedKey) {
		t.Fatal("encrypted archive contains plaintext client secrets")
	}
	restoreCfg := cfg
	restoreCfg.ConfigDir = t.TempDir()
	if err := Restore(context.Background(), restoreCfg, testPassword, writeTempArchive(t, archive.Data)); err != nil {
		t.Fatal(err)
	}
	restored, err := os.ReadFile(filepath.Join(restoreCfg.ConfigDir, "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(restored), client.PrivateKey) {
		t.Fatal("restore did not preserve client private key")
	}
	assertMode(t, restoreCfg.ConfigDir, 0700)
	assertMode(t, filepath.Join(restoreCfg.ConfigDir, "state.json"), 0600)
}

func TestRestoreKeepsQuotaBlockedClientDisabled(t *testing.T) {
	cfg := testConfig(t)
	svc := app.New(cfg)
	client, err := svc.AddClient("quota-blocked")
	if err != nil {
		t.Fatal(err)
	}
	if blocked, err := svc.DisableClientForTrafficLimit(client.ID, 10, 10, "lifetime"); err != nil || !blocked {
		t.Fatalf("disable for quota = %t, %v", blocked, err)
	}
	archive, err := Create(context.Background(), cfg, svc, testPassword, Options{})
	if err != nil {
		t.Fatal(err)
	}
	restoreCfg := cfg
	restoreCfg.ConfigDir = t.TempDir()
	if err := Restore(context.Background(), restoreCfg, testPassword, writeTempArchive(t, archive.Data)); err != nil {
		t.Fatal(err)
	}
	state, err := app.New(restoreCfg).State()
	if err != nil {
		t.Fatal(err)
	}
	restored := state.Tunnels[0].Clients[0]
	if restored.ID != client.ID || restored.Enabled || restored.TrafficLimitBlock != config.TrafficLimitManuallyDisabled {
		t.Fatalf("restored enabled = %t, block = %q", restored.Enabled, restored.TrafficLimitBlock)
	}
}

func TestBackupIncludesTLSSettings(t *testing.T) {
	cfg := testConfig(t)
	cfg.Password = "secret"
	cfg.WebUITrustProxyHeaders = true
	cfg.WebUITrustedProxyCIDRs = []netip.Prefix{netip.MustParsePrefix("127.0.0.1/32")}
	svc := app.New(cfg)
	if _, err := svc.Init(); err != nil {
		t.Fatal(err)
	}
	if err := webtls.Save(cfg, webtls.Settings{Mode: webtls.ModeReverseProxy}); err != nil {
		t.Fatal(err)
	}
	archive, err := Create(context.Background(), cfg, svc, testPassword, Options{})
	if err != nil {
		t.Fatal(err)
	}
	plain, err := decrypt(archive.Data, testPassword)
	if err != nil {
		t.Fatal(err)
	}
	reader, err := zip.NewReader(bytes.NewReader(plain), int64(len(plain)))
	if err != nil {
		t.Fatal(err)
	}
	for _, file := range reader.File {
		if file.Name == webtls.SettingsRelativePath {
			restoreCfg := cfg
			restoreCfg.ConfigDir = t.TempDir()
			restoreCfg.Password = "secret"
			restoreCfg.WebUITrustProxyHeaders = true
			restoreCfg.WebUITrustedProxyCIDRs = []netip.Prefix{netip.MustParsePrefix("127.0.0.1/32")}
			if err := Restore(context.Background(), restoreCfg, testPassword, writeTempArchive(t, archive.Data)); err != nil {
				t.Fatal(err)
			}
			runtime, err := webtls.Load(restoreCfg)
			if err != nil {
				t.Fatal(err)
			}
			status := runtime.Status
			if status.Mode != webtls.ModeReverseProxy {
				t.Fatalf("restored TLS mode = %q, want %q", status.Mode, webtls.ModeReverseProxy)
			}
			return
		}
	}
	t.Fatalf("backup does not contain %s", webtls.SettingsRelativePath)
}

func TestBackupRejectsTLSSymlink(t *testing.T) {
	cfg := testConfig(t)
	svc := app.New(cfg)
	if _, err := svc.Init(); err != nil {
		t.Fatal(err)
	}
	secretPath := filepath.Join(t.TempDir(), "unrelated-secret")
	if err := os.WriteFile(secretPath, []byte("must not be backed up"), 0600); err != nil {
		t.Fatal(err)
	}
	tlsDir := filepath.Join(cfg.ConfigDir, "tls")
	if err := os.MkdirAll(tlsDir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(secretPath, filepath.Join(tlsDir, "config.json")); err != nil {
		t.Fatal(err)
	}
	if _, err := Create(context.Background(), cfg, svc, testPassword, Options{}); err == nil {
		t.Fatal("expected backup to reject TLS settings symlink")
	}
}

func TestBackupIncludesACMECacheOnlyInEncryptedArchive(t *testing.T) {
	cfg := testConfig(t)
	svc := app.New(cfg)
	if _, err := svc.Init(); err != nil {
		t.Fatal(err)
	}
	cacheFile := filepath.Join(cfg.ConfigDir, filepath.FromSlash(webtls.ACMECacheRelativePath), "panel.example.com")
	if err := os.MkdirAll(filepath.Dir(cacheFile), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(cacheFile, []byte("private ACME account material"), 0o600); err != nil {
		t.Fatal(err)
	}
	archive, err := Create(context.Background(), cfg, svc, testPassword, Options{})
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Contains(archive.Data, []byte("private ACME account material")) {
		t.Fatal("encrypted backup exposes ACME cache plaintext")
	}
	plain, err := decrypt(archive.Data, testPassword)
	if err != nil {
		t.Fatal(err)
	}
	reader, err := zip.NewReader(bytes.NewReader(plain), int64(len(plain)))
	if err != nil {
		t.Fatal(err)
	}
	want := filepath.ToSlash(filepath.Join(webtls.ACMECacheRelativePath, "panel.example.com"))
	for _, file := range reader.File {
		if file.Name == want {
			return
		}
	}
	t.Fatalf("backup does not contain %s", want)
}

func TestRestoreReplacesMountedDirectoryContents(t *testing.T) {
	cfg := testConfig(t)
	svc := app.New(cfg)
	if _, err := svc.AddClient("phone"); err != nil {
		t.Fatal(err)
	}
	archive, err := Create(context.Background(), cfg, svc, testPassword, Options{})
	if err != nil {
		t.Fatal(err)
	}

	restoreCfg := cfg
	restoreCfg.ConfigDir = t.TempDir()
	if err := os.WriteFile(filepath.Join(restoreCfg.ConfigDir, "stale.txt"), []byte("old"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(restoreCfg.ConfigDir, "stale-dir"), 0700); err != nil {
		t.Fatal(err)
	}

	if err := Restore(context.Background(), restoreCfg, testPassword, writeTempArchive(t, archive.Data)); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(restoreCfg.ConfigDir, "state.json")); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(restoreCfg.ConfigDir, "stale.txt")); !os.IsNotExist(err) {
		t.Fatalf("stale file should be removed, stat err = %v", err)
	}
	if _, err := os.Stat(filepath.Join(restoreCfg.ConfigDir, "stale-dir")); !os.IsNotExist(err) {
		t.Fatalf("stale dir should be removed, stat err = %v", err)
	}
	matches, err := filepath.Glob(filepath.Join(restoreCfg.ConfigDir, ".restore-*"))
	if err != nil {
		t.Fatal(err)
	}
	if len(matches) != 0 {
		t.Fatalf("restore scratch dirs left behind: %v", matches)
	}
}

func TestRestoreSucceedsWhenCommittedCleanupFails(t *testing.T) {
	root := t.TempDir()
	statePath := filepath.Join(root, "state.json")
	if err := os.WriteFile(statePath, []byte("old"), 0600); err != nil {
		t.Fatal(err)
	}
	staging := filepath.Join(root, ".restore-pending")
	removeAll := func(path string) error {
		if path != staging {
			t.Fatalf("unexpected cleanup path %s", path)
		}
		return os.ErrPermission
	}
	files := []restoreFile{{Path: "state.json", Data: []byte("new")}}
	if err := restoreFiles(root, files, os.Rename, removeAll); err != nil {
		t.Fatalf("committed restore returned a cleanup error: %v", err)
	}
	for path, want := range map[string]string{
		statePath: "new",
		filepath.Join(staging, "old", "state.json"): "old",
	} {
		data, err := os.ReadFile(path)
		if err != nil || string(data) != want {
			t.Fatalf("read %s: got %q, want %q, error %v", path, data, want, err)
		}
	}
}

func TestRestoreRollsBackPartialStaging(t *testing.T) {
	injected := errors.New("synthetic rename failure")
	for _, rollbackFails := range []bool{false, true} {
		name := "reversible"
		if rollbackFails {
			name = "preserves recovery copy"
		}
		t.Run(name, func(t *testing.T) {
			root := t.TempDir()
			for _, name := range []string{"first", "state.json"} {
				if err := os.WriteFile(filepath.Join(root, name), []byte("old "+name), 0600); err != nil {
					t.Fatal(err)
				}
			}
			staging := filepath.Join(root, ".restore-pending")
			old := filepath.Join(staging, "old")
			rename := func(src, dst string) error {
				if src == filepath.Join(root, "state.json") || (rollbackFails && src == filepath.Join(old, "first")) {
					return injected
				}
				return os.Rename(src, dst)
			}
			files := []restoreFile{{Path: "state.json", Data: []byte("synthetic new state")}}
			if err := restoreFiles(root, files, rename, os.RemoveAll); !errors.Is(err, injected) {
				t.Fatalf("expected staged rename failure, got %v", err)
			}
			first := filepath.Join(root, "first")
			if rollbackFails {
				first = filepath.Join(old, "first")
				assertMode(t, staging, 0700)
				assertMode(t, old, 0700)
				if err := restoreFiles(root, files, os.Rename, os.RemoveAll); err == nil {
					t.Fatal("retry overwrote incomplete recovery")
				}
			} else if _, err := os.Stat(staging); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("rollback did not clean staging: %v", err)
			}
			for _, path := range []string{first, filepath.Join(root, "state.json")} {
				data, err := os.ReadFile(path)
				if err != nil || string(data) != "old "+filepath.Base(path) {
					t.Fatalf("previous contents were lost from %s: %v", path, err)
				}
				assertMode(t, path, 0600)
			}
			assertMode(t, root, 0700)
		})
	}
}

func TestRestoreRollsBackPartialInstall(t *testing.T) {
	for _, cleanupFails := range []bool{false, true} {
		t.Run(fmt.Sprintf("cleanup-failure-%t", cleanupFails), func(t *testing.T) {
			root := t.TempDir()
			for _, name := range []string{"a.old", "state.json"} {
				if err := os.WriteFile(filepath.Join(root, name), []byte("previous "+name), 0600); err != nil {
					t.Fatal(err)
				}
			}
			injected := errors.New("synthetic install failure")
			staging := filepath.Join(root, ".restore-pending")
			rename := func(src, dst string) error {
				if src == filepath.Join(staging, "new", "state.json") ||
					(cleanupFails && src == filepath.Join(root, "a.new")) {
					return injected
				}
				return os.Rename(src, dst)
			}
			files := []restoreFile{
				{Path: "a.new", Data: []byte("replacement")},
				{Path: "state.json", Data: []byte("replacement state")},
			}
			if err := restoreFiles(root, files, rename, os.RemoveAll); !errors.Is(err, injected) {
				t.Fatalf("expected install failure, got %v", err)
			}
			previous := root
			if cleanupFails {
				previous = filepath.Join(staging, "old")
				if err := restoreFiles(root, files, os.Rename, os.RemoveAll); err == nil {
					t.Fatal("retry overwrote retained previous state")
				}
			} else {
				for _, name := range []string{".restore-pending", "a.new"} {
					if _, err := os.Stat(filepath.Join(root, name)); !errors.Is(err, os.ErrNotExist) {
						t.Fatalf("unexpected file after rollback: %s", name)
					}
				}
			}
			for _, name := range []string{"a.old", "state.json"} {
				path := filepath.Join(previous, name)
				data, err := os.ReadFile(path)
				if err != nil || string(data) != "previous "+name {
					t.Fatalf("previous contents lost for %s: %v", name, err)
				}
				assertMode(t, path, 0600)
			}
		})
	}
}

func TestRestoreRejectsWrongPassword(t *testing.T) {
	cfg := testConfig(t)
	svc := app.New(cfg)
	if _, err := svc.AddClient("phone"); err != nil {
		t.Fatal(err)
	}
	archive, err := Create(context.Background(), cfg, svc, testPassword, Options{})
	if err != nil {
		t.Fatal(err)
	}
	restoreCfg := cfg
	restoreCfg.ConfigDir = t.TempDir()
	err = Restore(context.Background(), restoreCfg, "wrong password", writeTempArchive(t, archive.Data))
	if err == nil || !strings.Contains(err.Error(), "decrypt failed") {
		t.Fatalf("restore error = %v, want decrypt failed", err)
	}
}

func TestVerifyReturnsReportWithoutWritingFiles(t *testing.T) {
	cfg := testConfig(t)
	svc := app.New(cfg)
	if _, err := svc.AddClient("phone"); err != nil {
		t.Fatal(err)
	}
	archive, err := Create(context.Background(), cfg, svc, testPassword, Options{})
	if err != nil {
		t.Fatal(err)
	}
	verifyCfg := cfg
	verifyCfg.ConfigDir = t.TempDir()
	report, err := Verify(context.Background(), verifyCfg, testPassword, writeTempArchive(t, archive.Data))
	if err != nil {
		t.Fatal(err)
	}
	if report.Format != formatVersion {
		t.Fatalf("format = %q, want %q", report.Format, formatVersion)
	}
	if report.SchemaVersion != config.CurrentStateSchemaVersion {
		t.Fatalf("schema = %d, want %d", report.SchemaVersion, config.CurrentStateSchemaVersion)
	}
	if report.ClientCount != 1 {
		t.Fatalf("clients = %d, want 1", report.ClientCount)
	}
	if len(report.Tunnels) != 1 {
		t.Fatalf("tunnels = %d, want 1", len(report.Tunnels))
	}
	if report.Tunnels[0].Name != "awg0" || report.Tunnels[0].Clients != 1 {
		t.Fatalf("tunnel report = %+v", report.Tunnels[0])
	}
	if _, err := os.Stat(filepath.Join(verifyCfg.ConfigDir, "state.json")); !os.IsNotExist(err) {
		t.Fatalf("verify wrote state.json or stat failed unexpectedly: %v", err)
	}
}

func TestVerifyRejectsWrongPassword(t *testing.T) {
	cfg := testConfig(t)
	svc := app.New(cfg)
	if _, err := svc.AddClient("phone"); err != nil {
		t.Fatal(err)
	}
	archive, err := Create(context.Background(), cfg, svc, testPassword, Options{})
	if err != nil {
		t.Fatal(err)
	}
	_, err = Verify(context.Background(), cfg, "wrong password", writeTempArchive(t, archive.Data))
	if err == nil || !strings.Contains(err.Error(), "decrypt failed") {
		t.Fatalf("verify error = %v, want decrypt failed", err)
	}
}

func TestVerifyRejectsDuplicatedTunnelPorts(t *testing.T) {
	cfg := testConfig(t)
	svc := app.New(cfg)
	if _, err := svc.AddClient("phone"); err != nil {
		t.Fatal(err)
	}
	archive, err := Create(context.Background(), cfg, svc, testPassword, Options{})
	if err != nil {
		t.Fatal(err)
	}
	plain, err := decrypt(archive.Data, testPassword)
	if err != nil {
		t.Fatal(err)
	}
	var mutatedStateJSON []byte
	mutated := mutatePlainZip(t, plain, func(name string, b []byte) []byte {
		switch name {
		case "state.json":
			var state config.State
			if err := json.Unmarshal(b, &state); err != nil {
				t.Fatal(err)
			}
			clone := state.Tunnels[0]
			clone.ID = "duplicate-port"
			clone.Name = "awg-copy"
			clone.InterfaceName = "awg-copy"
			clone.IPv4Subnet = "10.9.0.0/24"
			state.Tunnels = append(state.Tunnels, clone)
			out, err := json.Marshal(state)
			if err != nil {
				t.Fatal(err)
			}
			mutatedStateJSON = out
			return out
		case "metadata.json":
			var metadata Metadata
			if err := json.Unmarshal(b, &metadata); err != nil {
				t.Fatal(err)
			}
			for i := range metadata.Files {
				if metadata.Files[i].Path == "state.json" {
					metadata.Files[i] = testFileMeta("state.json", mutatedStateJSON)
				}
			}
			return mustJSON(t, metadata)
		default:
			return b
		}
	})
	encrypted, err := encrypt(mutated, testPassword, time.Now().UTC())
	if err != nil {
		t.Fatal(err)
	}
	_, err = Verify(context.Background(), cfg, testPassword, writeTempArchive(t, encrypted))
	if err == nil || !strings.Contains(err.Error(), "listen port 51820 is duplicated") {
		t.Fatalf("verify error = %v, want duplicate listen port", err)
	}
}

func TestRestoreKeepsEncryptedPreRestoreBackup(t *testing.T) {
	cfg := testConfig(t)
	svc := app.New(cfg)
	if _, err := svc.AddClient("old"); err != nil {
		t.Fatal(err)
	}
	sourceCfg := testConfig(t)
	sourceSvc := app.New(sourceCfg)
	if _, err := sourceSvc.AddClient("new"); err != nil {
		t.Fatal(err)
	}
	archive, err := Create(context.Background(), sourceCfg, sourceSvc, testPassword, Options{})
	if err != nil {
		t.Fatal(err)
	}
	if err := Restore(context.Background(), cfg, testPassword, writeTempArchive(t, archive.Data)); err != nil {
		t.Fatal(err)
	}
	matches, err := filepath.Glob(filepath.Join(cfg.ConfigDir, "backups", "pre-restore-*.afbackup"))
	if err != nil {
		t.Fatal(err)
	}
	if len(matches) != 1 {
		t.Fatalf("pre-restore backups = %d, want 1", len(matches))
	}
	assertMode(t, matches[0], 0600)
}

func TestRestoreRejectsNewerSchema(t *testing.T) {
	cfg := testConfig(t)
	svc := app.New(cfg)
	if _, err := svc.AddClient("phone"); err != nil {
		t.Fatal(err)
	}
	archive, err := Create(context.Background(), cfg, svc, testPassword, Options{})
	if err != nil {
		t.Fatal(err)
	}
	plain, err := decrypt(archive.Data, testPassword)
	if err != nil {
		t.Fatal(err)
	}
	mutated := mutatePlainZip(t, plain, func(name string, b []byte) []byte {
		if name != "metadata.json" {
			return b
		}
		var raw map[string]any
		if err := json.Unmarshal(b, &raw); err != nil {
			t.Fatal(err)
		}
		raw["schema_version"] = float64(config.CurrentStateSchemaVersion + 1)
		out, err := json.Marshal(raw)
		if err != nil {
			t.Fatal(err)
		}
		return out
	})
	encrypted, err := encrypt(mutated, testPassword, time.Now().UTC())
	if err != nil {
		t.Fatal(err)
	}
	restoreCfg := cfg
	restoreCfg.ConfigDir = t.TempDir()
	err = Restore(context.Background(), restoreCfg, testPassword, writeTempArchive(t, encrypted))
	if err == nil || !strings.Contains(err.Error(), "newer than supported") {
		t.Fatalf("restore error = %v, want newer schema rejection", err)
	}
}

func TestRestoreRejectsMissingMetadata(t *testing.T) {
	var plain bytes.Buffer
	zw := zip.NewWriter(&plain)
	w, err := zw.Create("state.json")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := w.Write([]byte(`{"schema_version":2}`)); err != nil {
		t.Fatal(err)
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	encrypted, err := encrypt(plain.Bytes(), testPassword, time.Now().UTC())
	if err != nil {
		t.Fatal(err)
	}
	cfg := testConfig(t)
	err = Restore(context.Background(), cfg, testPassword, writeTempArchive(t, encrypted))
	if err == nil || !strings.Contains(err.Error(), "metadata.json is missing") {
		t.Fatalf("restore error = %v, want missing metadata", err)
	}
}

func TestDecryptRejectsUnexpectedKDFParameters(t *testing.T) {
	archive := encryptedTestZip(t,
		testZipEntry{name: "metadata.json", data: mustJSON(t, testMetadata(nil))},
		testZipEntry{name: "state.json", data: []byte(`{"schema_version":2}`)},
	)
	var env encryptedArchive
	if err := json.Unmarshal(archive, &env); err != nil {
		t.Fatal(err)
	}
	env.KDF.MemoryKiB = 1024 * 1024
	mutated, err := json.Marshal(env)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := decrypt(mutated, testPassword); err == nil || !strings.Contains(err.Error(), "unsupported backup kdf") {
		t.Fatalf("decrypt error = %v, want unsupported backup kdf", err)
	}
}

func TestVerifyRejectsOversizedBackupFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "too-large.afbackup")
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := f.Truncate(maxEncryptedBackupBytes + 1); err != nil {
		_ = f.Close()
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
	cfg := testConfig(t)
	_, err = Verify(context.Background(), cfg, testPassword, path)
	if err == nil || !strings.Contains(err.Error(), "backup file is too large") {
		t.Fatalf("verify error = %v, want backup file is too large", err)
	}
}

func TestRestoreRejectsFilesNotListedInMetadata(t *testing.T) {
	stateJSON := `{"schema_version":2}`
	metadata := testMetadata([]FileMeta{testFileMeta("state.json", []byte(stateJSON))})
	archive := encryptedTestZip(t,
		testZipEntry{name: "metadata.json", data: mustJSON(t, metadata)},
		testZipEntry{name: "state.json", data: []byte(stateJSON)},
		testZipEntry{name: "tunnels/awg0/server.conf", data: []byte("unexpected")},
	)
	cfg := testConfig(t)
	err := Restore(context.Background(), cfg, testPassword, writeTempArchive(t, archive))
	if err == nil || !strings.Contains(err.Error(), "not listed in metadata") {
		t.Fatalf("restore error = %v, want unlisted file rejection", err)
	}
}

func TestRestoreRejectsDuplicateArchiveFiles(t *testing.T) {
	stateJSON := `{"schema_version":2}`
	metadata := testMetadata([]FileMeta{testFileMeta("state.json", []byte(stateJSON))})
	archive := encryptedTestZip(t,
		testZipEntry{name: "metadata.json", data: mustJSON(t, metadata)},
		testZipEntry{name: "state.json", data: []byte(stateJSON)},
		testZipEntry{name: "state.json", data: []byte(stateJSON)},
	)
	cfg := testConfig(t)
	err := Restore(context.Background(), cfg, testPassword, writeTempArchive(t, archive))
	if err == nil || !strings.Contains(err.Error(), "state.json is duplicated") {
		t.Fatalf("restore error = %v, want duplicate file rejection", err)
	}
}

func TestRestoreRejectsDuplicateMetadataFiles(t *testing.T) {
	stateJSON := `{"schema_version":2}`
	meta := testFileMeta("state.json", []byte(stateJSON))
	metadata := testMetadata([]FileMeta{meta, meta})
	archive := encryptedTestZip(t,
		testZipEntry{name: "metadata.json", data: mustJSON(t, metadata)},
		testZipEntry{name: "state.json", data: []byte(stateJSON)},
	)
	cfg := testConfig(t)
	err := Restore(context.Background(), cfg, testPassword, writeTempArchive(t, archive))
	if err == nil || !strings.Contains(err.Error(), "metadata file state.json is duplicated") {
		t.Fatalf("restore error = %v, want duplicate metadata rejection", err)
	}
}

func TestRestoreRejectsZipSlipPaths(t *testing.T) {
	for _, name := range []string{"../escape", "tunnels/../../escape", `tunnels\..\escape`} {
		t.Run(name, func(t *testing.T) {
			var plain bytes.Buffer
			zw := zip.NewWriter(&plain)
			for path, content := range map[string]string{
				"metadata.json": `{"format":"awg-forge-backup-v1","schema_version":2,"created_at":"2026-01-01T00:00:00Z","files":[]}`,
				"state.json":    `{"schema_version":2}`,
				name:            "bad",
			} {
				w, err := zw.Create(path)
				if err != nil {
					t.Fatal(err)
				}
				if _, err := w.Write([]byte(content)); err != nil {
					t.Fatal(err)
				}
			}
			if err := zw.Close(); err != nil {
				t.Fatal(err)
			}
			encrypted, err := encrypt(plain.Bytes(), testPassword, time.Now().UTC())
			if err != nil {
				t.Fatal(err)
			}
			cfg := testConfig(t)
			err = Restore(context.Background(), cfg, testPassword, writeTempArchive(t, encrypted))
			if err == nil || !strings.Contains(err.Error(), "invalid archive path") {
				t.Fatalf("restore error = %v, want invalid archive path", err)
			}
		})
	}
}

func TestSafeRestorePathStaysUnderRoot(t *testing.T) {
	root := t.TempDir()
	got, err := safeRestorePath(root, "tunnels/awg0/server.conf")
	if err != nil {
		t.Fatal(err)
	}
	rel, err := filepath.Rel(root, got)
	if err != nil {
		t.Fatal(err)
	}
	if strings.HasPrefix(rel, "..") || filepath.IsAbs(rel) {
		t.Fatalf("restore path escaped root: %s", got)
	}
	if _, err := safeRestorePath(root, "../escape"); err == nil {
		t.Fatal("expected traversal path to be rejected")
	}
}

func TestWriteFileUsesPrivatePermissions(t *testing.T) {
	cfg := testConfig(t)
	svc := app.New(cfg)
	if _, err := svc.AddClient("phone"); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "backup.afbackup")
	if _, err := WriteFile(context.Background(), cfg, svc, testPassword, path); err != nil {
		t.Fatal(err)
	}
	assertMode(t, path, 0600)
}

func writeTempArchive(t *testing.T, data []byte) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "backup.afbackup")
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
	return path
}

type testZipEntry struct {
	name string
	data []byte
}

func encryptedTestZip(t *testing.T, entries ...testZipEntry) []byte {
	t.Helper()
	var plain bytes.Buffer
	zw := zip.NewWriter(&plain)
	for _, entry := range entries {
		w, err := zw.Create(entry.name)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := w.Write(entry.data); err != nil {
			t.Fatal(err)
		}
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	encrypted, err := encrypt(plain.Bytes(), testPassword, time.Now().UTC())
	if err != nil {
		t.Fatal(err)
	}
	return encrypted
}

func testMetadata(files []FileMeta) Metadata {
	return Metadata{
		Format:        formatVersion,
		SchemaVersion: config.CurrentStateSchemaVersion,
		CreatedAt:     "2026-01-01T00:00:00Z",
		Files:         files,
	}
}

func testFileMeta(path string, data []byte) FileMeta {
	sum := sha256.Sum256(data)
	return FileMeta{Path: path, Size: int64(len(data)), SHA256: hex.EncodeToString(sum[:])}
}

func mustJSON(t *testing.T, value any) []byte {
	t.Helper()
	data, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	return data
}

func mutatePlainZip(t *testing.T, data []byte, mutate func(string, []byte) []byte) []byte {
	t.Helper()
	reader, err := zip.NewReader(bytes.NewReader(data), int64(len(data)))
	if err != nil {
		t.Fatal(err)
	}
	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	for _, file := range reader.File {
		rc, err := file.Open()
		if err != nil {
			t.Fatal(err)
		}
		b, err := io.ReadAll(rc)
		_ = rc.Close()
		if err != nil {
			t.Fatal(err)
		}
		w, err := zw.Create(file.Name)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := w.Write(mutate(file.Name, b)); err != nil {
			t.Fatal(err)
		}
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func assertMode(t *testing.T, path string, want os.FileMode) {
	t.Helper()
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if got := info.Mode().Perm(); got != want {
		t.Fatalf("%s mode = %o, want %o", path, got, want)
	}
}

func testConfig(t *testing.T) config.Config {
	t.Helper()
	return config.Config{
		ConfigDir:           t.TempDir(),
		TunnelName:          "awg0",
		ServerHost:          "vpn.example.com",
		ListenPort:          51820,
		WebUIHost:           "127.0.0.1",
		WebUIPort:           51821,
		ExternalInterface:   "eth0",
		IPv4Subnet:          "10.8.0.0/24",
		DNS:                 "1.1.1.1",
		AllowedIPs:          "0.0.0.0/0",
		PersistentKeepalive: 0,
		MTU:                 1280,
		ProtocolProfile:     "awg_legacy_1_0",
	}
}
