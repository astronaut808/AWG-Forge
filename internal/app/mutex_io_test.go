package app

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/astronaut808/awg-forge/internal/audit"
	"github.com/astronaut808/awg-forge/internal/config"
)

func TestClientRuntimeSnapshotDoesNotBlockConcurrentInit(t *testing.T) {
	service := New(testServiceConfig(t))
	state, err := service.Init()
	if err != nil {
		t.Fatal(err)
	}
	state.Tunnels[0].Enabled = true
	if err := service.store.Save(state); err != nil {
		t.Fatal(err)
	}
	original := awgShow
	t.Cleanup(func() { awgShow = original })
	started := make(chan struct{})
	release := make(chan struct{})
	var startedOnce sync.Once
	awgShow = func(string) (runtimeInterface, error) {
		startedOnce.Do(func() { close(started) })
		<-release
		return runtimeInterface{Peers: map[string]runtimePeer{}}, nil
	}
	snapshotDone := make(chan struct{})
	defer func() {
		close(release)
		<-snapshotDone
	}()
	go func() {
		defer close(snapshotDone)
		service.ClientRuntimeSnapshot(config.State{})
	}()
	select {
	case <-started:
	case <-time.After(5 * time.Second):
		t.Fatal("snapshot did not reach awg show")
	}
	initDone := make(chan error, 1)
	go func() {
		_, err := service.Init()
		initDone <- err
	}()
	select {
	case err := <-initDone:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(500 * time.Millisecond):
		t.Fatal("Init blocked behind a slow awg show; the state lock is still held during runtime I/O")
	}
}

func runtimeSnapshotTestState(t *testing.T) (*Service, config.State) {
	t.Helper()
	service := New(testServiceConfig(t))
	state, err := service.Init()
	if err != nil {
		t.Fatal(err)
	}
	state.Tunnels[0].Enabled = true
	state.Tunnels[0].Clients = []config.Client{{
		ID:             "client-1",
		Name:           "client-1",
		PublicKey:      "client-key",
		IPv4Address:    "10.8.0.2",
		Enabled:        true,
		ConfigRevision: state.Tunnels[0].ConfigRevision,
	}}
	if err := service.store.Save(state); err != nil {
		t.Fatal(err)
	}
	original := awgShow
	t.Cleanup(func() { awgShow = original })
	return service, state
}

func runtimeSnapshotTestPeer(string) (runtimeInterface, error) {
	return runtimeInterface{Peers: map[string]runtimePeer{
		"client-key": {LatestHandshake: "1 minute ago"},
	}}, nil
}

func TestClientRuntimeSnapshotConcurrentLastSeenConverges(t *testing.T) {
	service, state := runtimeSnapshotTestState(t)
	awgShow = runtimeSnapshotTestPeer
	var wg sync.WaitGroup
	for i := 0; i < 2; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			service.ClientRuntimeSnapshot(config.State{})
		}()
	}
	wg.Wait()
	final, err := service.store.Load()
	if err != nil {
		t.Fatal(err)
	}
	ti, ok := tunnelIndexByID(final, state.Tunnels[0].ID)
	if !ok {
		t.Fatal("tunnel missing after concurrent snapshots")
	}
	client := final.Tunnels[ti].Clients[0]
	if !client.EverConnected || client.LastSeenAt.IsZero() {
		t.Fatal("concurrent snapshots lost the last seen update")
	}
}

func TestClientRuntimeSnapshotDoesNotWriteAfterReloadError(t *testing.T) {
	for _, missing := range []bool{false, true} {
		name := "unreadable"
		if missing {
			name = "missing"
		}
		t.Run(name, func(t *testing.T) {
			service, state := runtimeSnapshotTestState(t)
			path := service.store.StatePath()
			const invalid = `{"incomplete":`
			awgShow = func(interfaceName string) (runtimeInterface, error) {
				if missing {
					if err := os.Remove(path); err != nil {
						t.Fatal(err)
					}
				} else if err := os.WriteFile(path, []byte(invalid), 0600); err != nil {
					t.Fatal(err)
				}
				return runtimeSnapshotTestPeer(interfaceName)
			}
			_, observed := service.ClientRuntimeSnapshot(state)
			if !observed[state.Tunnels[0].ID]["client-1"].Present {
				t.Fatal("runtime observations should still be returned")
			}
			data, err := os.ReadFile(path)
			if missing {
				if !errors.Is(err, os.ErrNotExist) {
					t.Fatalf("state file recreated after failed reload: %v", err)
				}
			} else if err != nil || string(data) != invalid {
				t.Fatal("state file overwritten after failed reload")
			}
		})
	}
}

func TestClientRuntimeSnapshotDoesNotBackdateConcurrentCommit(t *testing.T) {
	service, state := runtimeSnapshotTestState(t)
	var committedAt time.Time
	awgShow = func(interfaceName string) (runtimeInterface, error) {
		committed, err := service.UpdateServerName("ConcurrentUpdate")
		if err != nil {
			t.Fatal(err)
		}
		committedAt = committed.UpdatedAt
		return runtimeSnapshotTestPeer(interfaceName)
	}
	service.ClientRuntimeSnapshot(state)
	latest, err := service.store.Load()
	if err != nil {
		t.Fatal(err)
	}
	if latest.ServerName != "ConcurrentUpdate" || latest.UpdatedAt.Before(committedAt) {
		t.Fatal("runtime snapshot must preserve the concurrent commit and its timestamp")
	}
	if client := latest.Tunnels[0].Clients[0]; !client.EverConnected || client.LastSeenAt.IsZero() {
		t.Fatal("runtime snapshot did not persist the handshake")
	}
}

func TestClientRuntimeSnapshotPreservesHistoryWithoutStaleStatus(t *testing.T) {
	for _, mode := range []string{"rename", "disable-tunnel", "disable-client"} {
		t.Run(mode, func(t *testing.T) {
			testSnapshotAfterTunnelChange(t, mode)
		})
	}
}

func testSnapshotAfterTunnelChange(t *testing.T, mode string) {
	t.Helper()
	service, state := runtimeSnapshotTestState(t)
	tunnel := state.Tunnels[0]
	settings := TunnelSettingsUpdate{ServerHost: tunnel.ServerHost, Port: tunnel.ListenPort, Enabled: mode != "disable-tunnel"}
	if mode == "rename" {
		settings.Name = "awg-renamed"
	}
	awgShow = func(interfaceName string) (runtimeInterface, error) {
		if mode == "disable-client" {
			if err := service.SetClientEnabled(tunnel.Clients[0].ID, false); err != nil {
				t.Fatal(err)
			}
			return runtimeSnapshotTestPeer(interfaceName)
		}
		_, err := service.UpdateTunnelSettings(tunnel.ID, settings)
		if err != nil {
			t.Fatal(err)
		}
		return runtimeSnapshotTestPeer(interfaceName)
	}
	latest, runtime := service.ClientRuntimeSnapshot(state)
	if latest.Tunnels[0].Enabled != settings.Enabled || (mode == "rename" && latest.Tunnels[0].InterfaceName != settings.Name) {
		t.Fatal("snapshot did not return the latest tunnel settings")
	}
	if mode == "disable-client" && latest.Tunnels[0].Clients[0].Enabled {
		t.Fatal("snapshot did not return the disabled client")
	}
	saved, err := service.State()
	if err != nil {
		t.Fatal(err)
	}
	if client := saved.Tunnels[0].Clients[0]; !client.EverConnected || client.LastSeenAt.IsZero() || len(runtime[tunnel.ID]) != 0 {
		t.Fatal("snapshot must preserve historic handshake and omit stale runtime data")
	}
}

func TestClientRuntimeSnapshotFencesDeleteUntilHandshakeIsRecorded(t *testing.T) {
	service, state := runtimeSnapshotTestState(t)
	tunnel := state.Tunnels[0]
	if _, err := service.CreateTunnel(tunnel.ProtocolProfileID, "awg-review-spare", "10.93.0.0/24", 51829); err != nil {
		t.Fatal(err)
	}
	started, resume := make(chan struct{}), make(chan struct{})
	release := sync.OnceFunc(func() { close(resume) })
	var workers sync.WaitGroup
	defer func() { release(); workers.Wait() }()
	awgShow = func(name string) (runtimeInterface, error) {
		if name != tunnel.InterfaceName {
			return runtimeInterface{}, nil
		}
		close(started)
		<-resume
		return runtimeSnapshotTestPeer(name)
	}
	workers.Go(func() { service.ClientRuntimeSnapshot(state) })
	select {
	case <-started:
	case <-time.After(5 * time.Second):
		t.Fatal("snapshot did not start")
	}
	deleted := make(chan error, 1)
	workers.Go(func() { deleted <- service.DeleteTunnelWithConfirmation(tunnel.ID, "wrong-name") })
	select {
	case err := <-deleted:
		t.Fatalf("delete returned during the poll: %v", err)
	case <-time.After(200 * time.Millisecond):
	}
	release()
	if err := <-deleted; err == nil || !strings.Contains(err.Error(), "confirm deletion") {
		t.Fatalf("delete must require the correct name after the handshake: %v", err)
	}
}

func TestClientRuntimeSnapshotAWGShowHasDeadline(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "awg"), []byte("#!/bin/sh\nexec /bin/sleep 10\n"), 0700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir)
	if _, err := runtimeAWGShow("awg0"); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("awg show returned %v, want deadline exceeded", err)
	}
}

func TestStateLockSerializesRollbackWithAnotherService(t *testing.T) {
	cfg := testServiceConfig(t)
	panel := New(cfg)
	state, err := panel.Init()
	if err != nil {
		t.Fatal(err)
	}
	state.Tunnels[0].Enabled = true
	if err := panel.store.Save(state); err != nil {
		t.Fatal(err)
	}
	cfg.ApplyConfig = true
	cli := New(cfg)
	started, resume := make(chan struct{}), make(chan struct{})
	release := sync.OnceFunc(func() { close(resume) })
	var workers sync.WaitGroup
	defer func() { release(); workers.Wait() }()
	applyErr := errors.New("test apply failure")
	cli.runtimeOps.applyTunnel = func(tunnel config.Tunnel) error {
		if len(tunnel.Clients) == 0 {
			return nil
		}
		close(started)
		<-resume
		return applyErr
	}
	cli.runtimeOps.removeTunnel = func(config.Tunnel) error { return nil }
	added := make(chan error, 1)
	workers.Go(func() { _, err := cli.AddClient("test-client"); added <- err })
	select {
	case <-started:
	case <-time.After(5 * time.Second):
		t.Fatal("client creation did not reach apply")
	}
	updated := make(chan error, 1)
	workers.Go(func() { _, err := panel.UpdateServerName("ConcurrentChange"); updated <- err })
	select {
	case err := <-updated:
		t.Fatalf("state write completed during the other service's apply: %v", err)
	case <-time.After(200 * time.Millisecond):
	}
	release()
	if err := <-added; !errors.Is(err, applyErr) {
		t.Fatalf("client creation error = %v", err)
	}
	if err := <-updated; err != nil {
		t.Fatal(err)
	}
	final, err := panel.State()
	if err != nil {
		t.Fatal(err)
	}
	if final.ServerName != "ConcurrentChange" || len(final.Tunnels[0].Clients) != 0 {
		t.Fatal("rollback must preserve the separate service's successful write")
	}
}

type warpAuditRecorder []audit.Event

func (r *warpAuditRecorder) Log(_ context.Context, event audit.Event) {
	*r = append(*r, event)
}

func warpDeleteTestState(t *testing.T) (*Service, config.State) {
	t.Helper()
	service := New(testServiceConfig(t))
	state, err := service.Init()
	if err != nil {
		t.Fatal(err)
	}
	state.Warp = config.Warp{
		InterfaceName:       "warp0",
		PrivateKey:          "private-key",
		PeerPublicKey:       "peer-key",
		Endpoint:            "162.159.192.1:2408",
		AddressV4:           "172.16.0.2/32",
		DeviceID:            "device-1",
		AccessToken:         "token-1",
		MTU:                 1280,
		PersistentKeepalive: 25,
	}
	if err := service.store.Save(state); err != nil {
		t.Fatal(err)
	}
	original := unregisterWarp
	t.Cleanup(func() { unregisterWarp = original })
	return service, state
}

func TestDeleteWarpConfigFailurePreservesRegistrationForRetry(t *testing.T) {
	service, initial := warpDeleteTestState(t)
	var events warpAuditRecorder
	service.audit = &events
	var calls int
	networkErr := errors.New("network down")
	unregisterWarp = func(_ context.Context, w config.Warp) error {
		calls++
		if w.DeviceID != initial.Warp.DeviceID || w.AccessToken != initial.Warp.AccessToken {
			t.Error("unregister did not use the stored registration")
		}
		if calls == 1 {
			return networkErr
		}
		return nil
	}
	if err := service.DeleteWarpConfig(t.Context()); !errors.Is(err, networkErr) {
		t.Fatalf("delete error = %v, want network error", err)
	}
	afterFailure, err := service.store.Load()
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(afterFailure.Warp, initial.Warp) || len(events) != 1 || events[0].Event != "warp.unregister.failed" {
		t.Fatal("failed unregister changed the local config or was reported as a successful delete")
	}
	if err := service.DeleteWarpConfig(t.Context()); err != nil {
		t.Fatalf("retry delete: %v", err)
	}
	if calls != 2 || len(events) != 2 || events[1].Event != "warp.deleted" || events[1].Fields["unregistered"] != true {
		t.Fatal("successful retry did not record the completed unregister")
	}
	after, err := service.store.Load()
	if err != nil {
		t.Fatal(err)
	}
	if after.Warp.Registered() || after.Warp.DeviceID != "" {
		t.Fatal("WARP config was not reset")
	}
}

func TestDeleteWarpConfigAllowsConcurrentUnrelatedCommit(t *testing.T) {
	service, _ := warpDeleteTestState(t)
	unregisterWarp = func(context.Context, config.Warp) error {
		changed := make(chan error, 1)
		go func() {
			_, err := service.UpdateServerName("ConcurrentUpdate")
			changed <- err
		}()
		select {
		case err := <-changed:
			return err
		case <-time.After(2 * time.Second):
			return errors.New("server name update blocked during unregister")
		}
	}
	if err := service.DeleteWarpConfig(t.Context()); err != nil {
		t.Fatal(err)
	}
	final, err := service.store.Load()
	if err != nil {
		t.Fatal(err)
	}
	if final.ServerName != "ConcurrentUpdate" || final.Warp.Configured() {
		t.Fatal("delete must clear WARP while preserving concurrent unrelated changes")
	}
}

func TestDeleteWarpConfigFencesConcurrentEgressChange(t *testing.T) {
	service, initial := warpDeleteTestState(t)
	started := make(chan struct{})
	release := make(chan struct{})
	finish := sync.OnceFunc(func() { close(release) })
	var running sync.WaitGroup
	defer func() {
		finish()
		running.Wait()
	}()
	unregisterWarp = func(context.Context, config.Warp) error {
		close(started)
		<-release
		return nil
	}
	deleted := make(chan error, 1)
	running.Go(func() { deleted <- service.DeleteWarpConfig(t.Context()) })
	select {
	case <-started:
	case <-time.After(5 * time.Second):
		t.Fatal("delete did not reach WARP unregister")
	}
	updated := make(chan error, 1)
	running.Go(func() {
		// Exercise the final mutation, after its automatic registration preflight.
		tunnel := initial.Tunnels[0]
		_, err := New(service.cfg).updateTunnelSettings(tunnel.ID, TunnelSettingsUpdate{
			EgressMode: config.EgressWarp, ServerHost: tunnel.ServerHost, Port: tunnel.ListenPort, Enabled: tunnel.Enabled,
		})
		updated <- err
	})
	select {
	case err := <-updated:
		t.Fatalf("WARP egress mutation completed before unregister finished: %v", err)
	case <-time.After(200 * time.Millisecond):
	}
	finish()
	if err := <-deleted; err != nil {
		t.Fatal(err)
	}
	if err := <-updated; err == nil || err.Error() != "WARP configuration is required for WARP egress" {
		t.Fatalf("egress mutation after deletion returned %v", err)
	}
	final, err := service.store.Load()
	if err != nil || final.Tunnels[0].EgressMode != config.EgressWAN || final.Warp.Configured() {
		t.Fatal("delete left inconsistent WARP egress state")
	}
}
