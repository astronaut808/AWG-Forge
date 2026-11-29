# Setup

## Before You Start

These manual steps are for a fresh Linux x86_64 installation with Docker Engine,
the Compose plugin, Git, and `/dev/net/tun` available. Run Docker commands as a user
with Docker access. For dependency preparation and SELinux volume labels, see
[Quick install](quick-install.md).

Prepare the working directory and private files:

```bash
git clone https://github.com/astronaut808/awg-forge.git
cd awg-forge
umask 077
cp .env.example .env
mkdir -m 700 data
```

Before continuing, edit `.env`: replace `PASSWORD` and `SESSION_SECRET` with
independent random values, and set `EXTERNAL_INTERFACE` to the host's WAN
interface. Keep the file private. The example enables SQLite; the migration step
below initializes it before startup. See [Configuration](configuration.md) for
TLS, WARP, and other runtime settings.

Choose one networking mode below: host networking or bridge networking.

## Host Networking

Host networking is the recommended production mode for awg-forge. In this mode, tunnels created in the UI can use any free UDP ports without changing Docker port mappings.

After preparing `.env`, initialize the first tunnel and start the service:

```bash
curl -fsSL https://raw.githubusercontent.com/astronaut808/awg-forge/master/install.sh -o install.sh
chmod +x install.sh
sudo ./install.sh
```

More details: [Quick install](quick-install.md).

For a new installation, prepare the environment file and data directory.

```bash
(umask 077; cp -n .env.example .env; mkdir -p data)
```

Before starting the service, replace the example `PASSWORD` in `.env` with a strong password. Set a randomly generated `SESSION_SECRET` or remove the example value so the service generates one. Keep `.env` readable only by the account managing Compose.

```bash
docker compose run --rm --no-deps awg-forge init \
  --server-name MyServer \
  --server-host vpn.example.com \
  --external-interface eth0 \
  --profile awg_2_0 \
  --tunnel-name awg20 \
  --listen-port 51830 \
  --ipv4-subnet 10.20.0.0/24
docker compose run --rm --no-deps awg-forge db migrate
docker compose up -d
```

Replace the example name, host, interface, port, and subnet before running `init`; omit `--server-name` if you do not want a name. Also set `EXTERNAL_INTERFACE` in `.env` to the host's WAN interface, matching `--external-interface`; the running service uses `.env` for this setting. The command creates the first persistent tunnel in `data/state.json`; changing legacy tunnel variables in `.env` afterwards does not update it.

By default the Web UI listens on `127.0.0.1:51821`. Access it through an SSH tunnel:

```bash
ssh -L 51821:127.0.0.1:51821 user@server
```

Then open:

```text
http://127.0.0.1:51821
```

When using `network_mode: host`, do not add `ports:` to `docker-compose.yml`.

## Bridge Networking

Bridge networking can work, but UDP ports must be published before the container starts. Since awg-forge lets you create tunnels in the UI, publish a fixed UDP range and create tunnels only inside that range.

`docker-compose.bridge.yml` uses the same `.env` and `data/` setup described above.

```bash
docker compose -f docker-compose.bridge.yml run --rm --no-deps awg-forge init \
  --server-name MyServer \
  --server-host vpn.example.com \
  --external-interface eth0 \
  --profile awg_2_0 \
  --tunnel-name awg20 \
  --listen-port 51830 \
  --ipv4-subnet 10.20.0.0/24
docker compose -f docker-compose.bridge.yml run --rm --no-deps awg-forge db migrate
docker compose -f docker-compose.bridge.yml up -d
```

For bridge networking, choose a `--listen-port` from the published UDP range.

The bridge example publishes:

- Web UI: `127.0.0.1:51821:51821/tcp`;
- tunnel UDP ports: `51820-51840:51820-51840/udp`.

This example is for loopback HTTP or SSH-tunnel access. To use built-in `acme-domain` or `acme-ip` TLS in bridge mode, also publish the HTTP-01 listener and allow TCP/80 through the host firewall and provider security group:

```yaml
ports:
  - "80:80/tcp"
```

TCP/80 is used only for ACME validation; the Web UI remains on `WEBUI_PORT`.

In bridge mode, keep tunnel listen ports inside `51820-51840` unless you update the compose file and recreate the container.

Set:

```env
PUBLISHED_UDP_PORTS=51820-51840
TUNNEL_UDP_PORT_RANGE=51820-51840
```

Automatic selection uses only the overlap between `TUNNEL_UDP_PORT_RANGE` and `PUBLISHED_UDP_PORTS`. The example keeps the existing published range for backward compatibility.

## Startup Check

```bash
docker compose ps
docker exec awg-forge awg-forge doctor
```

If the UI is unavailable, check:

- SSH tunnel;
- `WEBUI_HOST`;
- `WEBUI_PORT`;
- `docker compose logs -f`.
