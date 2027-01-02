# Transparent UDP relay

The client connects to the relay endpoint. The relay forwards encrypted datagrams to an existing tunnel on the exit server. The tunnel decrypts the traffic and uses its configured egress, either direct or through WARP. One relay can serve multiple clients on the same tunnel.

UDP Relay checks passed on Ubuntu 24.04 and 26.04 LTS (x86_64) with Docker Compose v2. On CentOS Stream 9 (ARM64, SELinux Enforcing), checks covered only legacy UDP forwarding and the `:Z` mount label; the AWG health check did not pass. The exit server keeps the existing AWG-Forge platform support.

The shared manager requires SELinux permissive or disabled; the installer rejects shared relay apply and migration apply when `getenforce` reports `Enforcing`. Legacy relay runtime mounts retain the `:Z` SELinux label when SELinux is present.

One shared manager container serves all newly installed relay IDs on a host. Each ID has its own public UDP port, destination and status. Existing per-ID Compose projects (legacy relays) can run alongside the shared manager until you migrate them.

## Setup

1. In the panel, open **Tunnels**, select a tunnel, and open **UDP relays**. Choose **Add relay** and enter its public address. The panel fills in the tunnel port and configured endpoint. You can enter a different DNS name or IPv4 address reachable from the relay. AWG-Forge uses the tunnel's listen port as the destination port. Leave the name blank to use the public address.
2. Copy the install command and run it on the relay host. The installer offers to install Docker Engine, Compose v2 and missing host tools and reuses a working Docker installation. Enable `net.ipv4.ip_forward` on the relay host. Allow inbound UDP on the relay port in your provider firewall and allow the relay to reach the tunnel's UDP port.
3. When creating or editing a client, choose a relay in **Connect via**. **Direct** uses the tunnel endpoint. Export the configuration and import it on the device. After changing the relay address or port, distribute updated configurations to affected clients.

Use an IPv4 DNS record for the relay hostname. The installer takes the local address and interface from the route to the exit server. Inbound UDP must reach that address and interface. For a fixed IPv4 destination, run the installer again if the route changes. For a DNS destination, the relay resolves IPv4 locally at startup and refreshes it every minute. It keeps the current address while it remains in the DNS answer, and retains the current rules if resolution temporarily fails.

## Commands on the relay host

The panel command downloads the installer from `master` as `awg-forge-install.sh` and runs it with the relay's exact ID and settings. Use the current installer for maintenance commands. A cached legacy installer uses the old per-ID layout.

```bash
curl -fsSL https://raw.githubusercontent.com/astronaut808/awg-forge/master/install.sh -o awg-forge-install.sh &&
  sudo bash ./awg-forge-install.sh relay --version v0.22.0 --id 0123456789abcdef --listen-port 30001 --target exit.example.com:51820
```

Copy the ID from **Tunnels → UDP relays → Installation**. Replace `0123456789abcdef` in the examples with the exact value after `--id`.

Panels v0.21.0 and v0.21.1 download a tagged installer. To use their commands with the shared manager, save the current installer from `master` under a separate name in a private directory. Run it with `relay` and the arguments from the panel. Use that same file for maintenance, since the original panel command overwrites `awg-forge-install.sh`.

For a shared relay, `--version` identifies the compatible panel release. This installer accepts v0.21.0 through v0.21.5 and v0.22.0. The first shared ID installs manager v0.22.0. The installer reads `relay-manager-linux-amd64.json` from that GitHub release, checks the version and the official GHCR repository, then pulls the image by its SHA-256 digest. Applying or reapplying a shared ID keeps the recorded digest and image ID. Explicit upgrades use the same release manifest check.

Panels v0.21.2 through v0.21.5 download the installer from `master`. Before the release manifest is published, a direct HTTP 404 from GitHub allows these panels to install a free ID as a legacy relay with the panel's image version on a host without a manager installation or its metadata. The installer prints a warning. A redirected 404, any other download error or an invalid manifest stops installation. This exception applies only to those four panel versions and only to a new ID. Migration and upgrades require the manifest.

For an existing legacy ID, `--version` selects its own image from v0.21.0 through v0.21.5. Migrate the ID before using a newer panel's command.

```bash
sudo bash ./awg-forge-install.sh relay list
sudo bash ./awg-forge-install.sh relay status
sudo bash ./awg-forge-install.sh relay status --id 0123456789abcdef
sudo bash ./awg-forge-install.sh relay diagnose --id 0123456789abcdef
```

`list` shows local shared and legacy IDs and their ports, destinations and statuses when available. `status` checks the manager without an ID and a single relay with an ID. `diagnose` reports diagnostic information for the specified ID.

`ACTIVE` indicates a successful local check. `DEGRADED` indicates a warning, for example when a DNS failure leaves the last verified mapping in use. `ERROR` indicates a failed local check. `RECOVERY_REQUIRED` calls for recovery before changing the ID. `OFFLINE` indicates that a live status is unavailable and rules may still exist on the host. If Docker is inaccessible, the installer reports `DOCKER_UNAVAILABLE` and may show on-disk entries as `UNVERIFIED`. Use the panel's AWG handshake and a client traffic test to verify forwarding and egress.

If installation reports a UDP port conflict, check the host listeners and `relay list`, then change the public port for the same ID in the panel and run its updated install command. Repeat the command after changing the destination address as well. If the public endpoint changed, export fresh configurations only for clients assigned to that ID. A change to the destination alone leaves their client endpoint intact.

The Linux kernel forwards packets using managed iptables rules. Keep the UDP port free and check the host's firewall rules, including third-party chains. Managed forwarding rules are appended to `FORWARD`, so earlier rules take precedence.

## Remove a relay

1. Reassign its clients and export updated configurations for the affected clients.
2. Run the exact removal command from **Installation** on the relay host. Check the exit code immediately after running it.

```bash
sudo bash ./awg-forge-install.sh relay remove --id 0123456789abcdef
printf 'exit=%s\n' "$?"
```

3. If the command returned `exit=0` and printed `RELAY_REMOVED id=0123456789abcdef cleanup=verified mode=online` for the expected ID, open **Delete relay**, paste the full result line, and confirm the exit code. Verified cleanup with `mode=offline` also qualifies. Keep the panel record if the result is unknown, the ID differs, or the command failed.

If you lost the result of a legacy removal, repeat `relay remove --id ID`. The installer saves a private record of verified cleanup outside the relay directory. A retry checks the ID, ownership, Docker project and firewall rules before confirming removal. Reusing the ID invalidates the old record. Docker and `iptables-save` must be available.

If the install command was never run for this ID, choose that separate confirmation after reassigning its clients. An attempted installation with an unknown result requires host verification. Remove a tunnel's relay records before changing its listen port or deleting the tunnel.

## Recover, migrate or update the manager

After resolving the reported cause of `RECOVERY_REQUIRED`, recover the affected ID and check its status again. An interrupted manager upgrade blocks changes until you run `relay recover` without `--id`.

```bash
sudo bash ./awg-forge-install.sh relay recover --id 0123456789abcdef
```

To move a legacy ID to the shared manager, first run a dry run. Migration requires `iptables-save` and `ss`. Stopping a running legacy container during migration requires cgroup v2 with access to its `cgroup.kill` file. Review the target and public port. Copy the hash from the `PLAN` line and use it in place of `HASH`. If the installer reports `STALE_PLAN`, run the dry run again. A migration can briefly interrupt forwarding for the affected ID.

```bash
sudo bash ./awg-forge-install.sh relay migrate --id 0123456789abcdef
sudo bash ./awg-forge-install.sh relay migrate --id 0123456789abcdef --apply --plan HASH
```

Use `--to legacy` for both steps to move a previously migrated ID back using its retained legacy configuration. The reverse dry run produces its own hash. After migration, verify the AWG handshake and client traffic. Clients can keep their existing configurations when the endpoint stays the same.

```bash
sudo bash ./awg-forge-install.sh relay migrate --id 0123456789abcdef --to legacy
sudo bash ./awg-forge-install.sh relay migrate --id 0123456789abcdef --to legacy --apply --plan HASH
```

Update the shared manager separately during a maintenance window. Use a release supported by the installer in place of `VERSION`. Rollback requires a retained compatible previous image. Both commands operate on the shared manager across all its IDs.

```bash
sudo bash ./awg-forge-install.sh relay upgrade --version VERSION
sudo bash ./awg-forge-install.sh relay rollback
```

## Troubleshooting traffic and the exit server

The panel's check sends an AWG handshake through the relay from the exit server. Its result and the time of the last successful check cover the round trip between the servers. Check traffic from the client's network to verify access from that network and Internet egress.

For a legacy relay running v0.21.2 or later, generate traffic while running `relay diagnose`. It can report a possible return-path mismatch when it finds an unanswered forwarded flow and a separate unanswered flow from another IP to the same translated UDP port and conntrack zone. For a shared relay, `relay diagnose` reports its local state.

For an exit with multiple IPv4 addresses, upgrade the **exit server** to v0.21.2 or later. Its bundled userspace runtime keeps the receiving address with Linux UDP GRO enabled, so it can reply from that address. If you have rolled the exit back to v0.21.1, you can temporarily set the destination to its primary IPv4 if the tunnel listens there. Run the updated install command, then verify the AWG handshake and traffic in both directions.

For a manual exit-server rollback to v0.20.0, stop the server and save a separate copy of its v4 data directory. Restore the v3 backup made before upgrading, then start v0.20.0. Starting v0.20.0 on the v4 data directory can discard relay settings and client assignments. You can also install v0.20.0 with a fresh data directory and recreate the tunnels and clients. Reimport direct client configurations and remove the relay from its host if it is no longer needed. See [backup and restore](diagnostics.md#encrypted-backup--restore).
