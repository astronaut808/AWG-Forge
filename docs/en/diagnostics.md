# Diagnostics and Troubleshooting

## Doctor

Run:

```bash
docker exec awg-forge awg-forge doctor
```

Doctor output is grouped by diagnostic category: system, security, database, network, firewall, tunnels, clients, and WARP.

Doctor checks:

- root/capabilities;
- `/dev/net/tun`;
- `awg`, `awg-quick`, `amneziawg-go`;
- `iptables`, `ip`, `nf_tables`;
- session cookie security policy;
- Web UI TLS mode, manual or cached ACME certificate validity, and trusted proxy configuration;
- optional database mode, schema, and journal mode;
- exceeded client traffic limits when SQLite is enabled;
- IPv4 forwarding;
- external interface;
- IPv4 egress route and `EXTERNAL_INTERFACE` match;
- `rp_filter` for host/default/external/tunnel interfaces;
- config directory permissions;
- WARP config, runtime link, and policy rules for WARP-enabled tunnels;
- UDP listen ports;
- UDP listener inspection through `ss`;
- Docker published UDP port ranges;
- rendered server configs;
- runtime config `/etc/amnezia/amneziawg/<interface>.conf`;
- `awg-quick strip` for runtime config validation;
- runtime tunnel links;
- runtime `awg show` listen ports;
- NAT/FORWARD firewall rules;
- runtime peers;
- stale client configs;
- handshakes and transfer counters.

## AmneziaWG and WARP Diagnostics

Use the checks below to distinguish three observable states: no incoming UDP packet, no handshake after a packet arrives, and no egress after a handshake.

WARP egress is applied on the server after traffic reaches the VPS. It does not change the AmneziaWG endpoint configured on the client. Cloudflare's proxied DNS mode does not proxy arbitrary UDP; use a DNS-only record for an AmneziaWG endpoint.

Do not paste private keys or complete client configs into diagnostics reports.

### UDP Does Not Reach the Server

On the server, capture only the tunnel port while reproducing one connection attempt:

```bash
sudo tcpdump -ni "${EXTERNAL_INTERFACE:?Set EXTERNAL_INTERFACE first}" "udp dst port ${LISTEN_PORT:?Set LISTEN_PORT first}"
```

If no packets arrive on the selected interface:

- compare the endpoint DNS result with the expected VPS IP;
- ensure the endpoint DNS record is not Cloudflare-proxied;
- check the provider security group when one is configured;
- verify the port and endpoint in a freshly downloaded client `.conf`;
- repeat from another network and record the result.

### UDP Arrives but There Is No Handshake

After packets are visible on the external interface, confirm that the service receives them:

```bash
docker exec awg-forge ss -lunp
docker inspect awg-forge --format '{{.HostConfig.NetworkMode}}'
docker port awg-forge
```

`docker port` is relevant only for bridge networking. Then run:

```bash
docker exec awg-forge awg-forge doctor
```

Doctor reports runtime peers, handshakes, and transfer counters without exposing protocol secrets. Do not publish raw `awg show` output without redaction: AWG 3.x output includes `HeaderProtectionKey`, while `awg show <interface> dump` can also contain the interface private key and preshared keys. AWG-Forge is the source for the selected profile, stale-config status, and whether a fresh client config is needed after client-facing tunnel changes. For AmneziaWG 2.0, use the `.conf` import fallback when the target client has compatibility limitations.

Record the network, time, client version, and packet-capture result before changing settings.

### Handshake Exists but Internet Does Not Work

Follow [No Internet Through VPN](#no-internet-through-vpn) and compare the tunnel counters with the managed `FORWARD` and `POSTROUTING` counters.

If WARP egress is selected, Doctor also checks the WARP runtime and policy rules.

### Only Some Networks Fail

Use the same client, fresh config, endpoint, and time window on a working and failing network. Record the observed state:

- DNS resolution;
- UDP reaching the VPS;
- handshake completion;
- a later egress failure; or
- degradation after sustained traffic.

### WARP Is Enabled but the Endpoint Is Unreachable

WARP begins after the client's encrypted tunnel has reached the VPS. Check the client-to-VPS path first; WARP diagnostics are relevant after a handshake is possible.

## Support Bundle

Support bundles are meant for sharing diagnostics without private keys or full configs.

In the UI, open `Maintenance` -> `Support` to download a `.zip`.

In Docker:

```bash
docker exec awg-forge awg-forge support-bundle
```

With an explicit file name:

```bash
docker exec awg-forge awg-forge support-bundle /tmp/awg-forge-support.zip
docker cp awg-forge:/tmp/awg-forge-support.zip .
```

The bundle includes:

- redacted config/state summary;
- Doctor results;
- database status metadata when the optional operational database is configured;
- runtime `ip` and `iptables` output; peer, handshake, and transfer diagnostics come from the redacted Doctor report;
- config directory inventory without `.conf` contents.

The bundle should not include:

- private keys;
- preshared keys;
- password;
- session secret;
- rendered server/client configs;
- import keys, `vpn://` links, QR payloads, or packed AmneziaVPN QR strings;
- database table rows;
- raw protocol parameter values.

The bundle also includes `audit-log.redacted.jsonl`: recent audit events with secret-looking fields already redacted.

## Audit Log

The audit log helps reconstruct the event timeline: a client was created, tunnel settings changed, a fresh config was downloaded, firewall repair ran, backup was created, or an apply error happened.

Commands:

```bash
docker exec awg-forge awg-forge logs
docker exec awg-forge awg-forge logs --tail 200
docker exec awg-forge awg-forge logs --level warn
docker exec awg-forge awg-forge logs --event tunnel.settings.updated
docker exec awg-forge awg-forge logs --json
```

The audit log lives at `CONFIG_DIR/audit.log`, defaults to `/etc/awg-forge/audit.log`, uses `0600`, and rotates locally.

For current service failures, inspect runtime JSON logs separately:

```bash
docker compose logs --tail 200 awg-forge
docker compose logs --no-log-prefix awg-forge | jq 'select(.level == "ERROR" or .level == "WARN")'
```

Do not publish raw container logs. They are redacted, but may still expose operational metadata such as tunnel identifiers and interface names.

When troubleshooting “connected but no internet”, useful events include:

- `tunnel.settings.updated`;
- `tunnel.protocol.updated`;
- `client.config.downloaded`;
- `tunnel.apply.failed`;
- `firewall.repaired`;
- `doctor.completed`.

## Encrypted Backup / Restore

This release reads v3 and v4 backups and creates v5 backups. Keep a backup made before upgrading if you may need to downgrade: older releases do not accept the v5 state and backup schema.

Backups contain private keys and client configurations. Keep the archive and its password private. In Bash, read the password without echoing it or writing it into the command history.

```bash
IFS= read -rsp 'Backup password: ' BACKUP_PASSWORD
printf '\n'
export BACKUP_PASSWORD
```

Verify the backup with the same password while the server is running:

```bash
cp ./<backup-file>.afbackup ./data/backup.afbackup
docker exec -e BACKUP_PASSWORD='long-random-backup-password' awg-forge awg-forge restore verify /etc/awg-forge/backup.afbackup
```

Actual restore is an offline operation. Stop the server, run restore in a
one-shot container with the same mounted data directory, and start the server
again:

```bash
docker compose stop awg-forge
docker compose run --rm -e BACKUP_PASSWORD='long-random-backup-password' awg-forge restore /etc/awg-forge/backup.afbackup
docker compose up -d awg-forge
```

The server holds the state-directory lock while running, so an online restore
fails before reading or changing the current state. `docker exec` can only see
the target container filesystem; placing the archive in the mounted `./data`
directory also makes it available to the one-shot restore container.

`restore verify` decrypts and validates the backup, renders server and client configs in memory, and prints a redacted summary. It does not write to the config directory, create a pre-restore backup, restart tunnels, or change runtime state.

```bash
test -f "$backup_file" &&
  docker compose stop awg-forge &&
  docker compose run --rm --no-deps -T -e BACKUP_PASSWORD \
    --volume "$backup_file:/tmp/backup.afbackup:ro" \
    awg-forge restore /tmp/backup.afbackup &&
  docker compose up -d awg-forge
unset BACKUP_PASSWORD
```

For a local binary, stop the running process before restoring. Use the same `BACKUP_PASSWORD` environment variable with `awg-forge backup`, `awg-forge restore verify`, and `awg-forge restore`.

In the UI, open `Maintenance` → `Backup and restore` to verify an `.afbackup` without applying it. Verification prints a redacted summary and leaves the tunnel configuration unchanged.

Before replacing the current config directory, restore keeps an encrypted pre-restore backup in `backups/` inside the restored config directory.
Existing `backups/` archives and the configured audit log with its rotations
are preserved. Other files under `CONFIG_DIR` are replaced; keep unrelated
files outside this application-owned directory. If a custom audit path shares
a top-level directory with restored data, move it to a separate private
directory before restore.

Controller backups also contain `controller-auth.keys` and a consistent SQLite
snapshot. Restore is allowed only onto the stopped installation with the same
`controller_id`. Keep the archive outside `CONFIG_DIR`; for Docker, mount the
host copy at a separate path in the one-shot container. Preserve any external
`DATABASE_PATH` mount and environment setting for that container.
If a disabled control identity has been prepared, the encrypted archive also
contains the private keys and certificates of the exact CA and server
generations referenced by state. Restore keeps the identity disabled. An expired
identity remains recoverable, but cannot be used for control TLS until a future
explicit renewal. This checkpoint has no control listener.
If the currently committed identity files are damaged, restore stops before
changing files because it cannot create a verified pre-restore backup. Keep the
valid encrypted archive and inspect or repair the current files offline; do not
remove a restore marker to work around a failed restore.

```bash
docker compose stop awg-forge
docker compose run --rm -v "$PWD/<backup-file>.afbackup:/restore/controller.afbackup:ro" -e BACKUP_PASSWORD='long-random-backup-password' awg-forge restore /restore/controller.afbackup
```

Restore invalidates browser sessions and recovery codes and disables the
restored administrator. It also revokes every restored node certificate and
binding, preserving their registry history. This applies to recent archives,
repeated restores and pre-restore backups. Administrator recovery does not
restore node access; nodes require [offline local recovery and fresh enrollment](security.md#offline-node-recovery).
Archive verification checks the
registry against its schema, controller identity and archived CA before changing
target files. Inconsistent archives are rejected.

Before starting `serve`, run the offline root
`controller recover-admin` command described in [Usage](usage.md), save the new
TOTP secret and recovery codes, then start the service. A controller archive
cannot create a second controller installation or replace a different
`controller_id`.

While `.restore-pending.json` exists, it blocks server startup, administrator
recovery, and new backups. A failure during final marker removal may leave the
marker absent, but browser and node credentials have already been durably
invalidated. Any reported restore failure requires offline inspection; keep
the server stopped. Preserve the archive and any `.restore-old-*` or external `.awg-restore-old-db-*` staging
directories for offline inspection and recovery; never remove the marker merely
to force startup.

Managed-node identity is preserved automatically only for an exact in-place
identity match. Restoring a managed backup onto a new or different installation,
or restoring a standalone backup over a managed installation, fails closed. To
keep the local tunnels and clients while removing the controller binding, run
the restore explicitly as local root:

```bash
docker compose stop awg-forge
docker compose run --rm -e BACKUP_PASSWORD='long-random-backup-password' awg-forge restore --detach-managed-node /etc/awg-forge/backup.afbackup
docker compose up -d awg-forge
```

This option does not enroll or rebind the restored installation. Use explicit
`node enroll` after detach; recovery of an existing binding uses the
[offline recovery workflow](security.md#offline-node-recovery).

A byte-for-byte copy of the complete data directory also copies the managed
node key and identity metadata, so it cannot be recognized locally as a clone.
Do not start both copies. Keep the clone offline and use detached restore before
reuse. The controller fences competing process starts, but cannot identify a
complete clone reliably; revoke copied credentials on the former controller
separately when applicable.

If restore installs the new configuration and then cannot remove the staging directory, it succeeds and prints a warning with the directory path. Check the restored service before removing the remaining files.

If staging fails, restore returns entries already moved to their original locations. A failed rollback leaves the remaining original files in `.restore-pending/old/` and blocks retries. Keep the service stopped and preserve the entire configuration directory before manual recovery. Older `.restore-old-*` recovery directories also block a new restore. Delete recovery directories only after checking the recovered state. Private directories use `0700` and restored files use `0600`.

Restore checks:

- password and ciphertext integrity;
- `metadata.json`;
- schema version;
- file checksums;
- valid `state.json`;
- server config rendering.

Restore does not apply runtime automatically. Starting the server afterwards
loads the restored desired state and TLS assets. Standalone and managed-node
backups omit SQLite operational history; controller backups include a consistent
SQLite snapshot with authentication and the node registry. With `APPLY_CONFIG=true`, startup
applies enabled tunnels and then reconciles WARP. `awg-forge tunnel restart`
restarts only the first tunnel and does not reload the running service's
settings or reconcile WARP. After startup, repair managed firewall rules and
check the system:

```bash
docker exec awg-forge awg-forge firewall repair
docker exec awg-forge awg-forge doctor
```

## Firewall Check / Repair

`doctor` reports missing or duplicate managed firewall rules. To check manually:

```bash
docker exec awg-forge awg-forge firewall check
```

To restore managed rules:

```bash
docker exec awg-forge awg-forge firewall repair
```

Repair only reconciles expected awg-forge rules for enabled tunnels:

- `nat POSTROUTING MASQUERADE` for the tunnel subnet;
- `INPUT udp --dport <port> ACCEPT`;
- stateful forwarding from the tunnel subnet through its selected WAN or WARP egress;
- return forwarding from that egress to the tunnel subnet only for `ESTABLISHED,RELATED` connections.

Every current managed rule is tagged with an `awg-forge-<tunnel-id>-...` comment. Repair removes duplicates only for those tagged rules and adds missing rules; it does not touch unrelated firewall rules. Disabled tunnels do not receive new rules.

On apply after an upgrade, AWG-Forge installs the scoped rules, then removes exact older broad `FORWARD -i/-o <interface> ACCEPT` rules for that tunnel. It recognizes its own legacy runtime directives and any matching residual host rules; unrelated firewall rules are not removed. Routing to private networks reachable through the selected egress remains an operator firewall and routing decision.

When `APPLY_CONFIG=false`, `firewall check/repair` does not change anything and reports a warning.

In the UI, run `Maintenance` -> `Doctor`. When Doctor reports a repairable managed-firewall issue and `APPLY_CONFIG=true`, it offers `Repair firewall` in the diagnostic result.

## Client Status In UI

The client list shows basic runtime status without a separate diagnostics dialog:

- `active now`: the client had a recent handshake;
- `seen recently`: the client connected before, but may not be active now;
- `never seen`: no handshake has been observed yet;
- `last seen`, `received`, and `sent`: latest handshake time and runtime counters from the server side.

For deeper diagnostics, use `Maintenance` -> `Doctor`, `Support bundle`, and the CLI commands below.

## Check IPv4 Egress

After importing a client config:

```bash
curl -4 https://ifconfig.co
```

The response should show the server egress IP.

## No Internet Through VPN

Check the egress interface:

```bash
ip route get 1.1.1.1
```

If the output includes `dev ens3`, use:

```env
EXTERNAL_INTERFACE=ens3
```

Then:

- run `docker exec awg-forge awg-forge doctor`;
- check IPv4 forwarding;
- check host firewall/UFW;
- in bridge mode, check that the tunnel UDP port is published;
- issue a fresh client config from `Actions` → `Connect` if tunnel settings or protocol params changed.

If `doctor` reports:

```text
runtime <tunnel>/awg: <interface> link exists, but awg cannot access it: Protocol not supported
```

the Linux interface exists, but the AmneziaWG runtime cannot read it as an AWG interface. This usually means a stale or broken runtime link after a failed apply, tool version change, or manual runtime experiment. Restart the tunnel from the UI or CLI:

```bash
docker exec awg-forge awg-forge tunnel restart
docker exec awg-forge awg-forge doctor
```

If restart does not help, use Doctor and `ip link show` to confirm the exact AWG tunnel interface before removing a stale link. With host networking, commands in the container can delete interfaces on the host. Only remove the verified tunnel interface. Restart that tunnel from its page in the UI.

If `doctor` reports an `external route` mismatch, NAT may be configured for the wrong interface. Check `ip route get 1.1.1.1` and update `EXTERNAL_INTERFACE`.

If `rp_filter` is in strict mode (`1`), reverse path filtering may drop VPN traffic on hosts with non-standard routing or additional firewall/router rules. In a simple host-networking setup it is rarely the first cause, but the WARN is useful on more complex networks.

If the client row shows `received` increasing while `sent` stays at `0 B`, and counters in:

```bash
docker exec awg-forge iptables -L FORWARD -v -n
docker exec awg-forge iptables -t nat -L POSTROUTING -v -n
```

do not increase for the tunnel subnet/interface, traffic did not reach the forwarding/NAT layer. Check the Doctor peer/handshake results, stale links, fresh client config, and the correct protocol profile.

## UI Unavailable

Check:

- SSH tunnel;
- `WEBUI_HOST=127.0.0.1`;
- `WEBUI_PORT=51821`;
- `docker compose logs -f`.

## TUN Unavailable

Check that the host has:

```bash
ls -l /dev/net/tun
```

Compose should include:

```yaml
devices:
  - /dev/net/tun:/dev/net/tun
```

## iptables backend

Doctor expects the `nf_tables` backend:

```bash
iptables -V
```

The output should include `nf_tables`.

## Port Already In Use

If a UDP port is already in use:

- choose another tunnel port;
- or stop the process/interface currently listening on that port.
