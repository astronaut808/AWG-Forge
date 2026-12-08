package app

import (
	"context"
	"errors"
	"sync"
	"testing"
	"time"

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
	close(release)
	<-snapshotDone
}

func TestClientRuntimeSnapshotConcurrentLastSeenConverges(t *testing.T) {
	service := New(testServiceConfig(t))
	state, err := service.Init()
	if err != nil {
		t.Fatal(err)
	}
	state.Tunnels[0].Enabled = true
	state.Tunnels[0].Clients = []config.Client{{
		ID:          "client-1",
		Name:        "client-1",
		PublicKey:   "client-key",
		IPv4Address: "10.8.0.2",
		Enabled:     true,
	}}
	if err := service.store.Save(state); err != nil {
		t.Fatal(err)
	}
	original := awgShow
	t.Cleanup(func() { awgShow = original })
	awgShow = func(string) (runtimeInterface, error) {
		return runtimeInterface{Peers: map[string]runtimePeer{
			"client-key": {LatestHandshake: "1 minute ago"},
		}}, nil
	}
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

func TestDeleteWarpConfigUnregistersOnceBestEffortAfterSave(t *testing.T) {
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
	var calls []config.Warp
	unregisterWarp = func(_ context.Context, w config.Warp) error {
		initDone := make(chan error, 1)
		go func() {
			_, err := service.Init()
			initDone <- err
		}()
		select {
		case err := <-initDone:
			if err != nil {
				t.Errorf("Init during unregister: %v", err)
			}
		case <-time.After(500 * time.Millisecond):
			t.Error("Init blocked during unregister; the state lock is still held")
		}
		calls = append(calls, w)
		return errors.New("network down")
	}
	if err := service.DeleteWarpConfig(context.Background()); err != nil {
		t.Fatalf("unregister failure must be best-effort after the save, got %v", err)
	}
	if len(calls) != 1 {
		t.Fatalf("unregister calls = %d, want 1", len(calls))
	}
	if calls[0].DeviceID != "device-1" || calls[0].AccessToken != "token-1" {
		t.Fatal("unregister received a config other than the one stored at delete time")
	}
	after, err := service.store.Load()
	if err != nil {
		t.Fatal(err)
	}
	if after.Warp.Registered() || after.Warp.DeviceID != "" {
		t.Fatal("WARP config was not reset")
	}
}
