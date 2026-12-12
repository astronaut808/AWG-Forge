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

const warpUnregisterTimeout = 15 * time.Second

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

// lockWarpState waits for a deletion before acquiring the state lock. It does
// not hold the WARP lock after the state lock has been acquired.
func (s *Service) lockWarpState() (func(), error) {
	unlockWarp, err := s.store.LockWarp()
	if err != nil {
		return nil, err
	}
	defer unlockWarp()
	return s.store.Lock()
}

func (s *Service) RegisterWarp(ctx context.Context) (WarpSummary, error) {
	privateKey, publicKey, err := keys.PrivateKey()
	if err != nil {
		return WarpSummary{}, err
	}
	registered, err := registerWarp(ctx, privateKey, publicKey)
	if err != nil {
		return WarpSummary{}, err
	}
	unlock, err := s.lockWarpState()
	if err != nil {
		return WarpSummary{}, err
	}
	previousWarp := config.Warp{}
	unregisterFields := map[string]any(nil)
	defer func() {
		unlock()
		if unregisterFields == nil {
			return
		}
		unregisterCtx, cancel := context.WithTimeout(context.Background(), warpUnregisterTimeout)
		defer cancel()
		if err := unregisterWarp(unregisterCtx, previousWarp); err != nil {
			s.log("warn", "warp.unregister.failed", "Previous WARP unregister failed after re-registration", unregisterFields, err)
		}
	}()
	state, err := s.initLocked()
	if err != nil {
		return WarpSummary{}, err
	}
	previous, err := cloneState(state)
	if err != nil {
		return WarpSummary{}, err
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
		return WarpSummary{}, err
	}
	if s.cfg.ApplyConfig {
		if err := s.runtimeOps.reconcileWarp(state); err != nil {
			if rollbackErr := s.store.Save(previous); rollbackErr != nil {
				return WarpSummary{}, errors.Join(err, rollbackErr)
			}
			if rollbackErr := s.runtimeOps.reconcileWarp(previous); rollbackErr != nil {
				return WarpSummary{}, errors.Join(err, rollbackErr)
			}
			s.log("error", "warp.register.failed", "WARP registration apply failed", warpAuditFields(registered, state), err)
			return WarpSummary{}, &ApplyError{Err: err}
		}
		state.Warp.LastApplyAt = now
		state.Warp.LastApplyError = ""
		state.UpdatedAt = now
		if err := s.store.Save(state); err != nil {
			return WarpSummary{}, err
		}
	}
	if previousWarp.Registered() && previousWarp.DeviceID != state.Warp.DeviceID {
		unregisterFields = warpAuditFields(previousWarp, previous)
	}
	s.log("info", "warp.registered", "WARP registered", warpAuditFields(state.Warp, state), nil)
	return s.WarpSummary(state), nil
}

func (s *Service) ImportWarpConfig(text string) (WarpSummary, error) {
	parsed, err := warp.ParseWireGuardConfig(text)
	if err != nil {
		return WarpSummary{}, err
	}
	unlock, err := s.lockWarpState()
	if err != nil {
		return WarpSummary{}, err
	}
	previousWarp := config.Warp{}
	unregisterFields := map[string]any(nil)
	defer func() {
		unlock()
		if unregisterFields == nil {
			return
		}
		unregisterCtx, cancel := context.WithTimeout(context.Background(), warpUnregisterTimeout)
		defer cancel()
		if err := unregisterWarp(unregisterCtx, previousWarp); err != nil {
			s.log("warn", "warp.unregister.failed", "Previous WARP unregister failed after manual import", unregisterFields, err)
		}
	}()
	state, err := s.initLocked()
	if err != nil {
		return WarpSummary{}, err
	}
	previous, err := cloneState(state)
	if err != nil {
		return WarpSummary{}, err
	}
	now := time.Now().UTC()
	parsed.UpdatedAt = now
	state.Warp = parsed
	state.UpdatedAt = now
	if err := s.store.Save(state); err != nil {
		return WarpSummary{}, err
	}
	if s.cfg.ApplyConfig {
		if err := s.runtimeOps.reconcileWarp(state); err != nil {
			if rollbackErr := s.store.Save(previous); rollbackErr != nil {
				return WarpSummary{}, errors.Join(err, rollbackErr)
			}
			if rollbackErr := s.runtimeOps.reconcileWarp(previous); rollbackErr != nil {
				return WarpSummary{}, errors.Join(err, rollbackErr)
			}
			s.log("error", "warp.import.failed", "WARP config import failed", warpAuditFields(parsed, state), err)
			return WarpSummary{}, &ApplyError{Err: err}
		}
		state.Warp.LastApplyAt = now
		state.Warp.LastApplyError = ""
		state.UpdatedAt = now
		if err := s.store.Save(state); err != nil {
			return WarpSummary{}, err
		}
	}
	if previous.Warp.Registered() {
		previousWarp = previous.Warp
		unregisterFields = warpAuditFields(previousWarp, previous)
	}
	s.log("info", "warp.imported", "WARP config imported", warpAuditFields(parsed, state), nil)
	return s.WarpSummary(state), nil
}

func (s *Service) DeleteWarpConfig(ctx context.Context) error {
	unlockWarp, err := s.store.LockWarp()
	if err != nil {
		return err
	}
	defer unlockWarp()
	unlock, err := s.store.Lock()
	if err != nil {
		return err
	}
	defer func() {
		if unlock != nil {
			unlock()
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
	unregistered := false
	if state.Warp.Registered() {
		previousWarp := state.Warp
		unlock()
		unlock = nil
		unregisterCtx, cancel := context.WithTimeout(ctx, warpUnregisterTimeout)
		err := unregisterWarp(unregisterCtx, previousWarp)
		cancel()
		if err != nil {
			s.log("warn", "warp.unregister.failed", "WARP unregister failed", warpAuditFields(previousWarp, state), err)
			return err
		}
		// Other state mutations may have committed during the network call.
		unlock, err = s.store.Lock()
		if err != nil {
			return err
		}
		state, err = s.store.Load()
		if err != nil {
			return err
		}
		if state.Warp.DeviceID != previousWarp.DeviceID || state.Warp.AccessToken != previousWarp.AccessToken {
			return errors.New("WARP registration changed during deletion")
		}
		unregistered = true
	}
	interfaceName := state.Warp.RuntimeInterface()
	state.Warp = config.Warp{InterfaceName: "warp0", MTU: 1280, PersistentKeepalive: 25}
	state.UpdatedAt = time.Now().UTC()
	if err := s.store.Save(state); err != nil {
		return err
	}
	s.log("info", "warp.deleted", "WARP config deleted", map[string]any{"interface": interfaceName, "unregistered": unregistered}, nil)
	return nil
}

func (s *Service) RestartWarp() error {
	unlock, err := s.lockWarpState()
	if err != nil {
		return err
	}
	defer unlock()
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
