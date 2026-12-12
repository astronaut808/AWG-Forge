package app

import (
	"encoding/base64"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/astronaut808/awg-forge/internal/config"
	"github.com/astronaut808/awg-forge/internal/keys"
	"github.com/astronaut808/awg-forge/internal/render"
)

type ClientCreateOptions struct {
	RelayID         string
	ExpiresAt       time.Time
	Persist         func(config.Client) error
	RollbackPersist func(config.Client) error
}

type ClientSettingsUpdate struct {
	RelayID   *string
	Name      string
	Notes     string
	ExpiresAt time.Time
}

func (s *Service) AddClient(name string) (config.Client, error) {
	state, err := s.Init()
	if err != nil {
		return config.Client{}, err
	}
	if len(state.Tunnels) == 0 {
		return config.Client{}, errors.New("no tunnels configured")
	}
	return s.AddClientToTunnel(state.Tunnels[0].ID, name)
}

func (s *Service) AddClientToTunnel(tunnelID, name string) (config.Client, error) {
	return s.AddClientToTunnelWithOptions(tunnelID, name, ClientCreateOptions{})
}

func (s *Service) AddClientToTunnelWithOptions(tunnelID, name string, opts ClientCreateOptions) (config.Client, error) {
	unlock, err := s.store.Lock()
	if err != nil {
		return config.Client{}, err
	}
	defer unlock()
	if opts.Persist != nil && opts.RollbackPersist == nil {
		return config.Client{}, errors.New("client persistence requires a rollback")
	}
	if !clientNameRE.MatchString(name) {
		return config.Client{}, errors.New("client name must be 1-64 chars and contain only letters, numbers, spaces, dots, underscores, or dashes")
	}
	state, err := s.initLocked()
	if err != nil {
		return config.Client{}, err
	}
	idx, ok := tunnelIndexByID(state, tunnelID)
	if !ok {
		return config.Client{}, errors.New("tunnel not found")
	}
	previousState, err := cloneState(state)
	if err != nil {
		return config.Client{}, err
	}
	ip, err := nextClientIP(state.Tunnels[idx])
	if err != nil {
		return config.Client{}, err
	}
	priv, pub, err := keys.PrivateKey()
	if err != nil {
		return config.Client{}, err
	}
	psk, err := keys.PresharedKey()
	if err != nil {
		return config.Client{}, err
	}
	now := time.Now().UTC()
	client := config.Client{
		ID: randomID(), TunnelID: state.Tunnels[idx].ID, Name: name, Enabled: true, IPv4Address: ip,
		PrivateKey: priv, PublicKey: pub, PresharedKey: psk,
		ConfigRevision: state.Tunnels[idx].ConfigRevision,
		ExpiresAt:      opts.ExpiresAt.UTC(),
		CreatedAt:      now, UpdatedAt: now,
	}
	client.RelayID = opts.RelayID
	if _, err := state.Tunnels[idx].ClientEndpoint(state.ServerHost, client); err != nil {
		return config.Client{}, err
	}
	if opts.Persist != nil {
		if err := opts.Persist(client); err != nil {
			return config.Client{}, err
		}
	}
	rollbackPersist := func(err error) error {
		if opts.RollbackPersist == nil {
			return err
		}
		if rollbackErr := opts.RollbackPersist(client); rollbackErr != nil {
			return errors.Join(err, fmt.Errorf("client persistence rollback failed: %w", rollbackErr))
		}
		return err
	}
	state.Tunnels[idx].Clients = append(state.Tunnels[idx].Clients, client)
	state.Tunnels[idx].UpdatedAt = now
	state.UpdatedAt = now
	if err := s.store.Save(state); err != nil {
		return config.Client{}, rollbackPersist(err)
	}
	if err := s.renderTunnelLocked(state.Tunnels[idx].ID, true); err != nil {
		if rollbackErr := s.rollbackRuntimeState(previousState, state.Tunnels[idx].ID); rollbackErr != nil {
			return config.Client{}, rollbackPersist(errors.Join(err, fmt.Errorf("rollback failed: %w", rollbackErr)))
		}
		s.log("error", "client.create.failed", "client creation failed", clientAuditFields(state.Tunnels[idx], client), err)
		return config.Client{}, rollbackPersist(err)
	}
	s.log("info", "client.created", "client created", clientAuditFields(state.Tunnels[idx], client), nil)
	return client, nil
}

func (s *Service) RemoveClient(id string) error {
	unlock, err := s.store.Lock()
	if err != nil {
		return err
	}
	defer unlock()
	state, err := s.initLocked()
	if err != nil {
		return err
	}
	previousState, err := cloneState(state)
	if err != nil {
		return err
	}
	for ti := range state.Tunnels {
		clients := state.Tunnels[ti].Clients[:0]
		found := false
		var deleted config.Client
		for _, c := range state.Tunnels[ti].Clients {
			if c.ID == id {
				found = true
				deleted = c
				continue
			}
			clients = append(clients, c)
		}
		if found {
			state.Tunnels[ti].Clients = clients
			state.Tunnels[ti].UpdatedAt = time.Now().UTC()
			state.UpdatedAt = state.Tunnels[ti].UpdatedAt
			if err := s.store.Save(state); err != nil {
				return err
			}
			if err := s.renderTunnelLocked(state.Tunnels[ti].ID, true); err != nil {
				if rollbackErr := s.rollbackRuntimeState(previousState, state.Tunnels[ti].ID); rollbackErr != nil {
					return errors.Join(err, fmt.Errorf("rollback failed: %w", rollbackErr))
				}
				s.log("error", "client.delete.failed", "client deletion failed", map[string]any{"client_id": id, "tunnel_id": state.Tunnels[ti].ID}, err)
				return err
			}
			s.log("info", "client.deleted", "client deleted", clientAuditFields(state.Tunnels[ti], deleted), nil)
			return nil
		}
	}
	return errors.New("client not found")
}

func (s *Service) SetClientEnabled(id string, enabled bool) error {
	unlock, err := s.store.Lock()
	if err != nil {
		return err
	}
	defer unlock()
	return s.setClientEnabledLocked(id, enabled, nil)
}

type trafficLimitDisable struct {
	TotalBytes uint64
	LimitBytes uint64
	Period     string
}

func (s *Service) DisableClientForTrafficLimit(id string, totalBytes, limitBytes uint64, period string) (bool, error) {
	unlock, err := s.store.Lock()
	if err != nil {
		return false, err
	}
	defer unlock()
	enabled, err := s.clientEnabledLocked(id)
	if err != nil || !enabled {
		return false, err
	}
	if err := s.setClientEnabledLocked(id, false, &trafficLimitDisable{TotalBytes: totalBytes, LimitBytes: limitBytes, Period: period}); err != nil {
		return false, err
	}
	return true, nil
}

func (s *Service) EnableClientForTrafficLimitRelease(id, period string) (bool, error) {
	unlock, err := s.store.Lock()
	if err != nil {
		return false, err
	}
	defer unlock()
	state, err := s.initLocked()
	if err != nil {
		return false, err
	}
	for _, tunnel := range state.Tunnels {
		for _, client := range tunnel.Clients {
			if client.ID != id {
				continue
			}
			if client.Enabled || client.TrafficLimitBlock != period || config.ClientExpired(client, time.Now().UTC()) {
				return false, nil
			}
			if err := s.setClientEnabledLocked(id, true, &trafficLimitDisable{Period: period}); err != nil {
				return false, err
			}
			return true, nil
		}
	}
	return false, errors.New("client not found")
}

func (s *Service) clientEnabledLocked(id string) (bool, error) {
	state, err := s.initLocked()
	if err != nil {
		return false, err
	}
	for _, tunnel := range state.Tunnels {
		for _, client := range tunnel.Clients {
			if client.ID == id {
				return client.Enabled, nil
			}
		}
	}
	return false, errors.New("client not found")
}

func (s *Service) setClientEnabledLocked(id string, enabled bool, trafficLimit *trafficLimitDisable) error {
	state, err := s.initLocked()
	if err != nil {
		return err
	}
	previousState, err := cloneState(state)
	if err != nil {
		return err
	}
	for ti := range state.Tunnels {
		for ci := range state.Tunnels[ti].Clients {
			if state.Tunnels[ti].Clients[ci].ID == id {
				client := &state.Tunnels[ti].Clients[ci]
				block := ""
				if !enabled {
					block = config.TrafficLimitManuallyDisabled
					if trafficLimit != nil {
						block = trafficLimit.Period
					}
				}
				changed := client.Enabled != enabled
				if !changed && client.TrafficLimitBlock == block {
					return nil
				}
				now := time.Now().UTC()
				client.Enabled = enabled
				client.TrafficLimitBlock = block
				client.UpdatedAt = now
				state.Tunnels[ti].UpdatedAt = now
				state.UpdatedAt = now
				if err := s.store.Save(state); err != nil {
					return err
				}
				if !changed {
					return nil
				}
				if err := s.renderTunnelLocked(state.Tunnels[ti].ID, true); err != nil {
					if rollbackErr := s.rollbackRuntimeState(previousState, state.Tunnels[ti].ID); rollbackErr != nil {
						return errors.Join(err, fmt.Errorf("rollback failed: %w", rollbackErr))
					}
					s.log("error", "client.enabled.failed", "client enabled state update failed", clientAuditFields(state.Tunnels[ti], state.Tunnels[ti].Clients[ci]), err)
					return err
				}
				event := "client.disabled"
				message := "client disabled"
				if enabled {
					event = "client.enabled"
					message = "client enabled"
				}
				fields := clientAuditFields(state.Tunnels[ti], state.Tunnels[ti].Clients[ci])
				if trafficLimit != nil {
					if enabled {
						event = "client.traffic_limit.released"
						message = "client enabled after traffic limit release"
					} else {
						event = "client.traffic_limit.exceeded"
						message = "client disabled after traffic limit exceeded"
						fields["traffic_total_bytes"] = trafficLimit.TotalBytes
						fields["traffic_limit_bytes"] = trafficLimit.LimitBytes
					}
					fields["traffic_limit_period"] = trafficLimit.Period
				}
				s.log("info", event, message, fields, nil)
				return nil
			}
		}
	}
	return errors.New("client not found")
}

func (s *Service) UpdateClientSettings(id, name, notes string) (config.Client, error) {
	return s.UpdateClientSettingsWithOptions(id, ClientSettingsUpdate{Name: name, Notes: notes})
}

func (s *Service) UpdateClientSettingsWithOptions(id string, update ClientSettingsUpdate) (config.Client, error) {
	unlock, err := s.store.Lock()
	if err != nil {
		return config.Client{}, err
	}
	defer unlock()
	name := update.Name
	name = strings.TrimSpace(name)
	if !clientNameRE.MatchString(name) {
		return config.Client{}, errors.New("client name must be 1-64 chars and contain only letters, numbers, spaces, dots, underscores, or dashes")
	}
	notes := update.Notes
	notes = strings.TrimSpace(notes)
	if len(notes) > maxClientNotesLength {
		return config.Client{}, fmt.Errorf("client notes must be at most %d bytes", maxClientNotesLength)
	}
	state, err := s.initLocked()
	if err != nil {
		return config.Client{}, err
	}
	previousState, err := cloneState(state)
	if err != nil {
		return config.Client{}, err
	}
	for ti := range state.Tunnels {
		for ci := range state.Tunnels[ti].Clients {
			if state.Tunnels[ti].Clients[ci].ID == id {
				now := time.Now().UTC()
				expirationChanged := !state.Tunnels[ti].Clients[ci].ExpiresAt.Equal(update.ExpiresAt)
				client := &state.Tunnels[ti].Clients[ci]
				relayChanged := update.RelayID != nil && client.RelayID != *update.RelayID
				if relayChanged {
					oldEndpoint, err := state.Tunnels[ti].ClientEndpoint(state.ServerHost, *client)
					if err != nil {
						return config.Client{}, err
					}
					client.RelayID = *update.RelayID
					nextEndpoint, err := state.Tunnels[ti].ClientEndpoint(state.ServerHost, *client)
					if err != nil {
						return config.Client{}, err
					}
					if oldEndpoint != nextEndpoint {
						client.EndpointRevision++
					}
				}
				state.Tunnels[ti].Clients[ci].Name = name
				state.Tunnels[ti].Clients[ci].Notes = notes
				state.Tunnels[ti].Clients[ci].ExpiresAt = update.ExpiresAt.UTC()
				state.Tunnels[ti].Clients[ci].UpdatedAt = now
				state.Tunnels[ti].UpdatedAt = now
				state.UpdatedAt = now
				if relayChanged && !expirationChanged {
					if err := s.saveRelayState(previousState, state, ti); err != nil {
						return config.Client{}, err
					}
					s.log("info", "client.settings.updated", "client settings updated", clientAuditFields(state.Tunnels[ti], *client), nil)
					return *client, nil
				}
				if err := s.store.Save(state); err != nil {
					return config.Client{}, err
				}
				if expirationChanged {
					if err := s.renderTunnelLocked(state.Tunnels[ti].ID, true); err != nil {
						if rollbackErr := s.rollbackRuntimeState(previousState, state.Tunnels[ti].ID); rollbackErr != nil {
							return config.Client{}, errors.Join(err, fmt.Errorf("rollback failed: %w", rollbackErr))
						}
						s.log("error", "client.settings.failed", "client settings update failed", clientAuditFields(state.Tunnels[ti], state.Tunnels[ti].Clients[ci]), err)
						return config.Client{}, err
					}
				}
				s.log("info", "client.settings.updated", "client settings updated", clientAuditFields(state.Tunnels[ti], state.Tunnels[ti].Clients[ci]), nil)
				return state.Tunnels[ti].Clients[ci], nil
			}
		}
	}
	return config.Client{}, errors.New("client not found")
}

func (s *Service) ClientConfig(id string) (string, error) {
	ctx, err := s.clientExportContext(id, "rendered")
	return ctx.RenderedConf, err
}

func (s *Service) ClientConfigForDownload(id string) (string, config.Client, error) {
	ctx, err := s.ClientExportContext(id)
	return ctx.RenderedConf, ctx.Client, err
}

type ClientExportContext struct {
	ServerHost   string
	Tunnel       config.Tunnel
	Client       config.Client
	RenderedConf string
}

func (s *Service) ClientExportContext(id string) (ClientExportContext, error) {
	return s.clientExportContext(id, "downloaded")
}

func (s *Service) clientExportContext(id, action string) (ClientExportContext, error) {
	ctx, err := s.PreviewClientExport(id)
	if err != nil {
		return ClientExportContext{}, err
	}
	s.recordClientExport(ctx, action)
	return ctx, nil
}

func (s *Service) PreviewClientExport(id string) (ClientExportContext, error) {
	state, err := s.Init()
	if err != nil {
		return ClientExportContext{}, err
	}
	tunnel, client, ok := findClient(state, id)
	if !ok {
		return ClientExportContext{}, errors.New("client not found")
	}
	conf, err := render.ClientConfig(state, tunnel, client)
	if err != nil {
		return ClientExportContext{}, err
	}
	return ClientExportContext{ServerHost: state.ServerHost, Tunnel: tunnel, Client: client, RenderedConf: conf}, nil
}

func (s *Service) RecordClientExport(ctx ClientExportContext) {
	s.recordClientExport(ctx, "downloaded")
}

func (s *Service) recordClientExport(ctx ClientExportContext, action string) {
	_ = s.markClientConfigDelivered(ctx.Client.ID, ctx.Tunnel.ConfigRevision, ctx.Client.EndpointRevision)
	s.log("info", "client.config."+action, "client config "+action, clientAuditFields(ctx.Tunnel, ctx.Client), nil)
}

func (s *Service) ClientImportKey(id string) (string, config.Client, error) {
	ctx, err := s.ClientExportContext(id)
	if err != nil {
		return "", config.Client{}, err
	}
	key := "vpn://" + base64.RawURLEncoding.EncodeToString([]byte(ctx.RenderedConf))
	s.log("info", "client.import_key.generated", "client import key generated", map[string]any{"client_id": ctx.Client.ID, "client_name": ctx.Client.Name}, nil)
	return key, ctx.Client, nil
}

func (s *Service) EnforceExpiredClients() error {
	unlock, err := s.store.Lock()
	if err != nil {
		return err
	}
	defer unlock()
	state, err := s.initLocked()
	if err != nil {
		return err
	}
	now := time.Now().UTC()
	for _, tunnel := range state.Tunnels {
		hasExpiredActiveClient := false
		for _, client := range tunnel.Clients {
			needsRender := tunnel.LastRenderAt.IsZero() || client.ExpiresAt.After(tunnel.LastRenderAt)
			if client.Enabled && config.ClientExpired(client, now) && needsRender {
				hasExpiredActiveClient = true
				break
			}
		}
		if !hasExpiredActiveClient {
			continue
		}
		if err := s.renderTunnelLocked(tunnel.ID, true); err != nil {
			s.log("error", "client.expiration.enforce_failed", "expired client enforcement failed", tunnelAuditFields(tunnel), err)
			return err
		}
		s.log("info", "client.expiration.enforced", "expired clients removed from rendered tunnel config", tunnelAuditFields(tunnel), nil)
	}
	return nil
}

func (s *Service) markClientConfigDelivered(id string, tunnelRevision int, endpointRevision uint64) error {
	unlock, err := s.store.Lock()
	if err != nil {
		return err
	}
	defer unlock()
	state, err := s.initLocked()
	if err != nil {
		return err
	}
	for ti := range state.Tunnels {
		for ci := range state.Tunnels[ti].Clients {
			if state.Tunnels[ti].Clients[ci].ID == id {
				client := &state.Tunnels[ti].Clients[ci]
				if state.Tunnels[ti].ConfigRevision != tunnelRevision || client.EndpointRevision != endpointRevision || !state.Tunnels[ti].NeedsClientConfig(*client) {
					return nil
				}
				now := time.Now().UTC()
				client.ConfigRevision = tunnelRevision
				client.DeliveredEndpointRevision = endpointRevision
				state.Tunnels[ti].Clients[ci].UpdatedAt = now
				state.Tunnels[ti].UpdatedAt = now
				state.UpdatedAt = now
				return s.store.Save(state)
			}
		}
	}
	return errors.New("client not found")
}
