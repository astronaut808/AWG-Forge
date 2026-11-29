export type Level = "ok" | "warn" | "fail" | "bad" | "neutral";

export type Profile = {
  id: string;
  name: string;
  tab: string;
  label: string;
  experimental: boolean;
  available: boolean;
  suggested_name: string;
  suggested_port: number;
  suggested_subnet: string;
};

export type TunnelSuggestion = {
  name: string;
  port: number;
  subnet: string;
  udp_port_range: string;
};

export type ProtocolParam = {
  key: string;
  value: string;
};

export type FirewallSummary = {
  level: Level;
  label: string;
  message?: string;
};

export type ClientRuntime = {
  present: boolean;
  latest_handshake: number;
  last_seen_at: string;
  rx_bytes: number;
  tx_bytes: number;
};

export type TrafficSummaryRow = {
  tunnel_id: string;
  client_id: string;
  rx_total: number;
  tx_total: number;
  rx_today: number;
  tx_today: number;
  rx_7d: number;
  tx_7d: number;
  rx_30d: number;
  tx_30d: number;
  limit_bytes: number | null;
};

export type TrafficSummary = {
  enabled: boolean;
  rows: TrafficSummaryRow[];
};

export type ClientTraffic = {
  enabled: boolean;
  rx_total: number;
  tx_total: number;
  limit_bytes: number | null;
  limit_period: "" | "lifetime" | "rolling_30d";
  limit_usage_bytes: number;
  exceeded: boolean;
};

export type Client = {
  id: string;
  tunnel_id: string;
  relay_id?: string;
  name: string;
  notes: string;
  enabled: boolean;
  active: boolean;
  expired: boolean;
  address: string;
  revision: number;
  needs_new_config: boolean;
  ever_connected: boolean;
  last_seen_at: string;
  expires_at: string;
  runtime: ClientRuntime;
  traffic: ClientTraffic;
  created_at: string;
  updated_at: string;
};

export type TunnelStatus = {
  up: boolean;
  apply_enabled: boolean;
  last_render: string;
  last_apply: string;
  last_error: string;
  firewall: FirewallSummary;
  stale_clients: number;
};

export type RelaySettings = {
  name: string;
  host: string;
  port: number;
  target_ipv4?: string;
  target_host?: string;
};

export type Relay = RelaySettings & { id: string };
export type RelayHealth = {
  status: "pending" | "reachable" | "unreachable" | "unavailable" | "stale";
  checked_at?: string;
  succeeded_at?: string;
};

export type Tunnel = {
  id: string;
  name: string;
  interface: string;
  egress_mode: "wan" | "warp" | string;
  enabled: boolean;
  listen_port: number;
  server_host: string;
  address: string;
  subnet: string;
  dns: string;
  allowed_ips: string;
  keepalive: number;
  mtu: number;
  profile: string;
  revision: number;
  params: ProtocolParam[];
  clients: Client[];
  relays?: Relay[];
  status: TunnelStatus;
};

export type WarpSummary = {
  configured: boolean;
  registered: boolean;
  client_id: string;
  license_set: boolean;
  interface_name: string;
  endpoint: string;
  address_v4: string;
  enabled_tunnel_count: number;
  last_apply_error?: string;
};

export type BuildInfo = {
  version: string;
  commit: string;
  amneziawg_go_ref: string;
  amneziawg_tools_ref: string;
  amneziawg_go_repo: string;
  amneziawg_tools_repo: string;
  amneziawg_update_mode: string;
};

export type DatabaseSummary = {
  mode: string;
  enabled: boolean;
};

export type TLSSummary = {
  mode: string;
  valid: boolean;
  error?: string;
  subject?: string;
  issuer?: string;
  not_before?: string;
  not_after?: string;
  domain?: string;
  ip?: string;
  state?: string;
  warning?: string;
  next_attempt?: string;
  trusted_proxy_headers: boolean;
  trusted_proxy_cidrs: number;
};

export type AppState = {
  authenticated: boolean;
  apply_enabled: boolean;
  server_name: string;
  server_host: string;
  warp: WarpSummary;
  database: DatabaseSummary;
  tls: TLSSummary;
  build: BuildInfo;
  published_udp_ports: number[];
  profiles: Profile[];
  tunnels: Tunnel[];
};

export type DoctorResult = {
  level: Level;
  category: string;
  area: string;
  message: string;
};

export type FirewallRuleResult = {
  tunnel: string;
  name: string;
  status: string;
  message: string;
  rule: string;
};

export type FirewallReport = {
  apply_enabled: boolean;
  results: FirewallRuleResult[];
};

export type AuditEvent = {
  time: string;
  level: string;
  event: string;
  message: string;
  error?: string;
  fields?: Record<string, unknown>;
};

export type RestoreReport = {
  format: string;
  schema_version: number;
  created_at: string;
  build: Record<string, string>;
  file_count: number;
  total_size: number;
  tunnels: Array<{
    name: string;
    profile: string;
    interface: string;
    subnet: string;
    listen_port: number;
    clients: number;
  }>;
  client_count: number;
  server_host: string;
};

export type SnapshotClient = { id: string; name: string; enabled: boolean; address: string };
export type SnapshotTunnel = { id: string; name: string; interface: string; profile: string; enabled: boolean; listen_port: number; revision: number; clients: SnapshotClient[] };
export type SnapshotObservations = { apply_enabled: boolean; history_available: boolean; tunnels: { id: string; known: boolean; up: boolean; apply_failed: boolean; clients: { id: string; present: boolean; last_handshake: string; rx_bytes: number; tx_bytes: number }[] }[]; doctor: { scope: "runtime"; tun_available: boolean; forwarding: boolean; runtime_unknown: number; tunnels_down: number; apply_failures: number } };
export type NodeView = { node_id: string; name: string; binding_epoch: number; state_epoch: string; boot_id: string; status: "online" | "offline" | "revoked" | "incompatible"; last_confirmed_at: string | null; application_version: string; contract_version: number; capabilities: string[] };
export type NodeInventory = { controller_id: string; nodes: NodeView[]; next_cursor?: string };
export type NodeProjection = { controller_id: string; node: NodeView; state_epoch: string; boot_id: string; desired_generation: number; snapshot_sequence: number; observed_at: string | null; received_at: string | null; stale: boolean; available: boolean; desired: { tunnels: SnapshotTunnel[] } | null; observations: SnapshotObservations | null };

export type RefreshRequest = { operation_id: string; idempotency_key: string; expected_state_epoch: string; expected_binding_epoch: number; expected_desired_generation: number };
export type RefreshStatus = { controller_id: string; node_id: string; operation_id: string; state_epoch: string; binding_epoch: number; expected_desired_generation: number; status: "queued" | "leased" | "succeeded" | "conflict" | "failed" | "expired" | "rejected"; code: string; issued_at: string; expires_at: string; completed_at: string | null; snapshot_sequence: number };

export type ClientEnabledRequest = RefreshRequest & { tunnel_id: string; client_id: string; enabled: boolean };
export type ClientEnabledResult = { committed_desired_generation: number; tunnel_id: string; client_id: string; enabled: boolean };
export type ClientOperationStatus = Omit<RefreshStatus, "status"> & { status: RefreshStatus["status"] | "reconciling"; kind: "client.enabled.set"; client_result?: ClientEnabledResult };
export type ClientCreateRequest = RefreshRequest & { tunnel_id: string; client_id: string; name: string };
export type ClientDeleteRequest = RefreshRequest & { tunnel_id: string; client_id: string; confirmed: true };
export type ClientCreateResult = { committed_desired_generation: number; tunnel_id: string; client_id: string; name: string };
export type ClientDeleteResult = { committed_desired_generation: number; tunnel_id: string; client_id: string; deleted: true };
export type ClientCRUDOperationStatus = Omit<RefreshStatus, "status"> & {
  status: RefreshStatus["status"] | "reconciling";
  kind: "client.create" | "client.delete";
  create_result?: ClientCreateResult;
  delete_result?: ClientDeleteResult;
};

export type ClientConfigExportRequest = { expected_state_epoch: string; expected_binding_epoch: number; expected_desired_generation: number; tunnel_id: string; client_id: string; expected_tunnel_revision: number };
export type ClientConfigExport = { export_id: string; node_id: string; tunnel_id: string; client_id: string; expires_at: string };
