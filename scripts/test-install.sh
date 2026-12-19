#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$repo_root/install.sh"

test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT
cd "$test_dir"

if existing_install_found; then
  printf 'FAIL clean directory was detected as an existing install\n' >&2
  exit 1
fi

(
  uname() { if [[ "$1" == -m ]]; then printf x86_64; else printf Linux; fi; }
  require_tty() { :; }
  lock_installation() { :; }
  ensure_host_dependencies() { [[ "$1" == server ]]; }
  compose_cmd() { printf 'docker compose'; }
  cleanup_stale_interfaces() { touch "$test_dir/checked-stale-interfaces"; exit 0; }
  AWG_FORGE_HOME="$test_dir" main
  [[ -f "$test_dir/checked-stale-interfaces" ]]
)

printf 'OK   clean install continues past existing-install detection\n'

(
  prompt() { printf '%s' "${profile_choice:-$2}"; }

  profile_choice=""
  [[ "$(choose_install_profile 2>"$test_dir/profile-menu")" == "awg_2_0" ]]
  grep -Eq '^4\) AmneziaWG 3\.x \(experimental' "$test_dir/profile-menu"
  profile_choice=4
  profile="$(choose_install_profile 2>/dev/null)"
  [[ "$profile" == "awg_3" ]]
  [[ "$(profile_default_name "$profile")" == "awg3" ]]
  [[ "$(profile_default_port "$profile")" == "51840" ]]
  [[ "$(profile_default_subnet "$profile")" == "10.30.0.0/24" ]]
  printf 'OK   fresh install offers AWG 3.x and defaults to AWG 2.0\n'
)

touch "$ENV_FILE"
if ! existing_install_found; then
  printf 'FAIL existing install was not detected\n' >&2
  exit 1
fi

(
  prompt() { read -r answer || return 1; printf '%s' "$answer"; }
  choose_install_action <<< $'invalid\n3'
  [[ "$INSTALL_ACTION" == upgrade ]]
  attempts=0
  warn() { attempts=$((attempts + 1)); [[ "$attempts" -lt 2 ]] || exit 1; }
  if choose_install_action </dev/null; then exit 1; fi
  [[ "$attempts" == 0 ]]
)
printf 'OK   menu handles retry and EOF\n'

prompt() {
  printf '1'
}

choose_install_action

printf 'OK   existing install still reaches the action selection\n'

(
  reinstall_dir="$test_dir/full-reinstall"
  mkdir -p "$reinstall_dir/data"
  cd "$reinstall_dir"
  : > .env
  : > docker-compose.yml
  confirm() { return 0; }
  prompt() { printf '2'; }
  cleanup_existing_runtime() { :; }
  cleanup_stale_interfaces() { touch "$reinstall_dir/checked-stale-interfaces"; }
  docker() { printf '%s\n' "$*" > "$reinstall_dir/docker-command"; }
  choose_install_action
  [[ "$INSTALL_ACTION" == reinstall ]]
  full_reinstall "docker compose"
  [[ ! -e "$reinstall_dir/checked-stale-interfaces" ]]
  [[ "$(<"$reinstall_dir/docker-command")" == "compose rm --stop --force awg-forge" ]]
  start_compose_service "docker compose"
  [[ "$(<"$reinstall_dir/docker-command")" == "compose up -d --no-deps --force-recreate awg-forge" ]]

  mkdir data
  : > .env
  : > docker-compose.yml
  docker() { return 73; }
  if full_reinstall "docker compose"; then
    printf 'FAIL   reinstall succeeded despite a Compose removal failure\n' >&2
    exit 1
  fi
  [[ -f .env && -f docker-compose.yml && -d data ]]
)

printf 'OK   full reinstall removes only the awg-forge Compose service\n'

prompt() {
  printf '3'
}
INSTALL_ACTION=fresh
choose_install_action
if [[ "$INSTALL_ACTION" != "upgrade" ]]; then
  printf 'FAIL existing install did not select upgrade\n' >&2
  exit 1
fi

printf 'OK   existing install offers the safe upgrade path\n'

rm -f "$ENV_FILE"
mkdir -p "$DATA_DIR"
write_env "127.0.0.1" "51821" "password" "secret" "eth0"
if grep -Eq '^(SERVER_HOST|TUNNEL_NAME|LISTEN_PORT|IPV4_SUBNET|DNS|ALLOWED_IPS|PERSISTENT_KEEPALIVE|MTU|PROTOCOL_PROFILE)=' "$ENV_FILE"; then
  printf 'FAIL runtime .env contains tunnel init variables\n' >&2
  exit 1
fi
if [[ -e "$DATA_DIR/bootstrap.env" ]]; then
  printf 'FAIL installer created deprecated bootstrap.env\n' >&2
  exit 1
fi

printf 'OK   runtime env is split from explicit state init\n'

if ! grep -qx 'SERVER_NAME=' "$ENV_FILE"; then
  printf 'FAIL fresh install does not include optional server name\n' >&2
  exit 1
fi
if ! validate_server_name "" || ! validate_server_name Moscow02 || validate_server_name moscow-02 || validate_server_name Москва || validate_server_name "$(printf 'a%.0s' {1..33})"; then
  printf 'FAIL installer server name validation\n' >&2
  exit 1
fi
printf 'OK   optional server name validation\n'

if ! grep -qx 'DATABASE_MODE=sqlite' "$ENV_FILE"; then
  printf 'FAIL fresh install does not enable SQLite by default\n' >&2
  exit 1
fi

printf 'OK   fresh install enables SQLite by default\n'

if ! grep -qx 'TUNNEL_UDP_PORT_RANGE=30000-49999' "$ENV_FILE"; then
  printf 'FAIL fresh install does not configure the automatic UDP port range\n' >&2
  exit 1
fi

if grep -q '^WEBUI_TLS_' "$ENV_FILE"; then
	printf 'FAIL fresh install stores TLS desired configuration in .env\n' >&2
	exit 1
fi

docker() {
  printf '%s\n' "$*" >"$test_dir/docker-command"
}
configure_tls "docker compose" off "" ""
if [[ "$(<"$test_dir/docker-command")" != "compose run --rm --no-deps awg-forge tls disable" ]]; then
  printf 'FAIL TLS bootstrap did not invoke docker compose as separate arguments\n' >&2
  exit 1
fi

configure_tls "docker compose" acme-ip "" "admin@example.com" "2001:db8::1"
if [[ "$(<"$test_dir/docker-command")" != "compose run --rm --no-deps awg-forge tls use acme-ip --ip 2001:db8::1 --email admin@example.com --accept-tos" ]]; then
  printf 'FAIL TLS bootstrap did not pass ACME IP settings as separate arguments\n' >&2
  exit 1
fi
unset -f docker

printf 'OK   fresh install configures the automatic UDP port range\n'

original_ifs="$IFS"
valid_acme_domain="$(normalize_acme_domain ' Panel.Example.com. ')"
if [[ "$valid_acme_domain" != "panel.example.com" ]]; then
  printf 'FAIL installer did not normalize a valid ACME DNS name\n' >&2
  exit 1
fi
if [[ "$IFS" != "$original_ifs" ]]; then
  printf 'FAIL installer ACME validation changed caller IFS\n' >&2
  exit 1
fi
for invalid_acme_domain in 'foo..example.com' 'foo-.example.com' '-foo.example.com' '203.0.113.4' '*.example.com'; do
  if normalize_acme_domain "$invalid_acme_domain" >/dev/null; then
    printf 'FAIL installer accepted invalid ACME DNS name: %s\n' "$invalid_acme_domain" >&2
    exit 1
  fi
done

printf 'OK   ACME DNS validation matches the managed TLS constraints\n'

mkdir -p "$DATA_DIR/tls"
printf '{"mode":"acme-domain"}\n' >"$DATA_DIR/tls/config.json"
if ! managed_acme_tls_configured; then
  printf 'FAIL installer did not detect managed ACME TLS\n' >&2
  exit 1
fi
printf '{"mode":"acme-ip"}\n' >"$DATA_DIR/tls/config.json"
if ! managed_acme_tls_configured; then
  printf 'FAIL installer did not detect managed ACME IP TLS\n' >&2
  exit 1
fi
if ! is_loopback_webui_host 127.0.0.1 || ! is_loopback_webui_host localhost || is_loopback_webui_host 0.0.0.0; then
  printf 'FAIL installer did not classify Web UI bind addresses correctly\n' >&2
  exit 1
fi
if [[ "$(acme_ip_default_webui_host 203.0.113.4)" != "0.0.0.0" ]] || [[ "$(acme_ip_default_webui_host 2001:db8::4)" != "::" ]]; then
  printf 'FAIL installer did not select the ACME IP wildcard bind by address family\n' >&2
  exit 1
fi
if ! acme_ip_webui_host_matches 203.0.113.4 0.0.0.0 || ! acme_ip_webui_host_matches 203.0.113.4 203.0.113.4 || acme_ip_webui_host_matches 203.0.113.4 ::; then
  printf 'FAIL installer did not validate IPv4 ACME IP binds\n' >&2
  exit 1
fi
if ! acme_ip_webui_host_matches 2001:db8::4 :: || ! acme_ip_webui_host_matches 2001:db8::4 2001:db8::4 || acme_ip_webui_host_matches 2001:db8::4 0.0.0.0; then
  printf 'FAIL installer did not validate IPv6 ACME IP binds\n' >&2
  exit 1
fi
rm -rf "$DATA_DIR/tls"

printf 'OK   installer detects managed ACME before restricting Web UI access\n'

mkdir -p "$DATA_DIR/tls"
printf '{"mode":"acme-domain"}\n' >"$DATA_DIR/tls/config.json"
next_steps="$(print_next_steps "panel.example.com" "0.0.0.0" "8443" "" "awg_2_0" "docker compose")"
if ! grep -q 'Open: https://panel.example.com:8443' <<<"$next_steps"; then
	printf 'FAIL installer does not print the HTTPS URL for ACME TLS\n' >&2
	exit 1
fi
printf '{"mode":"reverse-proxy"}\n' >"$DATA_DIR/tls/config.json"
next_steps="$(print_next_steps "panel.example.com" "0.0.0.0" "8443" "" "awg_2_0" "docker compose")"
if ! grep -q 'Open the HTTPS URL configured in your reverse proxy.' <<<"$next_steps"; then
	printf 'FAIL installer does not defer reverse-proxy URLs to proxy configuration\n' >&2
	exit 1
fi
printf '{"mode":"acme-ip","acme_ip":"2001:db8::1"}\n' >"$DATA_DIR/tls/config.json"
next_steps="$(print_next_steps "panel.example.com" "0.0.0.0" "8443" "" "awg_2_0" "docker compose")"
if ! grep -q 'Open: https://\[2001:db8::1\]:8443' <<<"$next_steps"; then
  printf 'FAIL installer does not print a bracketed IPv6 ACME IP URL\n' >&2
  exit 1
fi
rm -rf "$DATA_DIR/tls"

printf 'OK   installer prints an access URL that matches the configured TLS mode\n'

cd "$test_dir"
next_steps="$(print_next_steps "panel.example.com" "127.0.0.1" "51821" "generated-password" "awg_2_0" "docker compose")"
physical_test_dir="$(pwd -P)"
if ! grep -Fq "Password file: $physical_test_dir/.env" <<<"$next_steps"; then
  printf 'FAIL installer does not print an absolute password file path\n' >&2
  exit 1
fi

printf 'OK   installer prints an absolute password file path\n'

(
  ss_output="$test_dir/ss-output"
  ss() { cat "$ss_output"; }
  awk 'BEGIN { for (i = 0; i < 10000; i++) print "LISTEN 0 128 127.0.0.1:51821 0.0.0.0:*" }' >"$ss_output"
  if ! port_in_use_tcp 51821 || ! port_in_use_udp 51821; then
    printf 'FAIL a large socket listing was treated as a free port\n' >&2
    exit 1
  fi
  : >"$ss_output"
  if port_in_use_tcp 51821 || port_in_use_udp 51821; then
    printf 'FAIL empty socket listing was treated as an occupied port\n' >&2
    exit 1
  fi
)
printf 'OK   port checks accept large socket listings and reject empty listings\n'

random_u32() {
  printf '1'
}
port_in_use_udp() {
  [[ "$1" == "30001" ]]
}
if [[ "$(random_available_udp_port "30000-30002")" != "30002" ]]; then
  printf 'FAIL automatic UDP port selection did not skip an occupied port\n' >&2
  exit 1
fi

printf 'OK   automatic UDP port selection skips occupied ports\n'
(
  running_as_root() { return 0; }
  iptables() {
    printf '%s\n' '-A PREROUTING -p udp -m udp --dport 30002 -m comment --comment "awg-forge-relay-0123456789abcdef-dnat" -j DNAT --to-destination 192.0.2.20:40123'
  }
  [[ "$(managed_relay_ports)" == ' 30002 ' ]]
  [[ "$(random_available_udp_port "30000-30002")" == 30000 ]]
)
printf 'OK   automatic UDP port selection skips relay reservations\n'

write_compose_if_missing
if ! grep -A4 '^    logging:$' "$COMPOSE_FILE" | grep -Fx '      driver: local' >/dev/null; then
  printf 'FAIL fresh managed Compose does not use bounded local logging\n' >&2
  exit 1
fi
if ! grep -A4 '^    logging:$' "$COMPOSE_FILE" | grep -Fx '        max-size: "10m"' >/dev/null; then
  printf 'FAIL fresh managed Compose does not set a log size limit\n' >&2
  exit 1
fi

printf 'OK   fresh managed Compose uses bounded runtime logging\n'

cat >"$ENV_FILE" <<'EOF'
WEBUI_HOST=127.0.0.1
WEBUI_PORT=51821
PASSWORD=existing-password
WEBUI_USERNAME=operator
SERVER_NAME=ExistingName
SESSION_SECRET=existing-secret
EXTERNAL_INTERFACE=eth0
DATABASE_MODE=sqlite
EOF
write_env "127.0.0.1" "51900" "existing-password" "existing-secret" "ens3" reconfigure
if ! grep -qx 'DATABASE_MODE=sqlite' "$ENV_FILE"; then
	printf 'FAIL reconfigure did not preserve existing operational settings\n' >&2
	exit 1
fi
if grep -q '^WEBUI_TLS_' "$ENV_FILE"; then
	printf 'FAIL reconfigure preserves obsolete TLS environment settings\n' >&2
	exit 1
fi
if ! grep -qx 'WEBUI_PORT=51900' "$ENV_FILE" || ! grep -qx 'EXTERNAL_INTERFACE=ens3' "$ENV_FILE"; then
  printf 'FAIL reconfigure did not update selected runtime settings\n' >&2
  exit 1
fi
if ! grep -qx 'WEBUI_USERNAME=operator' "$ENV_FILE" || ! grep -qx 'PASSWORD=existing-password' "$ENV_FILE" || ! grep -qx 'SESSION_SECRET=existing-secret' "$ENV_FILE"; then
  printf 'FAIL reconfigure changed existing credentials\n' >&2
  exit 1
fi

printf 'OK   reconfigure preserves operational settings\n'

if ! grep -qx 'SERVER_NAME=ExistingName' "$ENV_FILE"; then
  printf 'FAIL reconfigure changed existing server name\n' >&2
  exit 1
fi

if grep -Eq '^[[:space:]]*(TUNNEL_NAME|LISTEN_PORT|IPV4_SUBNET|DNS|ALLOWED_IPS|PERSISTENT_KEEPALIVE|MTU|PROTOCOL_PROFILE)=' "$repo_root/Dockerfile"; then
  printf 'FAIL Docker image ENV contains tunnel init variables\n' >&2
  exit 1
fi

printf 'OK   Docker image env does not contain tunnel init variables\n'

missing_docker_dir="$test_dir/must-not-exist"
INSTALL_DIR_DEFAULT="$missing_docker_dir"
AWG_FORGE_HOME="$missing_docker_dir"
uname() {
  if [[ "$1" == -m ]]; then printf x86_64; else printf Linux; fi
}
have() {
  [[ "$1" != "docker" ]]
}
require_tty() { :; }
detect_distribution() { DISTRO_ID=unsupported; DISTRO_VERSION=1; DISTRO_CODENAME=unknown; }

if (main >"$test_dir/no-docker.log" 2>&1); then
  printf 'FAIL installer succeeded without Docker\n' >&2
  exit 1
fi
if [[ -e "$missing_docker_dir" ]]; then
  printf 'FAIL installer created files before checking Docker\n' >&2
  exit 1
fi
if ! grep -q 'https://docs.docker.com/engine/install/' "$test_dir/no-docker.log"; then
  printf 'FAIL installer did not print Docker installation documentation\n' >&2
  exit 1
fi

printf 'OK   missing Docker exits before creating the install directory\n'

(
  relay_id=0123456789abcdef
  relay_dir="$test_dir/relay-recovery"
  mkdir -p "$relay_dir"
  current="$relay_dir/compose.yaml"
  next="$relay_dir/compose.next.yaml"
  old_hash="$(printf '%064d' 1)"
  new_hash="$(printf '%064d' 2)"
  live_hash="$old_hash"
  healthy=true
  image_present=true
  restore_ok=true
  : >"$current"
  : >"$next"
  docker() {
    case "$1" in
      ps) if [[ -n "$live_hash" ]]; then printf 'abcd\n'; fi ;;
      inspect) printf '%s\n' "$live_hash" ;;
      image) "$image_present" ;;
      *) return 1 ;;
    esac
  }
  relay_compose() {
    case "$2" in
      config)
        if [[ "$3" == --images ]]; then printf 'relay-fixture\n'
        elif [[ "$1" == "$current" ]]; then printf 'relay %s\n' "$old_hash"
        else printf 'relay %s\n' "$new_hash"
        fi ;;
      up) [[ "$1" == "$current" ]] && "$restore_ok" && printf 'restored\n' >>"$relay_dir/actions" ;;
      *) return 1 ;;
    esac
  }
  relay_runtime_action() {
    case "$2" in
      status) "$healthy" ;;
      remove) printf 'removed %s\n' "${1##*/}" >>"$relay_dir/actions" ;;
      *) return 1 ;;
    esac
  }
  relay_recover_update
  [[ -f "$current" && ! -e "$next" && ! -e "$relay_dir/actions" ]]

  live_hash="$new_hash"
  printf 'new\n' >"$next"
  relay_recover_update
  [[ "$(cat "$current")" == new && ! -e "$next" && ! -e "$relay_dir/actions" ]]

  live_hash=""
  healthy=false
  : >"$next"
  relay_recover_update
  [[ -f "$current" && ! -e "$next" ]]
  [[ "$(cat "$relay_dir/actions")" == $'removed compose.next.yaml\nrestored' ]]

  image_present=false
  restore_ok=false
  : >"$next"
  : >"$relay_dir/actions"
  if relay_recover_update; then
    printf 'FAIL relay recovery hid a failed restore\n' >&2
    exit 1
  fi
  [[ -f "$next" && ! -s "$relay_dir/actions" ]]
  restore_ok=true
  relay_recover_update
  [[ ! -e "$next" && "$(cat "$relay_dir/actions")" == restored ]]
)
printf 'OK   relay recovery keeps a healthy container or restores the previous configuration\n'

(
  current=compose.yaml
  next=compose.next.yaml
  replacement_log="$test_dir/relay-replacement"
  fail_stop=false
  relay_compose() {
    printf '%s\n' "$*" >>"$replacement_log"
    [[ "$2" != kill ]] || ! "$fail_stop"
  }
  relay_runtime_action() { printf '%s\n' "$*" >>"$replacement_log"; }
  relay_stop_for_replacement
  [[ "$(cat "$replacement_log")" == $'compose.yaml kill -s SIGKILL relay\ncompose.yaml down\ncompose.next.yaml remove' ]]
  : >"$replacement_log"
  fail_stop=true
  if relay_stop_for_replacement; then
    printf 'FAIL relay replacement accepted a failed stop\n' >&2
    exit 1
  fi
  [[ "$(cat "$replacement_log")" == 'compose.yaml kill -s SIGKILL relay' ]]
)
printf 'OK   relay replacement stops the old writer before cleaning rules with the new image\n'

for scenario in old-stopped no-container new-running image-missing cleanup-failed mapping-left; do
  (
    relay_dir="$test_dir/relay-remove-$scenario"
    mkdir "$relay_dir"
    current="$relay_dir/compose.yaml"
    next="$relay_dir/compose.next.yaml"
    : >"$current"
    : >"$next"
    mkdir "$relay_dir/runtime"
    : >"$relay_dir/runtime/mapping"
    actions="$test_dir/relay-remove-$scenario.log"
    docker() {
      [[ "$*" == 'image inspect fixture-next' && "$scenario" != image-missing ]]
    }
    relay_compose() {
      case "$2" in
        config) [[ "$1" == "$next" ]] && printf 'fixture-next\n' ;;
        kill|down) printf '%s %s\n' "${1##*/}" "$2" >>"$actions" ;;
        *) return 1 ;;
      esac
    }
    relay_runtime_action() {
      printf '%s %s\n' "${1##*/}" "$2" >>"$actions"
      [[ "$scenario" != cleanup-failed ]] || return 1
      if [[ "$scenario" != mapping-left ]]; then
        rm -f -- "$relay_dir/runtime/mapping"
      fi
    }
    live="$current"
    case "$scenario" in
      no-container) live="" ;;
      new-running) live="$next" ;;
    esac
    if [[ "$scenario" == cleanup-failed || "$scenario" == mapping-left ]]; then
      if relay_remove_installation "$live" 2>"$test_dir/relay-remove-$scenario.err"; then
        printf 'FAIL relay removal accepted incomplete cleanup\n' >&2
        exit 1
      fi
      [[ -f "$current" && -f "$next" && -f "$relay_dir/runtime/mapping" ]]
    else
      relay_remove_installation "$live"
      [[ ! -e "$relay_dir" ]]
    fi
    case "$scenario" in
      old-stopped|cleanup-failed|mapping-left)
        [[ "$(cat "$actions")" == $'compose.yaml kill\ncompose.yaml down\ncompose.next.yaml remove' ]] ;;
      no-container|new-running)
        [[ "$(cat "$actions")" == 'compose.next.yaml remove' ]] ;;
      image-missing)
        [[ "$(cat "$actions")" == 'compose.yaml remove' ]] ;;
    esac
  )
done
printf 'OK   interrupted relay removal uses the downloaded replacement and preserves recovery on failure\n'
