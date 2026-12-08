package app

import (
	"context"
	"errors"
	"os/exec"
	"strings"
	"time"

	"github.com/astronaut808/awg-forge/internal/config"
	"github.com/astronaut808/awg-forge/internal/keys"
	"github.com/astronaut808/awg-forge/internal/warp"
)

var registerWarp = warp.Register
var unregisterWarp = warp.Unregister

type WarpSummary struct {
	Configured          bool      `json:"configured"`
	Registered          bool      `json:"registered"`
	InterfaceName       string    `json:"interface_name"`
	ClientID            string    `json:"client_id,omitempty"`
	LicenseSet          bool      `json:"license_set"`
	Endpoint            string    `json:"endpoint,omitempty"`
	AddressV4           string    `json:"address_v4,omitempty"`
	MTU                 int       `json:"mtu,omitempty"`
	PersistentKeepalive int       `json:"persistent_keepalive,omitempty"`
	EnabledTunnelCount  int       `json:"enabled_tunnel_count"`
	LastApplyAt         time.Time `json:"last_apply_at,omitempty"`
	LastApplyError      string    `json:"last_apply_error,omitempty"`
}

type WarpRuntimeStatus struct {
	Up bool `json:"up"`
}

func (s *Service) RegisterWarp(ctx context.Context) (config.Warp, error) {
	privateKey, publicKey, err := keys.PrivateKey()
	if err != nil {
		return config.Warp{}, err
	}
	registered, err := registerWarp(ctx, privateKey, publicKey)
	if err != nil {
		return config.Warp{}, err
	}
	s.mu.Lock()
	previousWarp := config.Warp{}
	unregisterFields := map[string]any(nil)
	defer func() {
		s.mu.Unlock()
		if unregisterFields == nil {
			return
		}
		unregisterCtx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		if err := unregisterWarp(unregisterCtx, previousWarp); err != nil {
			s.log("warn", "warp.unregister.failed", "Previous WARP unregister failed after re-registration", unregisterFields, err)
		}
	}()
	state, err := s.initLocked()
	if err != nil {
		return config.Warp{}, err
	}
	previous, err := cloneState(state)
	if err != nil {
		return config.Warp{}, err
	}
	previousWarp = previous.Warp
	now := time.Now().UTC()
	registered.UpdatedAt = now
	if registered.RegisteredAt.IsZero() {
		registered.RegisteredAt = now
	}
	state.Warp = registered
	state.UpdatedAt = now
	if err := s.store.Save(state); err != nil {
		return config.Warp{}, err
	}
	if s.cfg.ApplyConfig {
		if err := s.runtimeOps.reconcileWarp(state); err != nil {
			if rollbackErr := s.store.Save(previous); rollbackErr != nil {
				return config.Warp{}, errors.Join(err, rollbackErr)
			}
			if rollbackErr := s.runtimeOps.reconcileWarp(previous); rollbackErr != nil {
				return config.Warp{}, errors.Join(err, rollbackErr)
			}
			s.log("error", "warp.register.failed", "WARP registration apply failed", warpAuditFields(registered, state), err)
			return config.Warp{}, &ApplyError{Err: err}
		}
		state.Warp.LastApplyAt = now
		state.Warp.LastApplyError = ""
		state.UpdatedAt = now
		if err := s.store.Save(state); err != nil {
			return config.Warp{}, err
		}
	}
	if previousWarp.Registered() && previousWarp.DeviceID != state.Warp.DeviceID {
		unregisterFields = warpAuditFields(previousWarp, previous)
	}
	s.log("info", "warp.registered", "WARP registered", warpAuditFields(state.Warp, state), nil)
	return state.Warp, nil
}

func (s *Service) ImportWarpConfig(text string) (config.Warp, error) {
	parsed, err := warp.ParseWireGuardConfig(text)
	if err != nil {
		return config.Warp{}, err
	}
	s.mu.Lock()
	previousWarp := config.Warp{}
	unregisterFields := map[string]any(nil)
	defer func() {
		s.mu.Unlock()
		if unregisterFields == nil {
			return
		}
		unregisterCtx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		if err := unregisterWarp(unregisterCtx, previousWarp); err != nil {
			s.log("warn", "warp.unregister.failed", "Previous WARP unregister failed after manual import", unregisterFields, err)
		}
	}()
	state, err := s.initLocked()
	if err != nil {
		return config.Warp{}, err
	}
	previous, err := cloneState(state)
	if err != nil {
		return config.Warp{}, err
	}
	now := time.Now().UTC()
	parsed.UpdatedAt = now
	state.Warp = parsed
	state.UpdatedAt = now
	if err := s.store.Save(state); err != nil {
		return config.Warp{}, err
	}
	if s.cfg.ApplyConfig {
		if err := s.runtimeOps.reconcileWarp(state); err != nil {
			if rollbackErr := s.store.Save(previous); rollbackErr != nil {
				return config.Warp{}, errors.Join(err, rollbackErr)
			}
			if rollbackErr := s.runtimeOps.reconcileWarp(previous); rollbackErr != nil {
				return config.Warp{}, errors.Join(err, rollbackErr)
			}
			s.log("error", "warp.import.failed", "WARP config import failed", warpAuditFields(parsed, state), err)
			return config.Warp{}, &ApplyError{Err: err}
		}
		state.Warp.LastApplyAt = now
		state.Warp.LastApplyError = ""
		state.UpdatedAt = now
		if err := s.store.Save(state); err != nil {
			return config.Warp{}, err
		}
	}
	if previous.Warp.Registered() {
		previousWarp = previous.Warp
		unregisterFields = warpAuditFields(previousWarp, previous)
	}
	s.log("info", "warp.imported", "WARP config imported", warpAuditFields(parsed, state), nil)
	return state.Warp, nil
}

func (s *Service) DeleteWarpConfig(ctx context.Context) error {
	s.mu.Lock()
	warpToUnregister := config.Warp{}
	unregisterFields := map[string]any(nil)
	defer func() {
		s.mu.Unlock()
		if unregisterFields == nil {
			return
		}
		// Best-effort after the state was saved; a newer registration must not reuse this snapshot.
		unregisterCtx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		if err := unregisterWarp(unregisterCtx, warpToUnregister); err != nil {
			s.log("warn", "warp.unregister.failed", "WARP unregister failed", unregisterFields, err)
		}
	}()
	state, err := s.initLocked()
	if err != nil {
		return err
	}
	for _, tunnel := range state.Tunnels {
		if tunnel.EgressMode == config.EgressWarp {
			return errors.New("cannot delete WARP config while tunnels use WARP egress")
		}
	}
	if s.cfg.ApplyConfig {
		if err := s.runtimeOps.reconcileWarp(state); err != nil {
			return &ApplyError{Err: err}
		}
	}
	unregister := state.Warp.Registered()
	if unregister {
		warpToUnregister = state.Warp
	}
	interfaceName := state.Warp.RuntimeInterface()
	state.Warp = config.Warp{InterfaceName: "warp0", MTU: 1280, PersistentKeepalive: 25}
	state.UpdatedAt = time.Now().UTC()
	if err := s.store.Save(state); err != nil {
		return err
	}
	if unregister {
		unregisterFields = warpAuditFields(warpToUnregister, state)
	}
	s.log("info", "warp.deleted", "WARP config deleted", map[string]any{"interface": interfaceName, "unregistered": unregister}, nil)
	return nil
}

func (s *Service) RestartWarp() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	state, err := s.initLocked()
	if err != nil {
		return err
	}
	if !s.cfg.ApplyConfig {
		return errors.New("APPLY_CONFIG=false; WARP restart skipped")
	}
	if err := s.runtimeOps.reconcileWarp(state); err != nil {
		state.Warp.LastApplyError = err.Error()
		state.UpdatedAt = time.Now().UTC()
		_ = s.store.Save(state)
		s.log("error", "warp.restart.failed", "WARP restart failed", warpAuditFields(state.Warp, state), err)
		return &ApplyError{Err: err}
	}
	state.Warp.LastApplyAt = time.Now().UTC()
	state.Warp.LastApplyError = ""
	state.UpdatedAt = state.Warp.LastApplyAt
	if err := s.store.Save(state); err != nil {
		return err
	}
	s.log("info", "warp.restarted", "WARP restarted", warpAuditFields(state.Warp, state), nil)
	return nil
}

func (s *Service) WarpSummary(state config.State) WarpSummary {
	return WarpSummary{
		Configured:          state.Warp.Configured(),
		Registered:          state.Warp.Registered(),
		InterfaceName:       state.Warp.RuntimeInterface(),
		ClientID:            state.Warp.ClientID,
		LicenseSet:          strings.TrimSpace(state.Warp.LicenseKey) != "",
		Endpoint:            state.Warp.Endpoint,
		AddressV4:           state.Warp.AddressV4,
		MTU:                 state.Warp.MTU,
		PersistentKeepalive: state.Warp.PersistentKeepalive,
		EnabledTunnelCount:  warp.EnabledTunnelCount(state),
		LastApplyAt:         state.Warp.LastApplyAt,
		LastApplyError:      state.Warp.LastApplyError,
	}
}

func (s *Service) WarpRuntimeStatus(state config.State) WarpRuntimeStatus {
	interfaceName := state.Warp.RuntimeInterface()
	return WarpRuntimeStatus{Up: exec.Command("ip", "link", "show", interfaceName).Run() == nil}
}

func warpAuditFields(w config.Warp, state config.State) map[string]any {
	return map[string]any{
		"configured":           w.Configured(),
		"interface":            w.RuntimeInterface(),
		"endpoint":             w.Endpoint,
		"address_v4":           w.AddressV4,
		"enabled_tunnel_count": warp.EnabledTunnelCount(state),
		"private_key_set":      strings.TrimSpace(w.PrivateKey) != "",
		"preshared_key_set":    strings.TrimSpace(w.PresharedKey) != "",
		"registered":           w.Registered(),
		"license_set":          strings.TrimSpace(w.LicenseKey) != "",
		"access_token_set":     strings.TrimSpace(w.AccessToken) != "",
	}
}
