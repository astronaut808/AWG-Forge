package app

import (
	"time"

	"github.com/astronaut808/awg-forge/internal/sqldb"
)

// LockTrafficLimits serializes quota decisions from the CLI and the server.
// Callers take it before any state transaction and may release the state lock
// between SQLite operations while keeping the quota decision serialized.
func (s *Service) LockTrafficLimits() (func(), error) {
	return s.store.LockTrafficLimits()
}

// ImportLegacyQuotaBlocks remembers why older installations disabled a client.
func (s *Service) ImportLegacyQuotaBlocks(blocks []sqldb.TrafficLimitBlock) error {
	if len(blocks) == 0 {
		return nil
	}
	periods := make(map[[2]string]sqldb.TrafficLimitPeriod, len(blocks))
	for _, block := range blocks {
		periods[[2]string{block.TunnelID, block.ClientID}] = block.Period
	}
	unlock, err := s.store.Lock()
	if err != nil {
		return err
	}
	defer unlock()
	state, err := s.initLocked()
	if err != nil {
		return err
	}
	changed := false
	for _, tunnel := range state.Tunnels {
		for i := range tunnel.Clients {
			client := &tunnel.Clients[i]
			period := periods[[2]string{tunnel.ID, client.ID}]
			if !client.Enabled && client.TrafficLimitBlock == "" && period != "" {
				client.TrafficLimitBlock = string(period)
				changed = true
			}
		}
	}
	if changed {
		state.UpdatedAt = time.Now().UTC()
		return s.store.Save(state)
	}
	return nil
}
