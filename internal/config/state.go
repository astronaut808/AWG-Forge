package config

import "time"

type State struct {
	SchemaVersion     int                  `json:"schema_version"`
	Mode              string               `json:"mode"`
	SessionSecret     string               `json:"session_secret"`
	ServerName        string               `json:"server_name,omitempty"`
	ServerNameEnv     string               `json:"server_name_env,omitempty"`
	ServerHost        string               `json:"server_host"`
	ExternalInterface string               `json:"external_interface"`
	Controller        *ControllerState     `json:"controller,omitempty"`
	ManagedNode       *ManagedNodeState    `json:"managed_node,omitempty"`
	NodeConnection    *NodeConnectionState `json:"node_connection,omitempty"`
	Warp              Warp                 `json:"warp,omitempty"`
	Tunnels           []Tunnel             `json:"tunnels"`
	CreatedAt         time.Time            `json:"created_at"`
	UpdatedAt         time.Time            `json:"updated_at"`
}

// NodeConnectionState contains only public controller routing metadata. Node
// credentials are kept in an immutable private generation below CONFIG_DIR.
type NodeConnectionState struct {
	ControllerURL        string `json:"controller_url"`
	CAPin                string `json:"ca_pin"`
	CredentialGeneration string `json:"credential_generation"`
}

const (
	ModeStandalone = "standalone"
	ModeController = "controller"
	ModeNode       = "node"
)

// EffectiveMode preserves compatibility with state written before explicit
// roles were persisted. Managed metadata was already authoritative for the
// dormant node role; every other legacy state is standalone.
func (s State) EffectiveMode() string {
	if s.Mode != "" {
		return s.Mode
	}
	if s.ManagedNode != nil {
		return ModeNode
	}
	return ModeStandalone
}

// ControllerState is created only by an explicit, completed controller
// activation. Authentication secrets remain outside state.json.
type ControllerState struct {
	ControllerID string                `json:"controller_id"`
	ActivatedAt  time.Time             `json:"activated_at"`
	Control      *ControlIdentityState `json:"control,omitempty"`
}

// ControlIdentityState is public, disabled preparation metadata. Private keys
// are stored only in protected generation files under CONFIG_DIR/control.
type ControlIdentityState struct {
	Enabled          bool   `json:"enabled"`
	BindIP           string `json:"bind_ip"`
	Advertised       string `json:"advertised"`
	Port             int    `json:"port"`
	CAGeneration     string `json:"ca_generation"`
	ServerGeneration string `json:"server_generation"`
	CAPin            string `json:"ca_pin"`
}

// ManagedNodeState exists only after explicit controller enrollment.
// DesiredGeneration is independent from per-tunnel ConfigRevision.
type ManagedNodeState struct {
	NodeID             string                `json:"node_id"`
	ControllerID       string                `json:"controller_id"`
	StateEpoch         string                `json:"state_epoch"`
	BindingEpoch       uint64                `json:"binding_epoch"`
	BootSequence       uint64                `json:"boot_sequence,omitempty"`
	DesiredGeneration  uint64                `json:"desired_generation"`
	SuccessfulReceipts []DesiredStateReceipt `json:"successful_receipts,omitempty"`
}

// DesiredStateReceipt proves that one operation and its desired-state change
// were committed together. The idempotency key is stored only as a hash.
type DesiredStateReceipt struct {
	OperationID        string     `json:"operation_id"`
	IdempotencyKeyHash string     `json:"idempotency_key_hash"`
	DesiredGeneration  uint64     `json:"desired_generation"`
	CompletedAt        time.Time  `json:"completed_at"`
	IntentHash         string     `json:"intent_hash,omitempty"`
	AcknowledgedAt     *time.Time `json:"acknowledged_at,omitempty"`
}

type ProtocolParams map[string]string

type ProtocolSecrets struct {
	HeaderProtectionKey string `json:"header_protection_key,omitempty"`
}

const (
	EgressWAN  = "wan"
	EgressWarp = "warp"
)

type Warp struct {
	InterfaceName       string         `json:"interface_name,omitempty"`
	DeviceID            string         `json:"device_id,omitempty"`
	AccessToken         string         `json:"access_token,omitempty"`
	LicenseKey          string         `json:"license_key,omitempty"`
	ClientID            string         `json:"client_id,omitempty"`
	PrivateKey          string         `json:"private_key,omitempty"`
	PeerPublicKey       string         `json:"peer_public_key,omitempty"`
	PresharedKey        string         `json:"preshared_key,omitempty"`
	Endpoint            string         `json:"endpoint,omitempty"`
	AddressV4           string         `json:"address_v4,omitempty"`
	AddressV6           string         `json:"address_v6,omitempty"`
	ProtocolParams      ProtocolParams `json:"protocol_params,omitempty"`
	MTU                 int            `json:"mtu,omitempty"`
	PersistentKeepalive int            `json:"persistent_keepalive,omitempty"`
	RegisteredAt        time.Time      `json:"registered_at,omitempty"`
	LastApplyAt         time.Time      `json:"last_apply_at,omitempty"`
	LastApplyError      string         `json:"last_apply_error,omitempty"`
	UpdatedAt           time.Time      `json:"updated_at,omitempty"`
}

func (w Warp) RuntimeInterface() string {
	if w.InterfaceName == "" {
		return "warp0"
	}
	return w.InterfaceName
}

func (w Warp) Configured() bool {
	return w.PrivateKey != "" && w.PeerPublicKey != "" && w.Endpoint != "" && w.AddressV4 != ""
}

func (w Warp) Registered() bool {
	return w.DeviceID != "" && w.AccessToken != ""
}

type Tunnel struct {
	ID                string          `json:"id"`
	Name              string          `json:"name"`
	InterfaceName     string          `json:"interface_name"`
	EgressMode        string          `json:"egress_mode,omitempty"`
	Enabled           bool            `json:"enabled"`
	ListenPort        int             `json:"listen_port"`
	ServerHost        string          `json:"server_host,omitempty"`
	ServerAddress     string          `json:"server_address"`
	IPv4Subnet        string          `json:"ipv4_subnet"`
	DNS               string          `json:"dns"`
	AllowedIPs        string          `json:"allowed_ips"`
	Keepalive         int             `json:"persistent_keepalive"`
	MTU               int             `json:"mtu"`
	ServerPrivateKey  string          `json:"server_private_key"`
	ServerPublicKey   string          `json:"server_public_key"`
	ProtocolProfileID string          `json:"protocol_profile_id"`
	ProtocolParams    ProtocolParams  `json:"protocol_params"`
	ProtocolSecrets   ProtocolSecrets `json:"protocol_secrets,omitempty"`
	ConfigRevision    int             `json:"config_revision"`
	Relays            []Relay         `json:"relays,omitempty"`
	Clients           []Client        `json:"clients"`
	LastRenderAt      time.Time       `json:"last_render_at,omitempty"`
	LastApplyAt       time.Time       `json:"last_apply_at,omitempty"`
	LastApplyError    string          `json:"last_apply_error,omitempty"`
	CreatedAt         time.Time       `json:"created_at"`
	UpdatedAt         time.Time       `json:"updated_at"`
}

type Client struct {
	ID                        string    `json:"id"`
	TunnelID                  string    `json:"tunnel_id"`
	Name                      string    `json:"name"`
	Notes                     string    `json:"notes,omitempty"`
	Enabled                   bool      `json:"enabled"`
	IPv4Address               string    `json:"ipv4_address"`
	PrivateKey                string    `json:"private_key"`
	PublicKey                 string    `json:"public_key"`
	PresharedKey              string    `json:"preshared_key"`
	RelayID                   string    `json:"relay_id,omitempty"`
	EndpointRevision          uint64    `json:"endpoint_revision,omitempty"`
	DeliveredEndpointRevision uint64    `json:"delivered_endpoint_revision,omitempty"`
	ConfigRevision            int       `json:"config_revision"`
	EverConnected             bool      `json:"ever_connected,omitempty"`
	LastSeenAt                time.Time `json:"last_seen_at,omitempty"`
	ExpiresAt                 time.Time `json:"expires_at,omitempty"`
	CreatedAt                 time.Time `json:"created_at"`
	UpdatedAt                 time.Time `json:"updated_at"`
}

func ClientExpired(client Client, now time.Time) bool {
	return !client.ExpiresAt.IsZero() && !client.ExpiresAt.After(now)
}

func ClientActive(client Client, now time.Time) bool {
	return client.Enabled && !ClientExpired(client, now)
}
