#!/usr/bin/env bash
set -euo pipefail

APP_NAME="awg-forge"
UPGRADE_IMAGE="${IMAGE:-}"
IMAGE="${IMAGE:-ghcr.io/astronaut808/awg-forge:latest}"
INSTALL_DIR_DEFAULT="/opt/awg-forge"
ENV_FILE=".env"
COMPOSE_FILE="docker-compose.yml"
DATA_DIR="data"
DEFAULT_TUNNEL_UDP_PORT_RANGE="30000-49999"

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
muted() { printf '\033[2m%s\033[0m\n' "$*"; }
ok() { printf '\033[32mOK\033[0m   %s\n' "$*"; }
warn() { printf '\033[33mWARN\033[0m %s\n' "$*"; }
fail() { printf '\033[31mERR\033[0m  %s\n' "$*" >&2; }

require_tty() {
  if ! (: <> /dev/tty) 2>/dev/null; then
    fail "interactive install requires a TTY"
    printf 'Run this command from an interactive shell, not from a non-interactive job.\n' >&2
    exit 1
  fi
}

prompt() {
  local label="$1"
  local default="${2:-}"
  local value
  if [[ -n "$default" ]]; then
    printf '%s [%s]: ' "$label" "$default" > /dev/tty || return 1
    read -r value < /dev/tty || return 1
    printf '%s' "${value:-$default}"
  else
    printf '%s: ' "$label" > /dev/tty || return 1
    read -r value < /dev/tty || return 1
    printf '%s' "$value"
  fi
}

confirm() {
  local label="$1"
  local default="${2:-y}"
  local value suffix
  if [[ "$default" == "y" ]]; then
    suffix="Y/n"
  else
    suffix="y/N"
  fi
  printf '%s [%s]: ' "$label" "$suffix" > /dev/tty || return 1
  read -r value < /dev/tty || return 1
  value="${value:-$default}"
  [[ "$value" =~ ^[Yy]$ ]]
}

have() {
  command -v "$1" >/dev/null 2>&1
}

running_as_root() {
  (( EUID == 0 ))
}

selinux_volume_suffix() {
  if [[ -e /sys/fs/selinux/enforce ]]; then
    printf ':Z'
  fi
}

link_exists() {
  have ip && ip link show "$1" >/dev/null 2>&1
}

awg_like_interfaces() {
  have ip || return 0
  ip -o link show 2>/dev/null | awk -F': ' '
    $2 ~ /^awg[[:alnum:]_.-]*(@.*)?$/ {
      name=$2
      sub(/@.*/, "", name)
      print name
    }
  '
}

cleanup_stale_interfaces() {
  local stale=()
  local iface
  while IFS= read -r iface; do
    [[ -n "$iface" ]] || continue
    if link_exists "$iface"; then
      stale+=("$iface")
    fi
  done < <(awg_like_interfaces)
  if (( ${#stale[@]} == 0 )); then
    return
  fi
  warn "existing AWG interfaces found: ${stale[*]}"
  muted "If they are leftovers from a previous awg-forge install, remove them before starting."
  if ! confirm "Delete these interfaces now?" "n"; then
    warn "keeping existing interfaces; new install may reuse stale runtime state"
    return
  fi
  for iface in "${stale[@]}"; do
    if ip link delete "$iface" 2>/dev/null; then
      ok "deleted interface $iface"
    else
      warn "could not delete interface $iface"
    fi
  done
}

compose_cmd() {
  if docker compose version >/dev/null 2>&1; then
    printf 'docker compose'
    return
  fi
  if have docker-compose && docker-compose version >/dev/null 2>&1; then
    printf 'docker-compose'
    return
  fi
  return 1
}

detect_distribution() {
  DISTRO_ID="unknown"
  DISTRO_VERSION=""
  DISTRO_CODENAME=""
  PACKAGE_FAMILY=""
  DOCKER_REPO_DISTRO=""
  [[ -r /etc/os-release ]] || return 0
  local ID="" VERSION_ID="" VERSION_CODENAME=""
  # os-release is trusted host configuration, never installation input.
  # shellcheck disable=SC1091
  source /etc/os-release
  DISTRO_ID="$ID"
  DISTRO_VERSION="$VERSION_ID"
  DISTRO_CODENAME="$VERSION_CODENAME"
  case "$DISTRO_ID:$DISTRO_VERSION" in
    ubuntu:*|debian:*) PACKAGE_FAMILY=apt; DOCKER_REPO_DISTRO="$DISTRO_ID" ;;
    centos:9|centos:10) PACKAGE_FAMILY=rpm; DOCKER_REPO_DISTRO=centos ;;
    rhel:8*|rhel:9*|rhel:10*) PACKAGE_FAMILY=rpm; DOCKER_REPO_DISTRO=rhel ;;
  esac
}

dependency_bootstrap_supported() {
  case "$DISTRO_ID:$DISTRO_VERSION:$DISTRO_CODENAME" in
    ubuntu:22.04:jammy|ubuntu:24.04:noble|ubuntu:26.04:resolute|debian:12:bookworm|debian:13:trixie)
      have apt-get && have dpkg-query && have systemctl ;;
    centos:9:*|centos:10:*|rhel:8:*|rhel:8.*:*|rhel:9:*|rhel:9.*:*|rhel:10:*|rhel:10.*:*)
      have dnf && have rpm && have systemctl ;;
    *) return 1 ;;
  esac
}

missing_host_packages() {
  local mode="${1:-server}"
  have curl || printf '%s\n' curl
  [[ -s /etc/ssl/certs/ca-certificates.crt || -s /etc/pki/tls/certs/ca-bundle.crt ]] || printf '%s\n' ca-certificates
  have awk || printf '%s\n' gawk
  if [[ "$mode" == relay ]]; then
    have ip || { if [[ "$PACKAGE_FAMILY" == rpm ]]; then printf '%s\n' iproute; else printf '%s\n' iproute2; fi; }
    have flock || printf '%s\n' util-linux
    have jq || printf '%s\n' jq
    have iptables-save || printf '%s\n' iptables
    return 0
  fi
  if [[ "$mode" == upgrade ]]; then
    have jq || printf '%s\n' jq
    if ! have findmnt || ! have flock; then printf '%s\n' util-linux; fi
    if ! have stat || ! have timeout; then printf '%s\n' coreutils; fi
    return 0
  fi
  have ip && have ss || { if [[ "$PACKAGE_FAMILY" == rpm ]]; then printf '%s\n' iproute; else printf '%s\n' iproute2; fi; }
  have iptables || printf '%s\n' iptables
  have openssl || printf '%s\n' openssl
  have modprobe || printf '%s\n' kmod
}

apt_install_missing() {
  # Refuse removals and preserve versions of explicitly requested installed packages.
  apt-get install -y --no-install-recommends --no-remove --no-upgrade "$@"
}

check_docker_package_conflicts() {
  local package status
  if [[ "$PACKAGE_FAMILY" == rpm ]]; then
    for package in docker docker-client docker-client-latest docker-common docker-latest docker-latest-logrotate docker-logrotate docker-engine podman podman-docker runc containerd; do
      if rpm -q "$package" >/dev/null 2>&1; then
        fail "conflicting package $package is installed; resolve Docker package conflicts manually"
        return 1
      fi
    done
    return 0
  fi
  for package in docker.io docker-compose docker-compose-v2 docker-doc docker-buildx podman-docker containerd runc; do
    status="$(dpkg-query -W -f='${Status}' "$package" 2>/dev/null || true)"
    if [[ "$status" == "install ok installed" ]]; then
      fail "conflicting package $package is installed; resolve Docker package conflicts manually"
      return 1
    fi
  done
}

install_docker_packages() {
  local install_engine="$1"
  local -a packages=(docker-compose-plugin)
  if [[ "$install_engine" == "true" ]]; then
    check_docker_package_conflicts || return 1
    packages=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin)
  fi

  if [[ "$PACKAGE_FAMILY" == rpm ]]; then
    local repo=/etc/yum.repos.d/awg-forge-docker.repo
    if ! dnf -q list --available "${packages[0]}" >/dev/null 2>&1; then
      if [[ -e "$repo" || -L "$repo" ]]; then
        fail "Docker repository already exists but packages are unavailable; check $repo manually"
        return 1
      fi
      local tmp
      tmp="$(mktemp)" || return 1
      if ! curl -fsSL --connect-timeout 10 --max-time 60 "https://download.docker.com/linux/$DOCKER_REPO_DISTRO/docker-ce.repo" -o "$tmp" ||
        ! install -m 0644 "$tmp" "$repo"; then
        rm -f "$tmp"
        return 1
      fi
      rm -f "$tmp"
    fi
    # Never enable allowerasing: a conflict must stop rather than remove another runtime.
    dnf install -y --setopt=install_weak_deps=False "${packages[@]}"
    return
  fi

  # Reuse the operator's repositories where these packages are already available.
  local candidate
  candidate="$(apt-cache policy "${packages[0]}" | awk '/Candidate:/ {print $2; exit}')"
  if [[ -z "$candidate" || "$candidate" == "(none)" ]]; then
    local key=/etc/apt/keyrings/awg-forge-docker.asc
    local repo=/etc/apt/sources.list.d/awg-forge-docker.sources
    if [[ -e "$key" || -L "$key" || -e "$repo" || -L "$repo" ]]; then
      fail "Docker repository files already exist but packages are unavailable; check $repo manually"
      return 1
    fi
    local tmp
    tmp="$(mktemp -d)" || return 1
    if ! curl -fsSL --connect-timeout 10 --max-time 60 "https://download.docker.com/linux/$DISTRO_ID/gpg" -o "$tmp/docker.asc"; then
      rm -rf "$tmp"
      return 1
    fi
    cat >"$tmp/docker.sources" <<EOF
Types: deb
URIs: https://download.docker.com/linux/$DISTRO_ID
Suites: $DISTRO_CODENAME
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: $key
EOF
    if ! install -m 0755 -d /etc/apt/keyrings ||
      ! install -m 0644 "$tmp/docker.asc" "$key" ||
      ! install -m 0644 "$tmp/docker.sources" "$repo"; then
      rm -rf "$tmp"
      return 1
    fi
    rm -rf "$tmp"
    apt-get update || return 1
  fi
  apt_install_missing "${packages[@]}"
}

require_local_upgrade_docker() {
  local docker_endpoint
  if ! docker_endpoint="$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" ||
     [[ "$docker_endpoint" != unix://* || "${DOCKER_HOST:-unix://}" != unix://* ]]; then
    fail "managed upgrade requires a local Docker daemon"
    return 1
  fi
}

ensure_host_dependencies() {
  local mode="${1:-server}"
  detect_distribution
  ok "distribution: $DISTRO_ID ${DISTRO_VERSION:-unknown version}"
  local install_engine=false install_compose=false
  if [[ "$mode" == upgrade ]]; then
    # Upgrades never install the Docker engine; the daemon must already exist.
    have docker || { fail "Docker is required for upgrading. Docker is not installed on this host."; return 1; }
    require_local_upgrade_docker || return 1
    docker info >/dev/null 2>&1 || { fail "Docker daemon is not reachable by the current user"; return 1; }
  else
    have docker || install_engine=true
  fi
  host_compose_available "$mode" || install_compose=true
  local -a packages=()
  local package
  while IFS= read -r package; do
    packages+=("$package")
  done < <(missing_host_packages "$mode")

  if $install_engine || $install_compose || (( ${#packages[@]} > 0 )); then
    if ! dependency_bootstrap_supported; then
      fail "automatic preparation supports Ubuntu 22.04/24.04/26.04, Debian 12/13, CentOS Stream 9/10 and RHEL 8/9/10 with systemd"
      printf 'Prepare Docker, Compose and host tools manually: https://docs.docker.com/engine/install/\n' >&2
      return 1
    fi
    if ! running_as_root; then
      fail "dependency installation requires root; rerun with sudo ./install.sh"
      return 1
    fi
    muted "Missing host packages: ${packages[*]:-none}; Docker Engine: $install_engine; Compose: $install_compose"
    confirm "Install missing dependencies using the package manager and Docker's official repository if needed?" "y" || return 1
    # Check before even installing utility packages on hosts with conflicting runtimes.
    if $install_engine; then
      check_docker_package_conflicts || return 1
    fi
    if [[ "$PACKAGE_FAMILY" == rpm ]]; then
      if (( ${#packages[@]} > 0 )); then
        dnf install -y --setopt=install_weak_deps=False "${packages[@]}" || return 1
      fi
    else
      apt-get update || return 1
      if (( ${#packages[@]} > 0 )); then
        apt_install_missing "${packages[@]}" || return 1
      fi
    fi
    if $install_engine || $install_compose; then
      install_docker_packages "$install_engine" || return 1
    fi
  fi

  if [[ -n "$(missing_host_packages "$mode")" ]]; then
    fail "required host tools are still missing after preparation"
    return 1
  fi
  if [[ "$mode" != upgrade ]] && ! docker info >/dev/null 2>&1; then
    if ! running_as_root || ! have systemctl; then
      fail "Docker daemon is not reachable; start Docker and run the installer with sudo"
      return 1
    fi
    # Do not start a different local daemon when the operator targets a remote context.
    if [[ -n "${DOCKER_HOST:-}" || -n "${DOCKER_CONTEXT:-}" ]] || [[ "$(docker context show)" != "default" ]]; then
      fail "selected Docker context is not reachable; check it manually"
      return 1
    fi
    confirm "Start the local Docker service?" "y" || return 1
    systemctl enable --now docker || return 1
  fi
  if ! docker info >/dev/null 2>&1 || ! host_compose_available "$mode"; then
    fail "Docker or Compose is still unavailable after preparation"
    return 1
  fi
  if [[ "$mode" == server ]]; then
    ensure_tun_device || return 1
    ok "Docker, Compose and TUN are ready"
  else
    ok "Docker and Compose are ready"
  fi
}

host_compose_available() {
  if [[ "$1" == relay ]]; then
    docker compose version >/dev/null 2>&1
  else
    compose_cmd >/dev/null
  fi
}

tun_device_available() { [[ -c /dev/net/tun ]]; }

ensure_tun_device() {
  if ! tun_device_available && running_as_root && have modprobe; then
    modprobe tun || true
  fi
  if ! tun_device_available; then
    fail "/dev/net/tun is unavailable; enable TUN in the kernel or VPS provider settings"
    return 1
  fi
}

random_hex() {
  local bytes="$1"
  if have openssl; then
    openssl rand -hex "$bytes"
    return
  fi
  od -An -N "$bytes" -tx1 /dev/urandom | tr -d ' \n'
}

detect_route() {
  if ! have ip; then
    return
  fi
  ip route get 1.1.1.1 2>/dev/null || true
}

route_field() {
  local route="$1"
  local key="$2"
  awk -v key="$key" '{
    for (i = 1; i <= NF; i++) {
      if ($i == key && (i + 1) <= NF) {
        print $(i + 1)
        exit
      }
    }
  }' <<<"$route"
}

detect_public_ip() {
  local route="$1"
  local src
  src="$(route_field "$route" "src")"
  if [[ -n "$src" ]]; then
    printf '%s' "$src"
    return
  fi
  if have curl; then
    curl -4fsS --max-time 5 https://ifconfig.co 2>/dev/null | tr -d ' \n' || true
  fi
}

port_in_use_tcp() {
  local port="$1"
  if have ss; then
    ss -H -ltn "sport = :$port" 2>/dev/null | grep . >/dev/null
    return
  fi
  return 1
}

port_in_use_udp() {
  local port="$1"
  if have ss; then
    ss -H -lun "sport = :$port" 2>/dev/null | grep . >/dev/null
    return
  fi
  return 1
}

managed_relay_ports() {
  # Installation also supports a non-root shell with access to Docker.
  if ! running_as_root || ! have iptables; then
    return 0
  fi
  iptables -w 5 -t nat -S | awk '
    $1 == "-A" && $2 == "PREROUTING" {
      port = ""
      managed = 0
      for (i = 3; i < NF; i++) {
        if ($i == "--dport") port = $(i+1)
        if ($i == "--comment") {
          tag = $(i+1)
          gsub(/"/, "", tag)
          if (tag ~ /^awg-forge-relay-[0-9a-f]+-dnat$/ && length(tag) == 37) managed = 1
        }
      }
      if (managed && port ~ /^[0-9]+$/) printf " %s ", port
    }
  '
}

random_u32() {
  od -An -N4 -tu4 /dev/urandom | tr -d ' \n'
}

random_available_udp_port() {
  local range="${1:-$DEFAULT_TUNNEL_UDP_PORT_RANGE}"
  local first="${range%-*}"
  local last="${range#*-}"
  if ! validate_port "$first" || ! validate_port "$last" || (( first > last )); then
    return 1
  fi
  local count=$((last - first + 1))
  local start=$(( $(random_u32) % count ))
  local relay_ports
  relay_ports="$(managed_relay_ports)" || return 1
  local offset candidate
  for ((offset = 0; offset < count; offset++)); do
    candidate=$((first + (start + offset) % count))
    if (( candidate < 1024 )); then
      continue
    fi
    case "$candidate" in
      53|123|443|500|3478|4500|5349) continue ;;
    esac
    if [[ "$relay_ports" != *" $candidate "* ]] && ! port_in_use_udp "$candidate"; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

env_value() {
  local key="$1"
  if [[ -f "$ENV_FILE" ]]; then
    awk -F= -v key="$key" '$1 == key {print substr($0, length(key) + 2); exit}' "$ENV_FILE"
  fi
}

state_path() {
  local config_dir
  config_dir="$(env_value CONFIG_DIR)"
  if [[ -n "$config_dir" && "$config_dir" != "/etc/awg-forge" ]]; then
    printf '%s/state.json' "$config_dir"
    return
  fi
  printf '%s/state.json' "$DATA_DIR"
}

state_tunnels() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  awk '
    /"interface_name":/ { iface=$2; gsub(/[",]/, "", iface) }
    /"listen_port":/ { port=$2; gsub(/,/, "", port) }
    /"ipv4_subnet":/ { subnet=$2; gsub(/[",]/, "", subnet) }
    /"enabled":/ { enabled=$2; gsub(/,/, "", enabled) }
    iface && port && subnet && enabled {
      print iface "|" port "|" subnet "|" enabled
      iface=port=subnet=enabled=""
    }
  ' "$file"
}

iptables_delete_all() {
  local table="$1"
  shift
  local args=("$@")
  have iptables || return 0
  while true; do
    if [[ -n "$table" ]]; then
      iptables -t "$table" -C "${args[@]}" >/dev/null 2>&1 || break
      iptables -t "$table" -D "${args[@]}" || break
    else
      iptables -C "${args[@]}" >/dev/null 2>&1 || break
      iptables -D "${args[@]}" || break
    fi
  done
}

cleanup_tunnel_rules() {
  local iface="$1"
  local port="$2"
  local subnet="$3"
  local external_interface="$4"
  [[ -n "$subnet" && -n "$external_interface" ]] && iptables_delete_all nat POSTROUTING -s "$subnet" -o "$external_interface" -j MASQUERADE
  [[ -n "$port" ]] && iptables_delete_all "" INPUT -p udp -m udp --dport "$port" -j ACCEPT
  [[ -n "$iface" ]] && iptables_delete_all "" FORWARD -i "$iface" -j ACCEPT
  [[ -n "$iface" ]] && iptables_delete_all "" FORWARD -o "$iface" -j ACCEPT
}

cleanup_interface() {
  local iface="$1"
  [[ -n "$iface" ]] || return
  if have awg-quick && [[ -f "/etc/amnezia/amneziawg/$iface.conf" ]]; then
    awg-quick down "$iface" >/dev/null 2>&1 || true
  fi
  if have ip && ip link show "$iface" >/dev/null 2>&1; then
    ip link delete "$iface" >/dev/null 2>&1 || true
  fi
}

cleanup_existing_runtime() {
  local state external_interface
  external_interface="$(env_value EXTERNAL_INTERFACE)"
  external_interface="${external_interface:-eth0}"
  state="$(state_path)"
  if [[ -f "$state" ]]; then
    while IFS='|' read -r iface port subnet _enabled; do
      [[ -n "$iface" ]] || continue
      warn "cleaning previous tunnel $iface"
      cleanup_tunnel_rules "$iface" "$port" "$subnet" "$external_interface"
      cleanup_interface "$iface"
    done < <(state_tunnels "$state")
  else
    warn "state file not found; previous runtime interfaces could not be identified"
  fi
}

existing_install_found() {
  [[ -f "$ENV_FILE" || -f "$COMPOSE_FILE" || -d "$DATA_DIR" ]]
}

backup_existing_install() {
  local backup_dir
  backup_dir="reinstall-backup-$(date -u +%Y%m%d-%H%M%S)"
  mkdir -p "$backup_dir" || return 1
  local copied=false
  if [[ -f "$ENV_FILE" ]]; then
    cp -a "$ENV_FILE" "$backup_dir/" || return 1
    copied=true
  fi
  if [[ -f "$COMPOSE_FILE" ]]; then
    cp -a "$COMPOSE_FILE" "$backup_dir/" || return 1
    copied=true
  fi
  if [[ -d "$DATA_DIR" ]]; then
    cp -a "$DATA_DIR" "$backup_dir/" || return 1
    copied=true
  fi
  if $copied; then
    chmod 700 "$backup_dir" || true
    ok "backup saved to $backup_dir"
  else
    rmdir "$backup_dir" 2>/dev/null || true
  fi
}

full_reinstall() {
  local compose="$1"
  warn "full reinstall removes local state and generated configs from this install directory"
  muted "Existing clients will need fresh configs after reinstall."
  confirm "Create backup and reinstall from scratch?" "n" || exit 1
  backup_existing_install || return 1

  if [[ -n "$compose" && -f "$COMPOSE_FILE" ]]; then
    if ! $compose rm --stop --force "$APP_NAME"; then
      fail "could not stop and remove awg-forge; reinstall cancelled"
      return 1
    fi
    ok "awg-forge container removed if it existed"
  else
    local containers
    if ! containers="$(docker ps -a --format '{{.Names}}')"; then
      fail "could not check for awg-forge containers; reinstall cancelled"
      return 1
    fi
    if grep -Fqx -- "$APP_NAME" <<< "$containers"; then
      if ! docker rm -f "$APP_NAME"; then
        fail "could not stop and remove awg-forge; reinstall cancelled"
        return 1
      fi
      ok "container removed"
    fi
  fi

  cleanup_existing_runtime
  rm -rf "$DATA_DIR" "$ENV_FILE" "$COMPOSE_FILE" || return 1
  ok "old install files removed"
}

start_compose_service() {
  local compose="$1"
  $compose up -d --no-deps --force-recreate "$APP_NAME"
}

choose_install_action() {
  printf '\n'
  bold "Existing install"
  [[ -f "$ENV_FILE" ]] && printf '%s\n' "- $ENV_FILE"
  [[ -f "$COMPOSE_FILE" ]] && printf '%s\n' "- $COMPOSE_FILE"
  [[ -d "$DATA_DIR" ]] && printf '%s\n' "- $DATA_DIR/"
  printf '\n'
  printf '1) Reconfigure existing install, keep data and backup .env\n'
  printf '2) Full reinstall, backup and remove old data/config first\n'
  printf '3) Upgrade image, keep data and run required database migrations\n'
  printf '4) Abort\n'
  local choice
  while true; do
    choice="$(prompt "Choose action" "1")" || return 1
    case "$choice" in
      1) INSTALL_ACTION="reconfigure"; ok "continuing with existing data" ;;
      2) INSTALL_ACTION="reinstall" ;;
      3) INSTALL_ACTION="upgrade" ;;
      4) exit 0 ;;
      *) warn "unknown choice"; continue ;;
    esac
    return 0
  done
}

validate_port() {
  local value="$1"
  [[ "$value" =~ ^[0-9]+$ ]] && (( value >= 1 && value <= 65535 ))
}

validate_server_name() {
  local value="$1"
  [[ -z "$value" || ( ${#value} -le 32 && "$value" =~ ^[A-Za-z0-9]+$ ) ]]
}

normalize_acme_domain() {
  local domain="$1" label
  domain="${domain#"${domain%%[![:space:]]*}"}"
  domain="${domain%"${domain##*[![:space:]]}"}"
  domain="$(printf '%s' "$domain" | tr '[:upper:]' '[:lower:]')"
  domain="${domain%.}"

  [[ -n "$domain" && ${#domain} -le 253 && "$domain" == *.* && "$domain" != *'*'* ]] || return 1
  [[ ! "$domain" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1

  local -a labels
  IFS=. read -r -a labels <<<"$domain"
  for label in "${labels[@]}"; do
    [[ ${#label} -ge 1 && ${#label} -le 63 ]] || return 1
    [[ "$label" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || return 1
  done
  printf '%s' "$domain"
}

is_loopback_webui_host() {
  local host
  host="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "$host" in
    ""|127.0.0.1|::1|localhost) return 0 ;;
  esac
  return 1
}

acme_ip_default_webui_host() {
  if [[ "$1" == *:* ]]; then
    printf '::'
    return
  fi
  printf '0.0.0.0'
}

acme_ip_webui_host_matches() {
  local certificate_ip="$1"
  local webui_host="$2"
  local wildcard
  wildcard="$(acme_ip_default_webui_host "$certificate_ip")"
  [[ "$webui_host" == "$wildcard" || "$webui_host" == "$certificate_ip" ]]
}

managed_acme_tls_configured() {
  local settings_path="$DATA_DIR/tls/config.json"
  [[ -f "$settings_path" ]] || return 1
  grep -Eq '"mode"[[:space:]]*:[[:space:]]*"acme-(domain|ip)"' "$settings_path"
}

profile_from_choice() {
  case "$1" in
    1|1.0|legacy|awg_legacy_1_0) printf 'awg_legacy_1_0' ;;
    2|1.5|awg_1_5) printf 'awg_1_5' ;;
    3|2.0|awg_2_0) printf 'awg_2_0' ;;
    4|3.x|awg_3) printf 'awg_3' ;;
    *) return 1 ;;
  esac
}

profile_label() {
  case "$1" in
    awg_legacy_1_0) printf 'AmneziaWG Legacy / 1.0' ;;
    awg_1_5) printf 'AmneziaWG 1.5' ;;
    awg_2_0) printf 'AmneziaWG 2.0' ;;
    awg_3) printf 'AmneziaWG 3.x (experimental)' ;;
  esac
}

choose_install_profile() {
  {
    printf '\n'
    bold "Protocol profile"
    printf '1) AmneziaWG Legacy / 1.0\n'
    printf '2) AmneziaWG 1.5\n'
    printf '3) AmneziaWG 2.0\n'
    printf '4) AmneziaWG 3.x (experimental, requires a compatible image)\n'
  } >&2
  local choice
  while choice="$(prompt "Choose profile" "3")"; do
    if profile_from_choice "$choice"; then
      return 0
    fi
    warn "Choose 1, 2, 3, or 4" >&2
  done
  return 1
}

profile_default_name() {
  case "$1" in
    awg_1_5) printf 'awg15' ;;
    awg_2_0) printf 'awg20' ;;
    awg_3) printf 'awg3' ;;
    *) printf 'awg0' ;;
  esac
}

profile_default_port() {
  case "$1" in
    awg_1_5) printf '51825' ;;
    awg_2_0) printf '51830' ;;
    awg_3) printf '51840' ;;
    *) printf '51820' ;;
  esac
}

profile_default_subnet() {
  case "$1" in
    awg_1_5) printf '10.15.0.0/24' ;;
    awg_2_0) printf '10.20.0.0/24' ;;
    awg_3) printf '10.30.0.0/24' ;;
    *) printf '10.8.0.0/24' ;;
  esac
}

write_compose_if_missing() {
  if [[ -f "$COMPOSE_FILE" ]]; then
    ok "$COMPOSE_FILE exists"
    return
  fi
  local volume_suffix
  volume_suffix="$(selinux_volume_suffix)"
  cat >"$COMPOSE_FILE" <<YAML
services:
  awg-forge:
    image: $IMAGE
    container_name: awg-forge
    env_file: .env
    network_mode: host
    volumes:
      - ./data:/etc/awg-forge$volume_suffix
      - /lib/modules:/lib/modules:ro
    cap_add:
      - NET_ADMIN
      - SYS_MODULE
    devices:
      - /dev/net/tun:/dev/net/tun
    logging:
      driver: local
      options:
        max-size: "10m"
        max-file: "3"
    restart: unless-stopped
YAML
  ok "created $COMPOSE_FILE"
}

ensure_image_available() {
  if docker image inspect "$IMAGE" >/dev/null 2>&1; then
    return
  fi
  fail "$IMAGE is not available locally"
  printf 'Rerun the installer and allow image pull, or pull it manually:\n' >&2
  printf 'docker pull %s\n' "$IMAGE" >&2
  exit 1
}

installation_directory() (
  local target="${AWG_FORGE_HOME:-}"
  if [[ -z "$target" ]]; then
    # Keep trailing newlines intact until validation, including in the script directory.
    local script_dir=. CDPATH=
    if [[ "${BASH_SOURCE[0]}" == */* ]]; then
      script_dir="${BASH_SOURCE[0]%/*}/"
    fi
    target="$INSTALL_DIR_DEFAULT"
    if cd -P -- "$script_dir" 2>/dev/null && [[ -f install.sh && -f .env.example ]]; then
      target="$PWD"
    fi
  fi
  if [[ "$target" == *$'\n'* ]]; then
    fail "installation directory cannot contain a newline"
    return 1
  fi
  printf '%s' "$target"
)

backup_existing_env() {
  if [[ ! -f "$ENV_FILE" ]]; then
    return
  fi
  local backup
  backup="${ENV_FILE}.backup-$(date -u +%Y%m%d-%H%M%S)"
  cp "$ENV_FILE" "$backup"
  chmod 600 "$backup" || true
  warn "$ENV_FILE already exists; backup saved to $backup"
}

set_env_value() {
  local key="$1"
  local value="$2"
  local tmp
  [[ "$key" =~ ^[A-Z0-9_]+$ ]] || return 1
  [[ "$value" != *$'\n'* ]] || return 1
  if [[ ! -e "$ENV_FILE" ]]; then
    : >"$ENV_FILE"
  fi
  tmp="$(mktemp "${ENV_FILE}.tmp.XXXXXX")" || return 1
  if ! awk -v key="$key" -v value="$value" '
    $0 ~ "^" key "=" {
      if (!found) print key "=" value
      found = 1
      next
    }
    { print }
    END { if (!found) print key "=" value }
  ' "$ENV_FILE" >"$tmp" || ! mv "$tmp" "$ENV_FILE"; then
    rm -f -- "$tmp"
    return 1
  fi
}

ensure_env_value() {
  local key="$1"
  local value="$2"
  if ! grep -qE "^${key}=" "$ENV_FILE" 2>/dev/null; then
    set_env_value "$key" "$value"
  fi
}

write_env() {
  local webui_host="$1"
  local webui_port="$2"
  local password="$3"
  local session_secret="$4"
  local external_interface="$5"
  local mode="${6:-fresh}"

  if [[ "$mode" == "fresh" ]]; then
    : >"$ENV_FILE"
  else
    touch "$ENV_FILE"
  fi
  set_env_value WEBUI_HOST "$webui_host"
  set_env_value WEBUI_PORT "$webui_port"
  ensure_env_value SERVER_NAME ""
  set_env_value EXTERNAL_INTERFACE "$external_interface"
  if [[ "$mode" == "fresh" ]]; then
    set_env_value PASSWORD "$password"
    set_env_value SESSION_SECRET "$session_secret"
  else
    ensure_env_value PASSWORD "$password"
    ensure_env_value SESSION_SECRET "$session_secret"
  fi
  ensure_env_value SESSION_COOKIE_SECURE auto
  ensure_env_value WEBUI_TRUST_PROXY_HEADERS false
  ensure_env_value WEBUI_TRUSTED_PROXY_CIDRS ""
  ensure_env_value APPLY_CONFIG true
  ensure_env_value PUBLISHED_UDP_PORTS ""
  if [[ "$mode" == "fresh" ]]; then
    set_env_value TUNNEL_UDP_PORT_RANGE "$DEFAULT_TUNNEL_UDP_PORT_RANGE"
  fi
  ensure_env_value AUDIT_LOG_ENABLED true
  ensure_env_value AUDIT_LOG_PATH /etc/awg-forge/audit.log
  ensure_env_value AUDIT_LOG_MAX_SIZE 5242880
  ensure_env_value AUDIT_LOG_MAX_FILES 3
  ensure_env_value LOG_LEVEL info
  if [[ "$mode" == "fresh" ]]; then
    set_env_value DATABASE_MODE sqlite
    set_env_value DATABASE_PATH /etc/awg-forge/awg-forge.db
    set_env_value DATABASE_DSN ""
    set_env_value DATABASE_RETENTION_DAYS 90
    set_env_value DATABASE_BUSY_TIMEOUT 5s
    set_env_value DATABASE_QUERY_TIMEOUT 2s
    set_env_value DATABASE_MAX_OPEN_CONNS 1
    set_env_value DATABASE_MAX_IDLE_CONNS 1
  else
    ensure_env_value DATABASE_MODE off
    ensure_env_value DATABASE_PATH /etc/awg-forge/awg-forge.db
    ensure_env_value DATABASE_DSN ""
    ensure_env_value DATABASE_RETENTION_DAYS 90
    ensure_env_value DATABASE_BUSY_TIMEOUT 5s
    ensure_env_value DATABASE_QUERY_TIMEOUT 2s
    ensure_env_value DATABASE_MAX_OPEN_CONNS 1
    ensure_env_value DATABASE_MAX_IDLE_CONNS 1
  fi
  chmod 600 "$ENV_FILE" || true
  ok "updated $ENV_FILE"
}

migrate_sqlite() {
  local compose="$1"
  if [[ "$(env_value DATABASE_MODE)" != "sqlite" ]]; then
    return 0
  fi
  muted "Applying SQLite migrations..."
  if ! $compose run --rm --no-deps awg-forge db migrate; then
    return 1
  fi
  ok "SQLite migrations applied"
}

initialize_state() {
  local server_host="$1"
  local tunnel_name="$2"
  local listen_port="$3"
  local external_interface="$4"
  local ipv4_subnet="$5"
  local dns="$6"
  local allowed_ips="$7"
  local keepalive="$8"
  local mtu="$9"
  local profile="${10}"

  ensure_image_available
  local data_dir_abs
  data_dir_abs="$(pwd -P)/$DATA_DIR"
  local volume_suffix
  volume_suffix="$(selinux_volume_suffix)"
  docker run --rm --pull=never \
    --env-file "$ENV_FILE" \
    -v "$data_dir_abs:/etc/awg-forge$volume_suffix" \
    "$IMAGE" init \
      --server-host "$server_host" \
      --external-interface "$external_interface" \
      --profile "$profile" \
      --tunnel-name "$tunnel_name" \
      --listen-port "$listen_port" \
      --ipv4-subnet "$ipv4_subnet" \
      --dns "$dns" \
      --allowed-ips "$allowed_ips" \
      --keepalive "$keepalive" \
      --mtu "$mtu"
  ok "created $DATA_DIR/state.json"
}

configure_tls() {
  local compose="$1"
  local mode="$2"
  local domain="$3"
  local email="$4"
  local ip="${5:-}"

  if [[ "$mode" == "acme-domain" ]]; then
    $compose run --rm --no-deps awg-forge tls use acme-domain \
      --domain "$domain" \
      --email "$email" \
      --accept-tos
  elif [[ "$mode" == "acme-ip" ]]; then
    $compose run --rm --no-deps awg-forge tls use acme-ip \
      --ip "$ip" \
      --email "$email" \
      --accept-tos
  else
    $compose run --rm --no-deps awg-forge tls disable
  fi
}

doctor_has_failures() {
  grep -q '^FAIL ' "$1"
}

post_start_reconcile() {
  muted "Reconciling runtime tunnel and managed firewall rules..."
  sleep 2
  if docker exec "$APP_NAME" awg-forge tunnel restart >/tmp/awg-forge-install-restart.log 2>&1; then
    ok "runtime tunnel restarted"
  else
    warn "runtime tunnel restart reported an issue"
    cat /tmp/awg-forge-install-restart.log || true
  fi
  if docker exec "$APP_NAME" awg-forge firewall repair >/tmp/awg-forge-install-firewall.log 2>&1; then
    ok "firewall repair completed"
  else
    warn "firewall repair reported an issue"
    cat /tmp/awg-forge-install-firewall.log || true
  fi
}

print_next_steps() {
  local server_host="$1"
  local webui_host="$2"
  local webui_port="$3"
  local password="$4"
  local profile="$5"
  local compose="$6"
  local profile_text
  profile_text="$(profile_label "$profile")"
  profile_text="${profile_text:-$profile}"

  printf '\n'
  bold "awg-forge is starting"
  printf '\n'
  printf 'Profile:      %s\n' "$profile_text"
  printf 'Web UI bind:  %s:%s\n' "$webui_host" "$webui_port"
  if [[ -n "$password" ]]; then
    printf 'Password:     %s\n' "$password"
    printf 'Password file: %s/%s\n' "$(pwd -P)" "$ENV_FILE"
  fi
  printf '\n'
  local tls_mode="off" scheme="http" access_host="$server_host"
  if [[ -f "$DATA_DIR/tls/config.json" ]]; then
    tls_mode="$(sed -nE 's/.*"mode"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' "$DATA_DIR/tls/config.json" | head -n 1)"
  fi
  case "$tls_mode" in
    acme-domain|acme-ip|manual) scheme="https" ;;
    reverse-proxy) scheme="" ;;
  esac
  if [[ "$tls_mode" == "acme-ip" ]]; then
    access_host="$(sed -nE 's/.*"acme_ip"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' "$DATA_DIR/tls/config.json" | head -n 1)"
    access_host="${access_host:-$server_host}"
    if [[ "$access_host" == *:* && "$access_host" != \[*\] ]]; then
      access_host="[$access_host]"
    fi
  fi

  if [[ "$webui_host" == "127.0.0.1" || "$webui_host" == "localhost" || "$webui_host" == "::1" ]]; then
    bold "Access through SSH tunnel"
    printf 'ssh -L %s:127.0.0.1:%s user@%s\n' "$webui_port" "$webui_port" "$server_host"
    if [[ -n "$scheme" ]]; then
      printf 'Then open: %s://127.0.0.1:%s\n' "$scheme" "$webui_port"
    else
      printf 'Then open the HTTPS URL configured in your reverse proxy.\n'
    fi
  else
    case "$tls_mode" in
      off)
        warn "Web UI is bound to $webui_host over HTTP. Protect it with firewall/VPN/reverse proxy."
        ;;
      acme-domain|acme-ip|manual)
        muted "Web UI is publicly available over HTTPS. Restrict administrative access further if needed."
        ;;
    esac
    if [[ -n "$scheme" ]]; then
      printf 'Open: %s://%s:%s\n' "$scheme" "$access_host" "$webui_port"
    else
      printf 'Open the HTTPS URL configured in your reverse proxy.\n'
    fi
  fi
  printf '\n'
  bold "Useful commands"
  printf '%s ps\n' "$compose"
  printf '%s logs -f\n' "$compose"
  printf 'docker exec %s awg-forge doctor\n' "$APP_NAME"
}

lock_installation() {
  # Lock the working directory inode. A backup or rollback never replaces it.
  if ! command -v flock >/dev/null || ! exec 9<. || ! flock -n 9; then
    fail "could not lock this installation (flock is required); check for another installer or uninstall process"
    return 1
  fi
}

upgrade_host_layout() {
  local directory="$1" data_path="$2" unsafe
  [[ -f "$ENV_FILE" && -f "$COMPOSE_FILE" && -d "$DATA_DIR" && -f "$DATA_DIR/state.json" ]] || return 1
  [[ ! -L "$ENV_FILE" && ! -L "$DATA_DIR" && ! -L "$COMPOSE_FILE" ]] || return 1
  findmnt --kernel --json --list -o TARGET 2>/dev/null |
    jq -e --arg data "$data_path" --arg env "$directory/$ENV_FILE" '
      .filesystems | type == "array" and all(.[];
        .target as $path | $path != $env and $path != $data and
        ($path | startswith($data + "/") | not))
    ' >/dev/null 2>&1 || return 1
  unsafe="$(find "$DATA_DIR" \( -type f -links +1 -o ! -type f ! -type d \) -print -quit)" || return 1
  [[ -z "$unsafe" ]]
}

upgrade_env_layout() {
  jq -e '
    (.CONFIG_DIR // "") as $config |
    (.DATABASE_PATH // "") as $db |
    (.AUDIT_LOG_PATH // "") as $audit |
    ($config == "" or $config == "/etc/awg-forge") and
    ($db == "" or $db == "/etc/awg-forge/awg-forge.db") and
    ($audit == "" or $audit == "/etc/awg-forge/audit.log") and
    ((.DATABASE_DSN // "") == "") and
    ((.DATABASE_MODE // "") | IN("", "off", "sqlite"))
  ' >/dev/null 2>&1
}

upgrade_docker_env() {
  "$@" --format '{{json .Config.Env}}' 2>/dev/null |
    jq -e 'map(capture("^(?<key>[^=]+)=(?<value>.*)$"; "s")) | from_entries' 2>/dev/null
}

upgrade_runtime_apply_setting() {
  jq -er '(.APPLY_CONFIG // "") | IN("1", "true", "TRUE", "yes") | tostring'
}

upgrade_target_runtime_apply() {
  local image="$1" setting
  shift
  setting="$("$@" config --format json awg-forge 2>/dev/null |
    jq -er '.services["awg-forge"].environment // {} |
      if has("APPLY_CONFIG") then (.APPLY_CONFIG // "") | tostring | IN("1", "true", "TRUE", "yes") | tostring
      else "inherit" end' 2>/dev/null)" || return 1
  if [[ "$setting" == inherit ]]; then
    upgrade_docker_env timeout -k 1s 4s docker image inspect "$image" | upgrade_runtime_apply_setting
  else
    printf '%s\n' "$setting"
  fi
}

upgrade_same_path() {
  local actual="$1" expected="$2" parent
  [[ "$actual" != "$expected" ]] || return 0
  [[ "$actual" == /* && "${actual##*/}" == "${expected##*/}" ]] || return 1
  parent="$(cd -P -- "${actual%/*}/" 2>/dev/null && pwd -P)" || return 1
  [[ "${parent%/}/${actual##*/}" == "$expected" ]]
}

upgrade_container_layout() {
  local id="$1" data_path="$2" source
  source="$(docker inspect --format '{{json .Mounts}}' "$id" 2>/dev/null |
    jq -er '
      select(all(.[]; .Type == "bind" and ((.Propagation // "") | IN("", "rprivate")) and
        (.Destination == "/etc/awg-forge" or
        (.Destination == "/lib/modules" and .Source == "/lib/modules" and (.RW | not))))) |
      map(select(.Destination == "/etc/awg-forge")) |
      select(length == 1 and .[0].RW) | .[0].Source | strings
    ' 2>/dev/null)" || return 1
  upgrade_same_path "$source" "$data_path" || return 1
  [[ "$(docker inspect --format '{{.HostConfig.NetworkMode}}:{{len .HostConfig.Tmpfs}}' "$id" 2>/dev/null)" == "host:0" ]] ||
    return 1
  upgrade_docker_env docker inspect "$id" | upgrade_env_layout
}

upgrade_compose_can_validate_layout() {
  local probe=$'services:\n  awg-forge:\n    image: scratch\n    env_file: /dev/null\n'
  # Both config paths must return usable JSON, regardless of the flags advertised.
  printf '%s' "$probe" |
    "$@" -f - config --no-interpolate --format json awg-forge 2>/dev/null |
    jq -e '.services["awg-forge"].env_file | type == "array" and length == 1' >/dev/null 2>&1 &&
    printf '%s' "$probe" |
      "$@" -f - config --format json awg-forge 2>/dev/null |
      jq -e '.services["awg-forge"].image == "scratch"' >/dev/null 2>&1
}

upgrade_compose_path_has_project_context() {
  local path="$1"
  shift
  # Compose flattens include/extends in its service model. Parse the source as
  # an inert extension to verify where the unexpanded env_file was declared.
  {
    printf 'services:\n  awg-forge:\n    image: scratch\nx-awg-source:\n'
    sed 's/^/  /' "$COMPOSE_FILE"
  } |
    "$@" -f - config --no-interpolate --no-path-resolution --format json awg-forge 2>/dev/null |
    jq -e --arg path "$path" '
      ."x-awg-source" | select((.include // []) == []) | .services["awg-forge"] |
      .extends == null and (.env_file |
        IN($path, [$path], [{path: $path}], [{path: $path, required: true}]))
    ' >/dev/null 2>&1
}

upgrade_compose_layout() (
  local directory="$1" data_path="$2" compose="$3"
  shift 3
  local -a cli command
  read -r -a cli <<<"$compose"
  command=("${cli[@]}" "$@")
  cd -P -- "$directory" || return 1
  local path env_model='
      .services["awg-forge"] |
      {env_file, env_keys: ((.environment // {}) |
        if type == "array" then map(split("=")[0]) else keys end)}
  ' env_path='
      select(.env_keys | all(. != "DATABASE_MODE" and (contains("$") | not))) |
      .env_file | select(type == "array" and length == 1) | .[0] |
      if type == "object" then select(. == {path} or . == {path, required: true}) | .path else . end |
      strings | select(length > 0 and (contains("\n") | not) and (contains("\u0000") | not))
  '
  # Use Compose's resolved env_file path when its output retains the metadata.
  # Earlier versions expose only the model without interpolation.
  local resolved
  if resolved="$("${command[@]}" config --no-env-resolution --format json awg-forge 2>/dev/null |
    jq -ce "$env_model | select(.env_file != null)" 2>/dev/null)"; then
    path="$(jq -er "$env_path" <<<"$resolved" 2>/dev/null)" || return 1
  else
    path="$("${command[@]}" config --no-interpolate --no-path-resolution --format json awg-forge 2>/dev/null |
      jq -er "$env_model | $env_path" 2>/dev/null)" || return 1
    if [[ "$path" == *'$'* ]]; then
      upgrade_compose_path_has_project_context "$path" "${cli[@]}" || return 1
      # Resolve the original expression before normalizing path components.
      path="$(jq -n --arg path "$path" '{services: {"awg-forge": {image: "scratch", environment: {AWG_FORGE_ENV_FILE_CHECK: $path}}}}' |
        "${cli[@]}" -f - config --format json awg-forge 2>/dev/null |
        jq -er '.services["awg-forge"].environment.AWG_FORGE_ENV_FILE_CHECK | strings |
          select(length > 0 and (contains("\n") | not) and (contains("\u0000") | not))' 2>/dev/null)" || return 1
      # Compose expands home paths and cleans parent traversal before resolving symlinks.
      [[ "$path" != '~'* && "/$path/" != */../* ]] || return 1
    else
      path="$("${command[@]}" config --no-interpolate --format json awg-forge 2>/dev/null |
        jq -er "$env_model | $env_path" 2>/dev/null)" || return 1
    fi
  fi
  [[ "$path" == /* ]] || path="$directory/$path"
  upgrade_same_path "$path" "$directory/$ENV_FILE" || return 1
  "${command[@]}" config --format json awg-forge 2>/dev/null |
    jq -e --arg data "$data_path" '
      .services["awg-forge"] | select(
      .container_name == "awg-forge" and .network_mode == "host" and
      .build == null and .entrypoint == null and (.command | IN(null, ["serve"])) and
      ((.volumes_from // []) | length == 0) and ((.tmpfs // []) | length == 0) and
      ((.secrets // []) | length == 0) and ((.configs // []) | length == 0) and
      (.volumes |
        any(.[]; .target == "/etc/awg-forge" and .source == $data and (.read_only | not)) and
        all(.[]; .type == "bind" and ((.bind.propagation // "") | IN("", "rprivate")) and
          (.target == "/etc/awg-forge" or
          (.target == "/lib/modules" and .source == "/lib/modules" and .read_only))))
      ) | .environment // {}
    ' 2>/dev/null | upgrade_env_layout
)

upgrade_compose_files_match() {
  local actual="$1" directory="$2"
  local expected="$directory/$COMPOSE_FILE" base_file
  [[ "$actual" != "$expected" ]] || return 0
  base_file="$expected"
  if [[ "$actual" != "$expected,"* ]]; then
    base_file="${actual%%,*}"
    upgrade_same_path "$base_file" "$expected" || return 1
  fi
  [[ "$actual" != "$base_file" ]] || return 0

  # Compose retains the deleted image override name in the container label.
  local override="${actual#"$base_file,"}"
  local name="${override##*/}"
  [[ "$actual" == "$base_file,$override" &&
     "$name" =~ ^\.awg-forge-(rollback|upgrade)\.[[:alnum:]]{6}$ &&
     ! -e "$override" && ! -L "$override" ]] &&
    upgrade_same_path "$override" "$directory/$name"
}

upgrade_backup() {
  local backup_dir="$1" previous_image="$2"
  cp -a "$ENV_FILE" "$backup_dir/$ENV_FILE" || return 1
  chmod 600 "$backup_dir/$ENV_FILE" || return 1
  cp -a "$DATA_DIR" "$backup_dir/$DATA_DIR" || return 1
  (umask 077; printf '%s\n' "$previous_image" >"$backup_dir/previous-image-id") || return 1
  ok "upgrade backup saved to $backup_dir"
}

restore_upgrade_backup() {
  local backup_dir="$1"
  local staging
  [[ -f "$backup_dir/$ENV_FILE" && -d "$backup_dir/$DATA_DIR" ]] || return 1
  staging="$(mktemp -d .upgrade-restore.XXXXXX)" || return 1
  if ! cp -a "$backup_dir/$DATA_DIR" "$staging/$DATA_DIR" ||
     ! cp -a "$backup_dir/$ENV_FILE" "$staging/$ENV_FILE" ||
     ! chmod 600 "$staging/$ENV_FILE"; then
    rm -rf -- "$staging"
    return 1
  fi
  if [[ -e "$DATA_DIR" || -L "$DATA_DIR" ]] && ! mv -- "$DATA_DIR" "$staging/previous-data"; then
    rm -rf -- "$staging"
    return 1
  fi
  if ! mv -- "$staging/$DATA_DIR" "$DATA_DIR"; then
    if [[ -e "$staging/previous-data" || -L "$staging/previous-data" ]]; then
      mv -- "$staging/previous-data" "$DATA_DIR" ||
        warn "pre-rollback data is retained at $staging/previous-data"
    fi
    return 1
  fi
  if ! mv -f -- "$staging/$ENV_FILE" "$ENV_FILE"; then
    warn "pre-rollback data is retained at $staging/previous-data"
    return 1
  fi
  rm -rf -- "$staging" || warn "could not remove rollback staging directory $staging"
}

enable_sqlite_env() {
  set_env_value DATABASE_MODE sqlite || return 1
  ensure_env_value DATABASE_PATH /etc/awg-forge/awg-forge.db || return 1
  ensure_env_value DATABASE_DSN "" || return 1
  ensure_env_value DATABASE_RETENTION_DAYS 90 || return 1
  ensure_env_value DATABASE_BUSY_TIMEOUT 5s || return 1
  ensure_env_value DATABASE_QUERY_TIMEOUT 2s || return 1
  ensure_env_value DATABASE_MAX_OPEN_CONNS 1 || return 1
  ensure_env_value DATABASE_MAX_IDLE_CONNS 1 || return 1
  chmod 600 "$ENV_FILE"
}

upgrade_probe_settings() {
  local id="$1"
  upgrade_docker_env timeout -k 1s 4s docker inspect "$id" |
    jq -er '
      (.WEBUI_HOST // "" | if . == "" then "127.0.0.1" else . end) as $host |
      (.WEBUI_PORT // "" | if . == "" then "51821" else . end) as $port |
      select(($host | test("^[a-zA-Z0-9.:_-]+$")) and
             ($port | test("^[0-9]{1,5}$") and (tonumber | . > 0 and . <= 65535))) |
      (.APPLY_CONFIG // "") as $apply |
      [$host, $port, (if (.PASSWORD // "") == "" then "200" else "401" end),
       (if (["1", "true", "TRUE", "yes"] | index($apply)) == null then "false" else "true" end)] | @tsv
    ' 2>/dev/null
}

upgrade_warp_interface() {
  jq -er '
    if any(.tunnels[]?; .enabled == true and .egress_mode == "warp") then
      (.warp.interface_name // "" | if . == "" then "warp0" else . end) |
      select(test("^[A-Za-z][A-Za-z0-9_.-]{0,31}$") and (contains("..") | not))
    else "-" end
  ' "$DATA_DIR/state.json" 2>/dev/null
}

# Return 1 for a confirmed failure and 2 if the probe could not determine readiness.
upgrade_verify_warp() {
  local id="$1" interface reported links status
  interface="$(upgrade_warp_interface)" || return 2
  [[ "$interface" != "-" ]] || return 0
  reported="$(jq -er 'if (.warp.last_apply_error // "") == "" then "ok" else "failed" end' "$DATA_DIR/state.json" 2>/dev/null)" || return 2
  [[ "$reported" == ok ]] || return 1
  links="$(timeout -k 1s 4s docker exec "$id" ip -j link show 2>/dev/null)" || return 2
  status="$(jq -er --arg interface "$interface" '
    select(type == "array") |
    if any(.[]; .ifname == $interface and (.flags | index("UP") != null)) then "up" else "down" end
  ' <<<"$links" 2>/dev/null)" || return 2
  [[ "$status" == up ]]
}

upgrade_verify() {
  local image="$1" schema="${2:-}" verify_warp="${4:-true}"
  local id settings host port expected apply scheme mode request_host observed status initial="" consecutive=0 database_status
  local -a probe_options=(--noproxy '*')
  local deadline=$((SECONDS + 45))
  id="$(timeout -k 1s 4s docker inspect --format '{{.Id}}' "$APP_NAME" 2>/dev/null)" || return 1
  settings="$(upgrade_probe_settings "$id")" || return 1
  IFS=$'\t' read -r host port expected apply <<<"$settings"
  case "$host" in
    0.0.0.0) host=127.0.0.1 ;;
    ::) host='[::1]' ;;
    *:*) host="[$host]" ;;
  esac
  mode=off
  if [[ -e "$DATA_DIR/tls/config.json" ]]; then
    mode="$(jq -er '.mode' "$DATA_DIR/tls/config.json" 2>/dev/null)" || return 1
  fi
  request_host="$host"
  case "$mode" in
    off|reverse-proxy) scheme=http ;;
    manual)
      scheme=https
      # Manual certificates can use an operator's private CA. This local probe
      # sends no credentials and does not establish trust for browser sessions.
      probe_options+=(--insecure)
      ;;
    acme-domain|acme-ip)
      scheme=https
      request_host="$(jq -er 'if .mode == "acme-domain" then .acme_domain else .acme_ip end |
        select(test("^[a-zA-Z0-9.:_-]+$"))' "$DATA_DIR/tls/config.json" 2>/dev/null)" || return 1
      [[ "$request_host" != *:* ]] || request_host="[$request_host]"
      # Preserve certificate identity and domain SNI while connecting locally.
      probe_options+=(--connect-to "${request_host}:${port}:${host}:${port}")
      ;;
    *) return 1 ;;
  esac

  # The probe trusts no proxy headers and discards the response body.
  while (( SECONDS < deadline )); do
    observed="$(timeout -k 1s 4s docker inspect --format '{{.Image}} {{.State.Status}} {{.RestartCount}} {{.State.StartedAt}}' "$id" 2>/dev/null)" ||
      return 1
    [[ "$observed" == "$image running "* ]] || return 1
    [[ -z "${3:-}" || "$observed" == "$image running 0 "* ]] || return 1
    [[ -z "$initial" || "$observed" == "$initial" ]] || return 1
    initial="$observed"
    if status="$(curl -q --max-time 2 --silent --output /dev/null \
      "${probe_options[@]}" --write-out '%{http_code}' -- "${scheme}://${request_host}:${port}/api/state")" &&
       [[ "$status" == "$expected" ]]; then
      consecutive=$((consecutive + 1))
      if (( consecutive == 4 )); then
        if [[ -n "$schema" ]]; then
          database_status="$(timeout -k 1s 4s docker exec "$id" awg-forge db status 2>/dev/null)" || return 1
          grep -Fqx 'OK   database: sqlite' <<<"$database_status" || return 1
          grep -Fqx "$schema" <<<"$database_status" || return 1
        fi
        if [[ "$verify_warp" == true && "$apply" == true ]] && ! upgrade_verify_warp "$id"; then
          fail "WARP runtime did not become ready for enabled WARP tunnels"
          return 1
        fi
        [[ "$(timeout -k 1s 4s docker inspect --format '{{.Image}} {{.State.Status}} {{.RestartCount}} {{.State.StartedAt}}' "$id" 2>/dev/null)" == "$initial" ]]
        return
      fi
    else
      consecutive=0
    fi
    sleep 2
  done
  return 1
}

upgrade_doctor() {
  local doctor_log
  doctor_log="$(mktemp)" || return 0
  if ! timeout -k 1s 10s docker exec "$APP_NAME" awg-forge doctor >"$doctor_log" 2>&1 ||
     doctor_has_failures "$doctor_log"; then
    warn "Doctor reports issues; run docker exec $APP_NAME awg-forge doctor for diagnostics"
  else
    ok "Doctor completed"
  fi
  rm -f -- "$doctor_log"
}

upgrade_retire_retained_kernel_warp() {
  local compose="$1" override="$2" interface
  interface="$(upgrade_warp_interface)" || return 1
  [[ "$interface" != "-" ]] || return 0
  # The restored image lacks the old container's runtime files. Retire only an
  # authenticated kernel link so that image can recreate WARP from restored state.
  jq -er '.warp.private_key // "" | split("#")[0] | gsub("[ \t\n\r\f\u000b]"; "")' "$DATA_DIR/state.json" 2>/dev/null |
    timeout -k 1s 10s $compose -f "$COMPOSE_FILE" -f "$override" run --rm --no-deps --pull never -T \
      --entrypoint /bin/sh awg-forge -ec '
        case "${APPLY_CONFIG:-}" in 1|true|TRUE|yes) ;; *) exit 0 ;; esac
        iface=$1
        links=$(ip -o link show type amneziawg)
        if ! printf "%s\n" "$links" | awk -F ": " -v iface="$iface" '\''$2 == iface { found = 1 } END { exit !found }'\''; then
          exit 0
        fi
        expected=$(awg pubkey)
        actual=$(awg show "$iface" public-key)
        [ -n "$expected" ] && [ "$actual" = "$expected" ] || exit 1
        ip link delete dev "$iface"
      ' sh "$interface" >/dev/null 2>&1
}

upgrade_warp_policy_commands() {
  # Keep these identifiers in sync with internal/warp.
  local table=51821 protocol=242 rules routes
  rules="$("$@" -4 -j -N rule show table "$table" protocol "$protocol" 2>/dev/null)" || return 1
  routes="$("$@" -4 -j -N route show table all proto "$protocol" 2>/dev/null)" || return 1
  jq -rn --arg table "$table" --arg protocol "$protocol" --argjson rules "$rules" --argjson routes "$routes" '
    def ipv4: test("^[0-9]+(\\.[0-9]+){3}(/[0-9]+)?$");
    if ($rules | type) != "array" or ($routes | type) != "array" then error("invalid routing snapshot") else
      ($rules[] | select(.table == $table and .protocol == $protocol) |
        select((.src // "" | ipv4) and (.priority | type == "number")) |
        (if (.src | contains("/")) then .src else "\(.src)/\(.srclen // 32)" end) as $source |
        select($source | ipv4) |
        "rule del priority \(.priority) from \($source) lookup \($table) protocol \($protocol)"),
      ($routes[] | select(.table == $table and .protocol == $protocol) |
        select((.dst == "default" or (.dst // "" | ipv4)) and (.dev // "" | test("^[A-Za-z][A-Za-z0-9_.-]{0,31}$"))) |
        "route del \(.dst) dev \(.dev) table \($table) proto \($protocol)")
    end
  ' 2>/dev/null
}

upgrade_remove_replacement_warp_policy() {
  local compose="$1" override="$2" baseline="$3" current delta
  local -a runner
  read -r -a runner <<<"$compose"
  runner+=(-f "$COMPOSE_FILE" -f "$override" run --rm --no-deps --pull never -T --entrypoint ip awg-forge)
  current="$(upgrade_warp_policy_commands timeout -k 1s 10s "${runner[@]}")" || return 1
  delta="$(LC_ALL=C comm -23 <(printf '%s\n' "$current" | LC_ALL=C sort -u) <(printf '%s\n' "$baseline" | LC_ALL=C sort -u))" || return 1
  [[ -z "$delta" ]] || printf '%s\n' "$delta" |
    timeout -k 1s 10s "${runner[@]}" -4 -batch - >/dev/null 2>&1
}

upgrade_rollback() {
  local compose="$1"
  local backup_dir="$2"
  local previous_image="$3"
  local recreated="$4"
  local override="$5"
  local previous_warp_ready="$6"
  local baseline_warp_policy="$7"
  local replacement_apply="${8:-unknown}" warp_policy_restored=true

  warn "upgrade failed; restoring the previous installation"
  if [[ "$recreated" == "true" ]]; then
    if ! $compose stop awg-forge; then
      fail "could not stop the replacement container before restoring $backup_dir"
      return 1
    fi
  fi
  if ! restore_upgrade_backup "$backup_dir"; then
    fail "could not restore $backup_dir automatically"
    return 1
  fi
  if [[ "$recreated" == "true" ]]; then
    if ! cat >"$override" <<EOF
services:
  awg-forge:
    image: $previous_image
EOF
    then
      return 1
    fi
    if [[ "$replacement_apply" != false ]] &&
       { [[ "$baseline_warp_policy" == unknown ]] || ! upgrade_remove_replacement_warp_policy "$compose" "$override" "$baseline_warp_policy"; }; then
      warn "could not confirm removal of WARP policy installed by the replacement"
      warp_policy_restored=false
    fi
    if ! upgrade_retire_retained_kernel_warp "$compose" "$override"; then
      warn "could not retire a retained WARP kernel interface before restarting the previous image"
    fi
    if ! $compose -f "$COMPOSE_FILE" -f "$override" up -d --no-deps --force-recreate --pull never --no-build awg-forge; then
      fail "could not restart the previous image $previous_image"
      return 1
    fi
  elif ! $compose start awg-forge; then
    fail "could not restart the previous container"
    return 1
  fi
  if ! upgrade_verify "$previous_image" "" "" "$previous_warp_ready"; then
    fail "previous image did not become ready after restoring $backup_dir"
    return 1
  fi
  if [[ "$warp_policy_restored" != true ]]; then
    fail "the previous image is running, but rollback could not verify WARP policy cleanup"
    return 1
  fi
  warn "previous installation restored from $backup_dir"
}

check_upgrade_pending() {
  local marker=.awg-forge-upgrade-pending
  if [[ -e "$marker" || -L "$marker" ]]; then
    fail "an interrupted upgrade needs manual recovery; inspect $marker for the backup location"
    return 1
  fi
}

upgrade_check_tun() {
  local required
  required="$("$@" config --format json awg-forge 2>/dev/null |
    jq -r '.services["awg-forge"].devices // [] |
      any(.[]; (if type == "string" then split(":")[0] else .source end) == "/dev/net/tun")')" || return 1
  [[ "$required" == true || "$required" == false ]] || return 1
  if [[ "$required" == true ]] && ! tun_device_available; then
    fail "Compose requires /dev/net/tun; restore the device before upgrading"
    return 1
  fi
}

upgrade_locked() (
  local compose="$1" directory data_path
  local marker=.awg-forge-upgrade-pending
  local -a base target target_files
  # Use the same managed Compose project for upgrade and rollback.
  local -x COMPOSE_FILE="$COMPOSE_FILE"
  local -x COMPOSE_REMOVE_ORPHANS=false
  read -r -a base <<<"$compose"
  if ! command -v jq >/dev/null || ! command -v findmnt >/dev/null || ! command -v stat >/dev/null ||
     ! command -v timeout >/dev/null || ! command -v curl >/dev/null; then
    fail "managed upgrade requires jq, findmnt, stat, timeout, and curl"
    return 1
  fi
  require_local_upgrade_docker || return 1
  directory="$(pwd -P)" || return 1
  data_path="$(cd "$DATA_DIR" && pwd -P)" || return 1
  if ! upgrade_compose_can_validate_layout "${base[@]}"; then
    if [[ "$compose" == "docker compose" ]] && have docker-compose &&
       docker-compose version >/dev/null 2>&1 && upgrade_compose_can_validate_layout docker-compose; then
      compose=docker-compose
      base=(docker-compose)
      ok "using compatible standalone docker-compose"
    else
      fail "this Docker Compose version cannot report the required JSON config and env_file metadata; update Docker Compose and retry"
      return 1
    fi
  fi
  if ! upgrade_host_layout "$directory" "$data_path"; then
    fail "target Compose service or on-disk layout cannot be restored safely; use a manual upgrade"
    return 1
  fi
  local container_id compose_id config_files project
  if ! container_id="$(docker inspect --format '{{.Id}}' "$APP_NAME" 2>/dev/null)" ||
     [[ -z "$container_id" ]] ||
     ! project="$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$container_id" 2>/dev/null)" ||
     [[ ! "$project" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
    fail "the Compose service does not match container $APP_NAME"
    return 1
  fi
  if ! config_files="$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project.config_files"}}' "$container_id" 2>/dev/null)" ||
     ! upgrade_compose_files_match "$config_files" "$directory"; then
    fail "the running container uses a custom Compose configuration; use a manual upgrade"
    return 1
  fi
  # A previous Compose run may have derived its name from a symlink or -p.
  local -x COMPOSE_PROJECT_NAME="$project"
  if ! compose_id="$( "${base[@]}" ps -aq awg-forge 2>/dev/null)" ||
     [[ "$container_id" != "$compose_id" ]]; then
    fail "the Compose service does not match container $APP_NAME"
    return 1
  fi
  if ! upgrade_compose_layout "$directory" "$data_path" "$compose"; then
    fail "target Compose service or on-disk layout cannot be restored safely; use a manual upgrade"
    return 1
  fi
  if ! upgrade_container_layout "$container_id" "$data_path"; then
    fail "the existing container layout cannot be restored safely; use a manual upgrade"
    return 1
  fi

  local database_mode enable_sqlite=false create_missing_sqlite=false
  database_mode="$( "${base[@]}" config --format json awg-forge 2>/dev/null |
    jq -er '.services["awg-forge"].environment.DATABASE_MODE // "" | if . == "" then "off" else . end' 2>/dev/null)" || return 1
  case "$database_mode" in
    off)
      printf '\n'
      muted "SQLite is disabled. It enables traffic history, quotas, and indexed operational history."
      if confirm "Enable SQLite during this upgrade?" "n"; then
        enable_sqlite=true
        database_mode="sqlite"
      fi
      ;;
    sqlite)
      if [[ ! -f "$DATA_DIR/awg-forge.db" ]]; then
        warn "SQLite is enabled but $DATA_DIR/awg-forge.db is missing"
        if ! confirm "Create a new empty SQLite database during this upgrade?" "n"; then
          warn "upgrade cancelled before the running installation was changed"
          return 1
        fi
        create_missing_sqlite=true
      fi
      ;;
    postgres)
      fail "DATABASE_MODE=postgres is not supported by the upgrade path"
      return 1
      ;;
    *)
      fail "unsupported DATABASE_MODE"
      return 1
      ;;
  esac

  local previous_image backup_dir override target_ref target_image recreated=false schema="" migration_status
  local previous_warp_ready=true previous_warp_status=0 baseline_warp_policy=unknown target_apply
  if ! previous_image="$(docker inspect --format '{{.Image}}' "$container_id" 2>/dev/null)" ||
     [[ ! "$previous_image" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    fail "could not identify the previous image for rollback"
    return 1
  fi
  target_ref="$UPGRADE_IMAGE"
  if [[ -z "$target_ref" ]]; then
    target_ref="$( "${base[@]}" config --format json awg-forge 2>/dev/null |
      jq -er '.services["awg-forge"].image' 2>/dev/null)" || return 1
  fi
  if [[ ! "$target_ref" =~ ^[[:alnum:]][[:alnum:]./_:@-]*$ ]]; then
    fail "invalid target image reference"
    return 1
  fi
  override="$(mktemp .awg-forge-upgrade.XXXXXX)" || return 1
  trap 'rm -f -- "$override"' EXIT
  printf 'services:\n  awg-forge:\n    image: %s\n' "$target_ref" >"$override" || return 1
  target_files=(-f "$COMPOSE_FILE" -f "$override")
  target=("${base[@]}" "${target_files[@]}")
  if ! upgrade_compose_layout "$directory" "$data_path" "$compose" "${target_files[@]}"; then
    fail "target Compose service cannot be restored safely"
    return 1
  fi
  muted "Pulling the target image..."
  if ! "${target[@]}" pull awg-forge; then
    fail "could not pull the target image; the running installation was not changed"
    return 1
  fi
  if ! target_image="$(docker image inspect --format '{{.Id}}' "$target_ref" 2>/dev/null)" ||
     [[ ! "$target_image" =~ ^sha256:[0-9a-f]{64}$ ]] ||
     ! docker image inspect --format '{{json .Config.Volumes}}' "$target_image" 2>/dev/null |
        jq -e '(keys? // []) | all(. == "/etc/awg-forge")' >/dev/null 2>&1 ||
     ! upgrade_docker_env docker image inspect "$target_image" | upgrade_env_layout; then
    fail "could not verify a managed target image"
    return 1
  fi
  # Pin both the migration and the replacement to the image we inspected.
  printf 'services:\n  awg-forge:\n    image: %s\n' "$target_image" >"$override" || return 1
  if ! upgrade_compose_layout "$directory" "$data_path" "$compose" "${target_files[@]}"; then
    fail "pinned target Compose service cannot be restored safely"
    return 1
  fi
  # Docker's saved bind path can resolve to a different directory than the live mount.
  # Do not follow a symlink at data itself: cp -a would copy the link.
  local host_data_identity mounted_data_identity
  if ! host_data_identity="$(stat -c '%d:%i' -- "$DATA_DIR" 2>/dev/null)" ||
     ! mounted_data_identity="$(timeout -k 1s 4s docker exec "$container_id" stat -c '%d:%i' -- /etc/awg-forge 2>/dev/null)" ||
     [[ ! "$host_data_identity" =~ ^[0-9]+:[0-9]+$ || "$host_data_identity" != "$mounted_data_identity" ]]; then
    fail "could not verify that the running container uses this data directory; check the installation path and bind mount"
    return 1
  fi
  # A rollback must recover the old installation, including WARP if it was ready before the stop.
  upgrade_verify_warp "$container_id" || previous_warp_status=$?
  if [[ "$previous_warp_status" == 1 ]]; then
    previous_warp_ready=false
  elif [[ "$previous_warp_status" != 0 ]]; then
    warn "could not determine baseline WARP readiness; rollback will require WARP readiness"
  fi
  target_apply="$(upgrade_target_runtime_apply "$target_image" "${target[@]}")" || target_apply=unknown
  if [[ "$target_apply" != false ]]; then
    baseline_warp_policy="$(upgrade_warp_policy_commands timeout -k 1s 4s docker exec "$container_id" ip)" || baseline_warp_policy=unknown
  fi
  upgrade_check_tun "${target[@]}" || return 1
  backup_dir="$(mktemp -d "upgrade-backup-$(date -u +%Y%m%d-%H%M%S).XXXXXX")" || return 1
  if ! "${base[@]}" stop awg-forge; then
    fail "could not stop the current container"
    return 1
  fi
  if [[ "$(docker inspect --format '{{.State.Running}}' "$container_id" 2>/dev/null)" != false ]]; then
    fail "could not confirm the previous container is stopped"
    "${base[@]}" start awg-forge || fail "could not restart the previous container"
    return 1
  fi
  if ! upgrade_backup "$backup_dir" "$previous_image"; then
    fail "could not complete the upgrade backup at $backup_dir"
    "${base[@]}" start awg-forge || fail "could not restart the previous container"
    return 1
  fi
  if ! (umask 077; set -o noclobber; printf '%s\n' "$backup_dir" >"$marker"); then
    fail "could not record the recovery location at $backup_dir"
    "${base[@]}" start awg-forge || fail "could not restart the previous container"
    return 1
  fi
  if $enable_sqlite || $create_missing_sqlite; then
    if ! enable_sqlite_env || ! upgrade_compose_layout "$directory" "$data_path" "$compose" "${target_files[@]}"; then
      fail "could not update SQLite settings with a safe Compose layout"
      upgrade_rollback "$compose" "$backup_dir" "$previous_image" "$recreated" "$override" "$previous_warp_ready" "$baseline_warp_policy" && rm -f -- "$marker"
      return 1
    fi
  fi
  if [[ "$database_mode" == "sqlite" ]]; then
    muted "Applying SQLite migrations..."
    if ! migration_status="$( "${target[@]}" run --rm --no-deps --pull never -T awg-forge db migrate 2>/dev/null)" ||
       ! grep -Fqx 'OK   database: sqlite' <<<"$migration_status" ||
       ! schema="$(grep -Ex 'OK   schema: [1-9][0-9]*' <<<"$migration_status")"; then
      fail "SQLite migration failed"
      upgrade_rollback "$compose" "$backup_dir" "$previous_image" "$recreated" "$override" "$previous_warp_ready" "$baseline_warp_policy" && rm -f -- "$marker"
      return 1
    fi
  fi

  recreated=true
  if ! "${target[@]}" up -d --no-deps --force-recreate --pull never --no-build awg-forge ||
     ! upgrade_verify "$target_image" "$schema" fresh; then
    fail "replacement container, WARP, or SQLite did not become ready"
    local replacement_apply
    if ! replacement_apply="$(upgrade_docker_env timeout -k 1s 4s docker inspect "$APP_NAME" |
      upgrade_runtime_apply_setting)"; then
      replacement_apply=unknown
      # An unavailable container can still have a confirmed disabled apply mode.
      if [[ "$target_apply" == false ]] &&
         [[ "$(upgrade_target_runtime_apply "$target_image" "${target[@]}")" == false ]]; then
        replacement_apply=false
      fi
    fi
    upgrade_rollback "$compose" "$backup_dir" "$previous_image" "$recreated" "$override" "$previous_warp_ready" "$baseline_warp_policy" "$replacement_apply" && rm -f -- "$marker"
    return 1
  fi
  rm -f -- "$marker" || return 1
  upgrade_doctor
  ok "upgrade completed"
  muted "If the Web UI asks you to sign in, use admin (or WEBUI_USERNAME if configured) with your existing password."
  if [[ "$database_mode" == "sqlite" ]]; then
    ok "SQLite is enabled and migrated"
  fi
)

relay_compose() {
  docker compose --project-name "awg-forge-relay-$relay_id" --project-directory "$relay_dir" -f "$1" "${@:2}"
}

relay_runtime_mount() {
  local label
  label="$(selinux_volume_suffix)"
  if [[ -n "$label" ]]; then
    # Compose sends this form via HostConfig.Binds, which preserves :Z.
    # relay_main checks and creates the private source directory first.
    printf '      - ./runtime:/var/lib/awg-forge-relay%s\n' "$label"
    return
  fi
  cat <<'YAML'
      - type: bind
        source: ./runtime
        target: /var/lib/awg-forge-relay
        bind:
          create_host_path: false
YAML
}

relay_write_compose() {
  local file="$1" runtime_mount
  runtime_mount="$(relay_runtime_mount)" || return 1
  cat > "$file" <<YAML
services:
  relay:
    image: ghcr.io/astronaut808/awg-forge:${version#v}
    network_mode: host
    read_only: true
    cap_drop: [ALL]
    cap_add: [NET_ADMIN]
    security_opt: [no-new-privileges:true]
    tmpfs:
      - /run
      - /etc/awg-forge
    volumes:
$runtime_mount
    command: ["relay", "serve", "$relay_id", "$listen_port", "$target_host", "$target_port", "$local_ip", "$interface"]
    healthcheck:
      test: ["CMD", "/usr/local/bin/udp-relay.sh", "status", "$relay_id", "$listen_port", "$target_host", "$target_port", "$local_ip", "$interface"]
      interval: 2s
      timeout: 10s
      retries: 5
    stop_grace_period: 40s
    restart: unless-stopped
    logging:
      driver: local
YAML
}

relay_validate() {
  local image="$1"
  shift
  # A one-off Compose container would relabel the live container's private
  # runtime directory on SELinux hosts. Validation only needs host networking.
  docker run --rm --pull never --network host --cap-drop ALL --cap-add NET_ADMIN \
    --security-opt no-new-privileges --read-only --tmpfs /run --tmpfs /etc/awg-forge \
    "$image" relay validate "$@"
}

relay_runtime_action() {
  local file="$1" action="$2" args
  args="$(relay_compose "$file" config --format json | jq -er '.services.relay.command | .[2:] | @tsv')" || return 1
  local -a rule_args
  read -r -a rule_args <<< "$args"
  if [[ "$action" == status || "$action" == diagnose ]]; then
    relay_compose "$file" ps || return 1
    relay_compose "$file" exec -T relay /usr/local/bin/udp-relay.sh "$action" "${rule_args[@]}"
    return
  fi
  relay_compose "$file" down || return 1
  relay_compose "$file" run --no-deps --rm -T relay relay remove "${rule_args[@]}"
}

relay_stop_for_replacement() {
  # Keep the last installed DNAT rule available to the new image. A legacy
  # container can remove it on SIGTERM without clearing its conntrack entries.
  relay_compose "$current" kill -s SIGKILL relay &&
    relay_compose "$current" down &&
    relay_runtime_action "$next" remove
}

# Both files use the same project. Compare service hashes because renaming
# compose.next.yaml leaves the original config path in the container labels.
relay_live_config() {
  local containers
  containers="$(docker ps -aq --filter "label=com.docker.compose.project=awg-forge-relay-$relay_id" \
    --filter label=com.docker.compose.service=relay --filter label=com.docker.compose.oneoff=False)" || return 1
  [[ -n "$containers" ]] || return 0
  [[ "$containers" =~ ^[0-9a-f]+$ ]] || { fail "multiple containers found for relay $relay_id"; return 1; }
  local actual file expected
  actual="$(docker inspect --format '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$containers")" || return 1
  for file in "$current" "$next"; do
    [[ -f "$file" ]] || continue
    expected="$(relay_compose "$file" config --hash relay)" || return 1
    if [[ "$expected" == "relay $actual" && "$actual" =~ ^[0-9a-f]{64}$ ]]; then
      printf '%s\n' "$file"
      return
    fi
  done
  fail "unexpected Compose configuration for relay $relay_id"
  return 1
}

relay_restore() {
  if ! relay_runtime_action "$current" status >/dev/null 2>&1; then
    relay_compose "$current" up -d --force-recreate --wait --wait-timeout 45
  fi
}

relay_remove_pending() {
  local image
  image="$(relay_compose "$next" config --images relay)" || return 1
  # An interrupted pull can leave the draft before an image or container exists.
  if docker image inspect "$image" >/dev/null 2>&1; then
    relay_runtime_action "$next" remove || return 1
  fi
}

relay_forget_legacy_receipt() {
  local file="$relay_root/.removed-$1"
  [[ "$1" =~ ^[a-f0-9]{16}$ ]] || return 1
  if relay_known_path "$file"; then
    relay_private_file "$file" && rm -- "$file" && sync -- "$relay_root" || return 1
  fi
}

relay_legacy_file_identity() {
  if relay_known_path "$1"; then
    relay_private_file "$1" && stat -c '%d:%i:%z' "$1" || return 1
  fi
}

relay_legacy_cleanup_verified() {
  local rules
  relay_project_absent "awg-forge-relay-$relay_id" || return 1
  rules="$(timeout 6 iptables-save)" || return 1
  [[ "$rules" != *"awg-forge-relay-$relay_id-"* ]]
}

relay_write_legacy_receipt() {
  local active pending directory
  relay_legacy_cleanup_verified || return 1
  directory="$(stat -c '%d:%i' "$relay_dir")" || return 1
  active="$(relay_legacy_file_identity "$current")" && pending="$(relay_legacy_file_identity "$next")" || return 1
  jq -cn --arg id "$relay_id" --arg directory "$directory" --arg active "$active" --arg pending "$pending" \
    '{id:$id,directory:$directory,active:$active,pending:$pending}' | relay_atomic_write "$1"
}

relay_legacy_runtime_empty() {
  local contents
  if relay_known_path "$relay_dir/runtime"; then
    relay_private_dir "$relay_dir/runtime" || return 1
    contents="$(find "$relay_dir/runtime" -mindepth 1 -maxdepth 1 -print -quit)" && [[ -z "$contents" ]] || return 1
  fi
}

relay_legacy_receipt_matches() {
  local active pending directory="" contents
  relay_private_file "$1" && relay_legacy_runtime_empty || return 1
  if relay_known_path "$relay_dir"; then
    relay_private_dir "$relay_dir" || return 1
    directory="$(stat -c '%d:%i' "$relay_dir")" || return 1
    contents="$(find "$relay_dir" -mindepth 1 -maxdepth 1 ! -name runtime ! -name compose.yaml \
      ! -name compose.next.yaml -print -quit)" && [[ -z "$contents" ]] || return 1
  fi
  active="$(relay_legacy_file_identity "$current")" && pending="$(relay_legacy_file_identity "$next")" || return 1
  # A retry can find either Compose file missing after an interrupted unlink.
  # A replacement file must go through its own cleanup.
  jq -es --arg id "$relay_id" --arg directory "$directory" --arg active "$active" --arg pending "$pending" '
    length == 1 and (.[0] | .id == $id and (.directory | test("^[0-9]+:[0-9]+$")) and
    ($directory == "" or .directory == $directory) and (.active | type == "string") and
    (.pending | type == "string") and (.active != "" or .pending != "") and
    ($active == "" or .active == $active) and ($pending == "" or .pending == $pending))
  ' "$1" >/dev/null
}

relay_legacy_receipt_valid() {
  local disk
  ! relay_known_path "$manager_owner/$relay_id.release" || return 1
  relay_legacy_receipt_matches "$1" || return 1
  disk="$(relay_disk_state)" || return 1
  jq -e --arg id "$relay_id" '
    .entries[$id] == null and .reserved_tokens[$id] == null and
    (all(.transactions[]; (.id != $id and .next.token != $id) or
      ((.step // "") == "" and (.phase == "COMMITTED" or .phase == "ROLLED_BACK")))) and
    (.tombstones[$id] == null or any(.transactions[]; .id == $id and
      .action == "migrate-to-legacy" and .phase == "COMMITTED"))
  ' <<<"$disk" >/dev/null && relay_legacy_cleanup_verified
}

relay_finish_legacy_remove() {
  if [[ -d "$relay_dir/runtime" ]]; then rmdir -- "$relay_dir/runtime" || return 1; fi
  rm -f -- "$current" "$next" && rmdir -- "$relay_dir"
}

relay_remove_installation() {
  local live="$1" cleanup_config="$current" image
  [[ -f "$current" || -f "$next" ]] || return 0
  if [[ -n "${2:-}" ]] && ! timeout 6 iptables-save >/dev/null; then
    fail "cannot inspect relay firewall rules; retry removal when iptables-save is available"
    return 1
  fi
  if [[ -f "$next" ]]; then
    image="$(relay_compose "$next" config --images relay)" || return 1
    if [[ "$live" == "$next" ]] || docker image inspect "$image" >/dev/null 2>&1; then
      cleanup_config="$next"
    elif [[ -n "${2:-}" ]]; then
      fail "cannot verify pending relay image; inspect $relay_dir"
      return 1
    fi
  fi
  if [[ "$cleanup_config" == "$next" && "$live" == "$current" ]]; then
    relay_stop_for_replacement || return 1
  elif [[ -f "$cleanup_config" ]]; then
    relay_runtime_action "$cleanup_config" remove || return 1
  fi
  # A pending replacement can use a different port. Confirm cleanup for
  # both configurations before recording a successful removal.
  if [[ -n "${2:-}" && "$cleanup_config" == "$next" && -f "$current" ]]; then
    relay_runtime_action "$current" remove || return 1
  fi
  if [[ -n "${2:-}" ]]; then
    relay_legacy_runtime_empty && relay_write_legacy_receipt "$2" || return 1
  fi
  relay_finish_legacy_remove
}

relay_recover_update() {
  local live
  live="$(relay_live_config)" || return 1
  if [[ "$live" == "$next" ]] && relay_runtime_action "$next" status >/dev/null 2>&1; then
    mv -f -- "$next" "$current" || return 1
    ok "recovered the new configuration for relay $relay_id"
    return
  fi
  if [[ "$live" == "$next" ]]; then
    relay_runtime_action "$next" remove || return 1
  elif [[ -z "$live" ]]; then
    relay_remove_pending || return 1
  fi
  if [[ -f "$current" ]]; then
    relay_restore || return 1
  fi
  rm -- "$next"
}

relay_check_local_awg_ports() {
  local port="$1" containers container data_dir state_file occupied
  local -a state_files=("$INSTALL_DIR_DEFAULT/data/state.json")
  containers="$(docker ps -aq --filter label=com.docker.compose.service=awg-forge)" || return 1
  for container in $containers; do
    data_dir="$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/etc/awg-forge"}}{{.Source}}{{end}}{{end}}' "$container")" || return 1
    if [[ "$data_dir" == /* ]]; then
      state_files+=("$data_dir/state.json")
    fi
  done
  for state_file in "${state_files[@]}"; do
    [[ -f "$state_file" ]] || continue
    occupied="$(jq -r --argjson port "$port" 'any(.tunnels[]; .listen_port == $port)' "$state_file")" ||
      { fail "cannot inspect local AWG Forge listen ports"; return 1; }
    if [[ "$occupied" == true ]]; then
      fail "UDP port $port is configured on the local AWG Forge server"
      return 1
    fi
  done
}

# Resolve the exact official release once. Persist its registry digest and
# platform image ID before using it. Existing installations never follow tags.
RELAY_MANAGER_VERSION=v0.22.0
RELAY_IMAGE_REPO=ghcr.io/astronaut808/awg-forge
RELAY_MANAGER_IMAGE_REPO="$RELAY_IMAGE_REPO"
RELAY_MANAGER_PROJECT=awg-forge-relay-manager
RELAY_MANAGER_STORE=/var/lib/awg-forge-relay-manager
RELAY_MANAGER_HOST=/var/lib/awg-forge-relay-host

relay_supported_panel() {
  [[ "$1" =~ ^v0\.21\.[0-5]$ || "$1" == "$RELAY_MANAGER_VERSION" ]]
}

relay_private_file() {
  [[ -f "$1" && ! -L "$1" && "$(stat -c '%u:%a:%h' "$1")" == 0:600:1 ]]
}

relay_private_dir() {
  [[ -d "$1" && ! -L "$1" && "$(stat -c '%u:%a' "$1")" == 0:700 ]]
}

relay_known_path() {
  [[ -e "$1" || -L "$1" ]]
}

relay_atomic_write() {
  local file="$1" tmp
  tmp="$(mktemp "${file%/*}/.write.XXXXXX")" || return 1
  if ! cat >"$tmp" || ! sync -- "$tmp" || ! mv -fT -- "$tmp" "$file"; then
    rm -f -- "$tmp"
    return 1
  fi
  sync -- "${file%/*}"
}

relay_project_id() {
  local ids
  ids="$(timeout 10 docker ps -aq --no-trunc --filter "label=com.docker.compose.project=$1")" || return 1
  [[ -z "$ids" || "$ids" =~ ^[0-9a-f]{64}$ ]] || { fail "ambiguous Docker project $1"; return 1; }
  printf '%s' "$ids"
}

relay_project_absent() {
  local container
  container="$(relay_project_id "$1")" && [[ -z "$container" ]]
}

relay_guard_valid() {
  local contents
  relay_private_dir "$1" && relay_private_dir "$1/compose.next.yaml" &&
    contents="$(find "$1/compose.next.yaml" -mindepth 1 -maxdepth 1 -print -quit)" && [[ -z "$contents" ]]
}

relay_guard_create() {
  local dir="$relay_root/$1"
  if ! relay_known_path "$dir"; then
    mkdir -m 700 -- "$dir" && sync -- "$relay_root" || return 1
  fi
  relay_private_dir "$dir" || return 1
  if ! relay_known_path "$dir/compose.next.yaml"; then
    mkdir -m 700 -- "$dir/compose.next.yaml" && sync -- "$dir" || return 1
  fi
  relay_guard_valid "$dir"
}

relay_host_paths() {
  local path
  for path in "$manager_dir" "$manager_store" "$manager_owner"; do
    if relay_known_path "$path"; then
      relay_private_dir "$path" || { fail "unsafe relay directory $path"; return 1; }
    fi
  done
  for path in "$manager_install" "$manager_compose" "$manager_upgrade" "$manager_store/state.json"; do
    if relay_known_path "$path"; then
      relay_private_file "$path" || { fail "unsafe relay file $path"; return 1; }
    fi
  done
}

relay_owner() {
  local id="$1" path="$relay_root/$1" owner="$manager_owner/$1.json" token container=""
  if [[ "$docker_available" == true ]]; then
    container="$(relay_project_id "awg-forge-relay-$id")" || return 1
  fi
  if relay_known_path "$owner"; then
    relay_private_file "$owner" || return 1
    token="$(jq -er --arg id "$id" 'select(.id == $id) | .token | select(test("^[a-f0-9]{16}$"))' "$owner")" || return 1
    if ! relay_private_file "$manager_owner/$token.token" ||
      [[ "$(cat -- "$manager_owner/$token.token")" != "$id" ]] ||
      ! relay_guard_valid "$path" || ! relay_guard_valid "$relay_root/$token" ||
      relay_known_path "$path/compose.yaml" || relay_known_path "$relay_root/$token/compose.yaml" ||
      relay_known_path "$relay_root/$token/runtime" || [[ -n "$container" ]]; then
      printf '%s' recovery
      return
    fi
    if [[ "$docker_available" == true ]]; then
      container="$(relay_project_id "awg-forge-relay-$token")" || return 1
      if [[ -n "$container" ]]; then printf '%s' recovery; return; fi
    fi
    local state
    state="$(relay_disk_state)" || return 1
    if jq -e --arg id "$id" --arg token "$token" '
      (.entries[$id] // .tombstones[$id]) as $entry |
      if $entry != null then $entry.token == $token
      else any(.transactions[]; .id == $id and .next.token == $token) end
    ' <<<"$state" >/dev/null; then
      printf '%s' shared
    else
      printf '%s' recovery
    fi
    return
  fi
  if relay_known_path "$manager_owner/$id.token"; then
    printf '%s' token
    return
  fi
  if ! relay_known_path "$path"; then
    [[ -z "$container" ]] || { printf '%s' recovery; return; }
    printf '%s' free
    return
  fi
  if relay_private_dir "$path" && { [[ -f "$path/compose.yaml" && ! -L "$path/compose.yaml" ]] ||
      [[ -f "$path/compose.next.yaml" && ! -L "$path/compose.next.yaml" ]]; }; then
    printf '%s' legacy
  else
    printf '%s' recovery
  fi
}

relay_legacy_token_free() {
  local id="$1" rules
  [[ "$(relay_owner "$id")" == free ]] || return 1
  rules="$(timeout 6 iptables-save)" || return 1
  [[ "$rules" != *"awg-forge-relay-$id-"* ]]
}

relay_random_hex() { od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'; }
relay_hash() { sha256sum | cut -d ' ' -f 1; }

relay_new_token() {
  local token n
  for ((n=0; n<16; n++)); do
    token="$(relay_random_hex 8)" || return 1
    [[ "$token" =~ ^[0-9a-f]{16}$ && "$token" != "$relay_id" ]] || continue
    if relay_legacy_token_free "$token"; then
      printf '%s' "$token"
      return
    fi
  done
  return 1
}

relay_manager_manifest() {
  local version="$1" response manifest digest
  [[ "$version" == "$RELAY_MANAGER_VERSION" ]] || return 1
  response="$(curl -q -sSL --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 30 \
    --write-out '\n%{http_code}:%{num_redirects}' \
    --max-filesize 4096 "https://github.com/astronaut808/awg-forge/releases/download/$version/relay-manager-linux-amd64.json")" || return 1
  # Only a direct GitHub 404 can mean the release has yet to be published.
  [[ "$response" == *$'\n'* ]] || return 1
  case "${response##*$'\n'}" in
    404:0) return 2 ;;
    200:*) manifest="${response%$'\n'*}" ;;
    *) return 1 ;;
  esac
  digest="$(jq -ers --arg version "$version" --arg repo "$RELAY_MANAGER_IMAGE_REPO" '
    select(length == 1) | .[0] | select(.schema == 1 and .version == $version) |
    .image | select(startswith($repo + "@sha256:") and test("@sha256:[a-f0-9]{64}$"))
  ' <<<"$manifest")" || return 1
  [[ "$digest" == "$RELAY_MANAGER_IMAGE_REPO"@sha256:* && "$digest" =~ @sha256:[a-f0-9]{64}$ ]] || return 1
  printf '%s' "$digest"
}

relay_manager_resolve() {
  local version="$1" digest inspect image_id status=0
  [[ "$version" == "$RELAY_MANAGER_VERSION" ]] || { fail "unsupported relay manager release $version"; return 1; }
  digest="$(relay_manager_manifest "$version")" || status=$?
  if (( status != 0 )); then
    if (( status == 2 )); then
      warn "official relay manager release manifest $version returned HTTP 404" >&2
      return 2
    fi
    fail "official relay manager release manifest $version is unavailable or invalid"
    return 1
  fi
  if ! timeout 110 docker pull --platform linux/amd64 "$digest" >&2; then
    fail "official relay manager image $digest is unavailable"
    return 1
  fi
  inspect="$(docker image inspect "$digest")" || return 1
  image_id="$(jq -er --arg digest "$digest" '
    .[0] | select(.Os == "linux" and .Architecture == "amd64" and (.RepoDigests | index($digest))) |
    .Id | select(test("^sha256:[a-f0-9]{64}$"))
  ' <<<"$inspect")" || return 1
  relay_manager_probe "$digest" || return 1
  jq -cn --arg version "$version" --arg digest "$digest" --arg image_id "$image_id" \
    '{version:$version,digest:$digest,image_id:$image_id}' || return 1
}

relay_manager_probe() {
  local capabilities
  capabilities="$(timeout 20 docker run --rm --pull never --network none --read-only --cap-drop ALL \
    --security-opt no-new-privileges "$1" relay-manager version)" || return 1
  jq -e '.v == 1 and .schema == 1 and .code == "OK"' <<<"$capabilities" >/dev/null
}

relay_manager_installation() {
  local installation
  relay_private_file "$manager_install" || return 1
  installation="$(jq -ce --arg repo "$RELAY_MANAGER_IMAGE_REPO" '
    select(.digest | startswith($repo + "@sha256:") and test("@sha256:[a-f0-9]{64}$")) |
    select(.image_id | test("^sha256:[a-f0-9]{64}$")) |
    select(.identity | test("^[a-f0-9]{32}$")) |
    select(.version | test("^v[0-9]+[.][0-9]+[.][0-9]+$"))
  ' "$manager_install")" || return 1
  printf '%s' "$installation"
}

relay_manager_write_compose() {
  local installation="$1" staged="${2:-false}" digest identity label staged_arg=""
  digest="$(jq -er '.digest' <<<"$installation")" || return 1
  identity="$(jq -er '.identity' <<<"$installation")" || return 1
  label="$(selinux_volume_suffix)" || return 1
  [[ "$staged" == false ]] || staged_arg=', "--staged"'
  cat <<YAML
services:
  relay:
    image: $digest
    pull_policy: never
    network_mode: host
    read_only: true
    cap_drop: [ALL]
    cap_add: [NET_ADMIN]
    security_opt: [no-new-privileges:true]
    tmpfs:
      - /run
      - /etc/awg-forge
    volumes:
      - $manager_store:$RELAY_MANAGER_STORE$label
      - $relay_root:$RELAY_MANAGER_HOST:ro
    labels:
      io.awg-forge.relay-installation: "$identity"
    command: ["relay-manager", "serve", "--image", "$digest"$staged_arg]
    healthcheck:
      test: ["CMD", "awg-forge", "relay-manager", "health"]
      interval: 15s
      timeout: 5s
      retries: 3
    restart: unless-stopped
    logging:
      driver: local
YAML
}

relay_manager_inspect() {
  local container="$1" file="$2" installation="$3" hash inspected
  [[ "$container" =~ ^[a-f0-9]{64}$ ]] || return 1
  hash="$(timeout 10 docker compose --project-name "$RELAY_MANAGER_PROJECT" --project-directory "$manager_dir" \
    -f "$file" config --hash relay)" || return 1
  hash="${hash#relay }"
  [[ "$hash" =~ ^[a-f0-9]{64}$ ]] || return 1
  inspected="$(timeout 10 docker inspect --type container "$container")" || return 1
  jq -ce --arg container "$container" --arg hash "$hash" --arg project "$RELAY_MANAGER_PROJECT" \
    --arg dir "$manager_dir" --arg file "$file" --arg store "$manager_store" --arg root "$relay_root" \
    --arg store_dest "$RELAY_MANAGER_STORE" --arg root_dest "$RELAY_MANAGER_HOST" \
    --argjson install "$installation" '
      .[0] | select(.Id == $container and .Image == $install.image_id and .Config.Image == $install.digest) |
      select(.HostConfig.NetworkMode == "host" and .HostConfig.ReadonlyRootfs and (.HostConfig.Privileged | not)) |
      select(.Config.Labels | .["com.docker.compose.project"] == $project and
        .["com.docker.compose.service"] == "relay" and (.["com.docker.compose.oneoff"] | ascii_downcase) == "false" and
        .["com.docker.compose.project.working_dir"] == $dir and .["com.docker.compose.project.config_files"] == $file and
        .["com.docker.compose.config-hash"] == $hash and .["io.awg-forge.relay-installation"] == $install.identity) |
      select(.Mounts | length == 2 and
        any(.[]; .Type == "bind" and .Source == $store and .Destination == $store_dest and .RW) and
        any(.[]; .Type == "bind" and .Source == $root and .Destination == $root_dest and (.RW | not)))
  ' <<<"$inspected"
}

relay_manager_online() {
  local request="$1" container inspect
  container="$(relay_project_id "$RELAY_MANAGER_PROJECT")" && [[ -n "$container" ]] || return 1
  inspect="$(relay_manager_inspect "$container" "$manager_compose" "$manager_metadata")" || return 1
  jq -e '.State.Running and (.State.Paused | not) and (.State.Restarting | not)' <<<"$inspect" >/dev/null || return 1
  timeout 25 docker compose --project-name "$RELAY_MANAGER_PROJECT" --project-directory "$manager_dir" \
    -f "$manager_compose" exec -T relay awg-forge relay-manager rpc <<<"$request"
}

relay_manager_offline() {
  local request="$1" image_id label
  image_id="$(jq -er '.image_id' <<<"$manager_metadata")" || return 1
  label="$(selinux_volume_suffix)" || return 1
  timeout 30 docker run --rm -i --pull never --network host --read-only --cap-drop ALL --cap-add NET_ADMIN \
    --security-opt no-new-privileges --tmpfs /run --tmpfs /etc/awg-forge \
    --volume "$manager_store:$RELAY_MANAGER_STORE$label" \
    --volume "$relay_root:$RELAY_MANAGER_HOST:ro" "$image_id" relay-manager offline <<<"$request"
}

relay_manager_call() {
  local request="$1" response status=0
  if [[ "$manager_mode" == offline ]]; then
    response="$(relay_manager_offline "$request")" || status=$?
  else
    response="$(relay_manager_online "$request")" || status=$?
  fi
  if [[ "$status" == 0 ]] && jq -e '.code == "OK"' <<<"$response" >/dev/null; then
    printf '%s' "$response"
    return
  fi
  if ! jq -er '.code // empty' <<<"$response" >&2; then
    fail "relay manager request failed"
  fi
  return 1
}

relay_manager_wait() {
  local n
  for ((n=0; n<20; n++)); do
    if relay_manager_online '{"v":1,"op":"health"}' >/dev/null 2>&1; then
      return
    fi
    sleep 1
  done
  return 1
}

relay_manager_ensure_image() {
  local digest image_id
  digest="$(jq -er '.digest' <<<"$1")" &&
    image_id="$(jq -er '.image_id' <<<"$1")" || return 1
  [[ "$digest" == "$RELAY_MANAGER_IMAGE_REPO"@sha256:* && "$digest" =~ @sha256:[a-f0-9]{64}$ &&
    "$image_id" =~ ^sha256:[a-f0-9]{64}$ ]] || return 1
  if ! docker image inspect "$digest" >/dev/null 2>&1; then
    # A tag move or image GC can drop the local manifest reference. Pull
    # only the already recorded digest and verify the original image ID.
    timeout 110 docker pull --platform linux/amd64 "$digest" >&2 || return 1
  fi
  [[ "$(docker image inspect --format '{{.Id}}' "$digest")" == "$image_id" ]] || return 1
}

relay_manager_start() {
  local container inspect
  relay_manager_ensure_image "$manager_metadata" || return 1
  relay_private_file "$manager_compose" || return 1
  if ! relay_manager_write_compose "$manager_metadata" | cmp -s - "$manager_compose" &&
    ! relay_manager_write_compose "$manager_metadata" true | cmp -s - "$manager_compose"; then
    fail "unexpected relay manager Compose configuration"
    return 1
  fi
  container="$(relay_project_id "$RELAY_MANAGER_PROJECT")" || return 1
  if [[ -n "$container" ]]; then
    inspect="$(relay_manager_inspect "$container" "$manager_compose" "$manager_metadata")" || return 1
    if jq -e '.State.Status == "exited" or .State.Status == "created"' <<<"$inspect" >/dev/null; then
      timeout 10 docker update --restart=unless-stopped "$container" >/dev/null &&
        timeout 20 docker start "$container" >/dev/null || return 1
    fi
  else
    timeout 45 docker compose --project-name "$RELAY_MANAGER_PROJECT" --project-directory "$manager_dir" \
      -f "$manager_compose" up -d --no-deps --pull never --no-recreate relay >&2 || return 1
  fi
  relay_manager_wait
}

relay_manager_bootstrap() {
  local identity result existing status=0
  if have getenforce && [[ "$(getenforce)" == Enforcing ]]; then
    fail "shared relay requires a host with SELinux permissive or disabled"
    return 1
  fi
  if relay_known_path "$manager_install"; then
    manager_metadata="$(relay_manager_installation)" || return 1
  else
    existing="$(relay_project_id "$RELAY_MANAGER_PROJECT")" || return 1
    [[ -z "$existing" && ! -e "$manager_store/state.json" && ! -e "$manager_compose" ]] || return 1
    result="$(relay_manager_resolve "$RELAY_MANAGER_VERSION")" || status=$?
    if (( status != 0 )); then
      if (( status == 2 )) && ! relay_known_path "$manager_dir"; then return 2; fi
      return 1
    fi
    identity="$(relay_random_hex 16)" || return 1
    manager_metadata="$(jq -ce --arg identity "$identity" '. + {identity:$identity}' <<<"$result")" || return 1
    mkdir -p -- "$manager_dir" "$manager_store" "$manager_owner" && sync -- "$relay_root" "$manager_dir" || return 1
    relay_atomic_write "$manager_install" <<<"$manager_metadata" || return 1
  fi
  if ! relay_known_path "$manager_compose"; then
    relay_manager_write_compose "$manager_metadata" | relay_atomic_write "$manager_compose" || return 1
  fi
  relay_manager_start || return 1
}

relay_disk_state() {
  local file="$manager_store/state.json"
  if ! relay_known_path "$file"; then
    printf '%s' '{"schema":1,"revision":0,"entries":{},"tombstones":{},"transactions":{}}'
    return
  fi
  relay_private_file "$file" &&
    jq -ce 'select(.schema == 1 and (.revision | type) == "number" and (.entries | type) == "object" and
      (.tombstones | type) == "object" and (.transactions | type) == "object")' "$file"
}

relay_manager_mode() {
  local container inspect
  manager_metadata="$(relay_manager_installation)" || return 1
  container="$(relay_project_id "$RELAY_MANAGER_PROJECT")" || return 1
  manager_mode=offline
  [[ -n "$container" ]] || return 0
  inspect="$(relay_manager_inspect "$container" "$manager_compose" "$manager_metadata")" || return 1
  if jq -e '.State.Running and (.State.Paused | not) and (.State.Restarting | not)' <<<"$inspect" >/dev/null; then
    manager_mode=online
  elif ! jq -e '(.State.Status == "exited" or .State.Status == "created") and .State.Pid == 0' <<<"$inspect" >/dev/null; then
    return 1
  elif [[ "$1" == mutate ]]; then
    timeout 10 docker update --restart=no "$container" >/dev/null || return 1
    inspect="$(relay_manager_inspect "$container" "$manager_compose" "$manager_metadata")" || return 1
    jq -e '(.State.Status == "exited" or .State.Status == "created") and .State.Pid == 0 and
      .HostConfig.RestartPolicy.Name == "no"' <<<"$inspect" >/dev/null || return 1
  fi
}

relay_read_request() {
  jq -cn --arg op "$1" --arg id "${2:-}" '{v:1,op:$op} + (if $id == "" then {} else {id:$id} end)'
}

relay_manager_shutdown() {
  local container="$1" inspect
  [[ "$(relay_project_id "$RELAY_MANAGER_PROJECT")" == "$container" ]] || return 1
  inspect="$(relay_manager_inspect "$container" "$manager_compose" "$manager_metadata")" || return 1
  timeout 10 docker update --restart=no "$container" >/dev/null || return 1
  inspect="$(relay_manager_inspect "$container" "$manager_compose" "$manager_metadata")" || return 1
  jq -e '.HostConfig.RestartPolicy.Name == "no"' <<<"$inspect" >/dev/null || return 1
  if jq -e '.State.Running and (.State.Paused | not)' <<<"$inspect" >/dev/null; then
    timeout 22 docker stop --time 15 "$container" >/dev/null || return 1
  fi
  inspect="$(relay_manager_inspect "$container" "$manager_compose" "$manager_metadata")" || return 1
  jq -e '(.State.Status == "exited" or .State.Status == "created") and .State.Pid == 0 and
    .HostConfig.RestartPolicy.Name == "no"' <<<"$inspect" >/dev/null || return 1
  timeout 10 docker rm "$container" >/dev/null
}

relay_last_cleanup() {
  local state container
  state="$(relay_disk_state)" || return 1
  jq -e '(.entries | length) == 0 and
    all(.transactions[]; (.step // "") == "" and (.phase == "COMMITTED" or .phase == "ROLLED_BACK"))' <<<"$state" >/dev/null || return 0
  container="$(relay_project_id "$RELAY_MANAGER_PROJECT")" || return 1
  if [[ -n "$container" ]]; then
    relay_manager_shutdown "$container" || return 1
  fi
  rm -f -- "$manager_compose" && sync -- "$manager_dir"
}

relay_legacy_summary() {
  local file="$1"
  relay_private_file "$file" || return 1
  # The legacy format writes a JSON string array for command. This extraction
  # still works with a stopped Docker daemon and never prints other fields.
  awk '/^    command: \[/ {sub(/^    command: /, ""); print}' "$file" |
    jq -ce --arg id "$relay_id" '
      select(type == "array" and length == 8 and .[0] == "relay" and .[1] == "serve" and .[2] == $id) |
      select(.[3] | test("^[1-9][0-9]{0,4}$")) | select(.[4] | test("^[a-zA-Z0-9.-]+$")) |
      select(.[5] | test("^[1-9][0-9]{0,4}$")) |
      {id:$id,listen_port:(.[3]|tonumber),target:(.[4]+":"+.[5]),backend:"legacy"}
    '
}

relay_list() {
  local dir relay_id owner file state online='{}' legacy status legacy_dir relay_dir fallback=OFFLINE
  if [[ "$docker_available" == false ]]; then
    printf '%s\n' DOCKER_UNAVAILABLE
    fallback=UNVERIFIED
  fi
  state="$(relay_disk_state)" || return 1
  if [[ "$docker_available" == true ]] && relay_known_path "$manager_install"; then
    if ! relay_manager_mode read; then
      fallback=ERROR
    elif [[ "$manager_mode" == online ]]; then
      online="$(relay_manager_call '{"v":1,"op":"list"}')" || { online='{}'; fallback=ERROR; }
    fi
  fi
  for dir in "$relay_root"/*; do
    relay_id="${dir##*/}"
    [[ "$relay_id" =~ ^[a-f0-9]{16}$ ]] || continue
    owner="$(relay_owner "$relay_id")" || return 1
    case "$owner" in
      legacy)
        relay_dir="$dir"
        file="$dir/compose.yaml"
        [[ -f "$file" ]] || file="$dir/compose.next.yaml"
        legacy="$(relay_legacy_summary "$file")" || { printf '%s legacy ERROR\n' "$relay_id"; continue; }
        status=OFFLINE
        if [[ "$docker_available" == true ]]; then
          legacy_dir="$(relay_project_id "awg-forge-relay-$relay_id")" || return 1
          if [[ -n "$legacy_dir" ]] && ! relay_legacy_identity "$file" "$legacy_dir"; then
            status=ERROR
          elif [[ -n "$legacy_dir" ]] &&
            [[ "$(docker inspect --type container --format '{{.State.Running}} {{.State.Paused}}' "$legacy_dir")" == "true false" ]]; then
            status=DEGRADED
            if relay_runtime_action "$file" status >/dev/null 2>&1; then status=ACTIVE; fi
          fi
        else
          status=UNVERIFIED
        fi
        jq -r --arg status "$status" '[.id,.backend,.listen_port,.target,$status] | @tsv' <<<"$legacy"
        ;;
      shared|recovery) ;;
    esac
  done
  # The journal also contains registrations interrupted before either
  # guard exists. Read the full state via stdin, not an execve argument.
  printf '%s\n' "$state" "$online" | jq -sr --arg fallback "$fallback" '
    .[0] as $disk | .[1] as $live |
    [$disk.transactions[] | select((.step // "") != "" or
      .phase == "RECOVERY_REQUIRED" or .phase == "PREPARED" or .phase == "APPLYING")] as $pending |
    ($disk.entries + ([$pending[] | {key:.id,value:(.old // .next)}] | from_entries)) |
    to_entries[] | .value as $entry |
    [$entry.id,"shared",$entry.listen_port,$entry.target,
      (if any($pending[]; .id == $entry.id) then "RECOVERY_REQUIRED"
       else ([$live.entries[]? | select(.id == $entry.id) | .status][0] // $fallback) end)] | @tsv
  '

}

relay_record_owner() {
  local token="$1" tx="$2"
  relay_forget_legacy_receipt "$relay_id" && relay_forget_legacy_receipt "$token" || return 1
  if relay_known_path "$manager_owner/$token.token"; then
    relay_private_file "$manager_owner/$token.token" &&
      [[ "$(cat -- "$manager_owner/$token.token")" == "$relay_id" ]] || return 1
  fi
  if relay_known_path "$manager_owner/$relay_id.json"; then
    relay_private_file "$manager_owner/$relay_id.json" &&
      jq -e --arg id "$relay_id" --arg token "$token" '.id == $id and .token == $token' \
        "$manager_owner/$relay_id.json" >/dev/null || return 1
  fi
  jq -cn --arg id "$relay_id" --arg token "$token" --arg tx "$tx" '{id:$id,token:$token,tx:$tx}' |
    relay_atomic_write "$manager_owner/$relay_id.json" &&
    relay_atomic_write "$manager_owner/$token.token" <<<"$relay_id"
}

relay_commit_request() {
  local op="$1" prepared="$2"
  jq -ce --arg op "$op" --arg id "$relay_id" '
    {v:1,op:$op,id:$id,tx:.tx,expected_revision:.revision,plan_hash:.plan_hash}
  ' <<<"$prepared"
}

relay_shared_change() {
  local operation="$1" state token tx request prepared result
  state="$(relay_disk_state)" || return 1
  tx="$(relay_random_hex 16)" || return 1
  if relay_known_path "$manager_owner/$relay_id.json"; then
    token="$(jq -er '.token' "$manager_owner/$relay_id.json")" || return 1
  else
    relay_legacy_token_free "$relay_id" || { fail "RECOVERY_REQUIRED id=$relay_id"; return 1; }
    token="$(relay_new_token)" || return 1
  fi
  request="$(jq -cn --arg op "$operation" --arg id "$relay_id" --arg tx "$tx" --arg token "$token" \
    --arg port "$listen_port" --arg target "$destination" --argjson revision "$(jq -er .revision <<<"$state")" '
    {v:1,op:"prepare",action:$op,id:$id,tx:$tx,expected_revision:$revision} +
    (if $op == "apply" then {token:$token,listen_port:($port|tonumber),target:$target} else {} end)
  ')" || return 1
  prepared="$(relay_manager_call "$request")" || return 1
  if ! relay_known_path "$manager_owner/$relay_id.json"; then
    # PREPARED is durable before reserving either legacy path.
    relay_legacy_token_free "$relay_id" && relay_legacy_token_free "$token" &&
      relay_record_owner "$token" "$tx" &&
      relay_guard_create "$relay_id" && relay_guard_create "$token" || {
      fail "RECOVERY_REQUIRED id=$relay_id"
      return 1
    }
  fi
  if ! jq -e '.committed' <<<"$prepared" >/dev/null; then
    request="$(relay_commit_request "$operation" "$prepared")" || return 1
    result="$(relay_manager_call "$request")" || return 1
    jq -e '.committed' <<<"$result" >/dev/null || return 1
  fi
  if [[ "$operation" == remove ]]; then
    relay_last_cleanup || return 1
    printf 'RELAY_REMOVED id=%s cleanup=verified mode=%s\n' "$relay_id" "$manager_mode"
  else
    ok "relay $relay_id is active"
  fi
}

relay_shared_dispatch() {
  local request result
  case "$action" in
    apply)
      relay_check_local_awg_ports "$listen_port" || return 1
      relay_manager_bootstrap || return $?
      relay_shared_change apply || return 1
      ;;
    status|diagnose)
      if [[ "$docker_available" == false ]]; then
        printf '%s\n' DOCKER_UNAVAILABLE
        return 1
      fi
      relay_manager_mode read || return 1
      if [[ "$manager_mode" == offline ]]; then
        printf 'OFFLINE id=%s\n' "$relay_id"
        return 1
      fi
      request="$(relay_read_request "$([[ "$action" == status && -z "$relay_id" ]] && printf health || printf '%s' "$action")" "$relay_id")" || return 1
      result="$(relay_manager_call "$request")" || return 1
      jq 'del(.entry.token,.entry.legacy,.nonce)' <<<"$result" || return 1
      jq -e '(.entry.status // .phase) as $status |
        $status != "ERROR" and $status != "RECOVERY_REQUIRED" and $status != "REMOVED"' <<<"$result" >/dev/null
      ;;
    remove|recover)
      relay_manager_mode mutate || return 1
      if [[ "$action" == remove ]]; then
        relay_shared_change remove
      else
        request="$(relay_read_request recover "$relay_id")" || return 1
        relay_manager_call "$request" >/dev/null
      fi
      ;;
  esac
}

# Use the host unified hierarchy and the exact Docker PID and cgroup.
relay_fence_path() {
  local container="$1" pid="$2" relative path
  [[ "$container" =~ ^[a-f0-9]{64}$ && "$pid" =~ ^[1-9][0-9]*$ ]] && (( pid > 1 )) || return 1
  [[ "$(stat -f -c %T /sys/fs/cgroup)" == cgroup2fs &&
    "$(readlink "/proc/$pid/ns/net")" == "$(readlink /proc/self/ns/net)" ]] || return 1
  relative="$(cat "/proc/$pid/cgroup")" || return 1
  case "$relative" in
    "0::/docker/$container"|"0::/system.slice/docker-$container.scope") ;;
    *) return 1 ;;
  esac
  path="/sys/fs/cgroup${relative#0::}"
  [[ "$(realpath -e -- "$path")" == "$path" && -f "$path/cgroup.kill" && -w "$path/cgroup.kill" ]] || return 1
  grep -Fxq -- "$pid" "$path/cgroup.procs" &&
    grep -Fxq "nr_descendants 0" "$path/cgroup.stat" || return 1
  printf '%s' "$path"
}

relay_legacy_inspect() {
  local container="$1" hash="$2" image_id="$3" inspected
  [[ "$container" =~ ^[a-f0-9]{64}$ && "$hash" =~ ^[a-f0-9]{64}$ ]] || return 1
  inspected="$(timeout 8 docker inspect --type container "$container")" || return 1
  jq -ce --arg container "$container" --arg hash "$hash" --arg image_id "$image_id" \
    --arg project "awg-forge-relay-$relay_id" --arg dir "$relay_dir" '
    .[0] | select(.Id == $container and .Image == $image_id) |
    select(.HostConfig.NetworkMode == "host" and .HostConfig.ReadonlyRootfs and (.HostConfig.Privileged | not)) |
    select(.Config.Labels | .["com.docker.compose.project"] == $project and
      .["com.docker.compose.service"] == "relay" and (.["com.docker.compose.oneoff"] | ascii_downcase) == "false" and
      .["com.docker.compose.config-hash"] == $hash and .["com.docker.compose.project.working_dir"] == $dir and
      (.["com.docker.compose.project.config_files"] == ($dir+"/compose.yaml") or
       .["com.docker.compose.project.config_files"] == ($dir+"/compose.next.yaml"))) |
    select(.Mounts | length == 1 and
      any(.[]; .Type == "bind" and .Source == ($dir+"/runtime") and .Destination == "/var/lib/awg-forge-relay" and .RW))
  ' <<<"$inspected"
}

relay_legacy_identity() {
  local file="$1" container="$2" hash image image_id inspect
  relay_private_file "$file" || return 1
  hash="$(relay_compose "$file" config --hash relay)" || return 1
  image="$(relay_compose "$file" config --images relay)" || return 1
  [[ "$image" == "$RELAY_IMAGE_REPO":0.21.[0-5] ]] || return 1
  image_id="$(docker image inspect --format '{{.Id}}' "$image")" || return 1
  inspect="$(relay_legacy_inspect "$container" "${hash#relay }" "$image_id")" || return 1
  jq -e --arg image "$image" '.Config.Image == $image' <<<"$inspect" >/dev/null
}

relay_legacy_image_matches() {
  local tag="$1" image_id="$2" resolved
  [[ "$tag" == "$RELAY_IMAGE_REPO":0.21.[0-5] && "$image_id" =~ ^sha256:[a-f0-9]{64}$ ]] || return 1
  resolved="$(timeout 8 docker image inspect --format '{{.Id}}' "$tag")" || return 1
  [[ "$resolved" == "$image_id" ]]
}

relay_legacy_backup_image_matches() {
  local tag image_id
  tag="$(jq -er '.image' <<<"$1")" && image_id="$(jq -er '.image_id' <<<"$1")" || return 1
  relay_legacy_image_matches "$tag" "$image_id"
}

relay_legacy_plan() {
  local rules source port reply dest extra route interface config hash inspect image_id image container mapping summary pid
  if relay_known_path "$next"; then
    [[ -d "$next" ]] && relay_guard_valid "$relay_dir" || { fail "LEGACY_UPDATE_PENDING id=$relay_id"; return 1; }
  fi
  relay_private_file "$current" || return 1
  summary="$(relay_legacy_summary "$current")" || return 1
  config="$(relay_compose "$current" config --format json)" || return 1
  image="$(jq -er --arg repo "$RELAY_IMAGE_REPO" '.services.relay.image |
    select(startswith($repo + ":") and test(":0[.]21[.][0-5]$"))' <<<"$config")" || return 1
  hash="$(relay_compose "$current" config --hash relay)" || return 1
  hash="${hash#relay }"
  container="$(relay_project_id "awg-forge-relay-$relay_id")" && [[ -n "$container" ]] || return 1
  inspect="$(timeout 8 docker inspect --type container "$container")" || return 1
  image_id="$(jq -er '.[0].Image | select(test("^sha256:[a-f0-9]{64}$"))' <<<"$inspect")" || return 1
  inspect="$(relay_legacy_inspect "$container" "$hash" "$image_id")" || return 1
  jq -e --arg image "$image" '.Config.Image == $image and
    .State.Running and (.State.Restarting | not) and (.State.Paused | not)' <<<"$inspect" >/dev/null || return 1
  relay_legacy_image_matches "$image" "$image_id" || return 1
  pid="$(jq -er '.State.Pid' <<<"$inspect")" || return 1
  relay_fence_path "$container" "$pid" >/dev/null || return 1
  relay_private_dir "$relay_dir/runtime" && relay_private_file "$relay_dir/runtime/mapping" &&
    ! relay_known_path "$relay_dir/runtime/mapping.next" || return 1
  read -r source port reply dest extra <"$relay_dir/runtime/mapping" || return 1
  [[ -z "$extra" && "$source" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ && "$reply" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ &&
    "$port" =~ ^[1-9][0-9]{0,4}$ && "$dest" =~ ^[1-9][0-9]{0,4}$ ]] || return 1
  [[ "$port" == "$(jq -r '.listen_port' <<<"$summary")" && "$(jq -r '.target' <<<"$summary")" == *":$dest" ]] || return 1
  route="$(ip -4 route get "$reply")" || return 1
  [[ "$(route_field "$route" src)" == "$source" && "$route" != local\ * ]] || return 1
  interface="$(route_field "$route" dev)" || return 1
  [[ "$interface" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,14}$ ]] || return 1
  rules="$(timeout 5 iptables-save | awk -v owner="awg-forge-relay-$relay_id-" 'index($0,owner)')" || return 1
  [[ "$(wc -l <<<"$rules" | tr -d '[:space:]')" == 4 ]] || return 1
  mapping="$(jq -cn --arg local_ip "$source" --arg target_ip "$reply" --arg interface "$interface" \
    --argjson listen_port "$port" --argjson target_port "$dest" '{local_ip:$local_ip,target_ip:$target_ip,interface:$interface,
      listen_port:$listen_port,target_port:$target_port}')" || return 1
  jq -cS --arg image "$image" --arg image_id "$image_id" --arg container "$container" --arg hash "$hash" --arg rules "$rules" \
    --argjson mapping "$mapping" --argjson inspect "$inspect" --rawfile compose "$current" '
      . + {image:$image,image_id:$image_id,container_id:$container,config_hash:$hash,mapping:$mapping,
        rules:$rules,compose:$compose,pid:$inspect.State.Pid,started:$inspect.State.StartedAt,
        restart:$inspect.HostConfig.RestartPolicy}
    ' <<<"$summary"
}

relay_legacy_record_inspect() {
  local record="$1"
  relay_legacy_inspect "$(jq -er '.container_id' <<<"$record")" \
    "$(jq -er '.config_hash' <<<"$record")" "$(jq -er '.image_id' <<<"$record")"
}

relay_legacy_frozen() {
  local record="$1" container pid inspect path
  container="$(jq -er '.container_id' <<<"$record")" && pid="$(jq -er '.pid' <<<"$record")" || return 1
  [[ "$(relay_project_id "awg-forge-relay-$relay_id")" == "$container" ]] || return 1
  inspect="$(relay_legacy_record_inspect "$record")" || return 1
  jq -e --argjson record "$record" '.State.Pid == $record.pid and .State.StartedAt == $record.started and
    .State.Running and .State.Paused and .HostConfig.RestartPolicy.Name == "no"' <<<"$inspect" >/dev/null || return 1
  path="$(relay_fence_path "$container" "$pid")" && grep -Fxq 'frozen 1' "$path/cgroup.events" || return 1
  printf '%s' "$path"
}

relay_legacy_unpause() {
  local record="$1" container restart inspect
  container="$(jq -er '.container_id' <<<"$record")" || return 1
  restart="$(jq -er '.restart | .Name + (if .Name == "on-failure" and .MaximumRetryCount > 0
    then ":" + (.MaximumRetryCount|tostring) else "" end)' <<<"$record")" || return 1
  inspect="$(relay_legacy_record_inspect "$record")" || return 1
  jq -e --argjson record "$record" '.State.Pid == $record.pid and .State.StartedAt == $record.started and .State.Running' \
    <<<"$inspect" >/dev/null || return 1
  if jq -e '.State.Paused' <<<"$inspect" >/dev/null; then timeout 8 docker unpause "$container" >/dev/null || return 1; fi
  timeout 8 docker update --restart="$restart" "$container" >/dev/null || return 1
  inspect="$(relay_legacy_record_inspect "$record")" || return 1
  jq -e --argjson record "$record" '.State.Pid == $record.pid and .State.StartedAt == $record.started and
    .State.Running and (.State.Paused|not) and .HostConfig.RestartPolicy == $record.restart' <<<"$inspect" >/dev/null
}

relay_legacy_freeze() (
  local record="$1" container inspect rules
  container="$(jq -er '.container_id' <<<"$record")" || return 1
  inspect="$(relay_legacy_record_inspect "$record")" || return 1
  jq -e --argjson record "$record" '.State.Pid == $record.pid and .State.StartedAt == $record.started and
    .State.Running and (.State.Paused|not) and .HostConfig.RestartPolicy == $record.restart' <<<"$inspect" >/dev/null || return 1
  timeout 8 docker update --restart=no "$container" >/dev/null || return 1
  exec 8</proc/self/ns/net
  flock -x -w 8 8 || return 1
  timeout 5 docker pause "$container" >/dev/null || return 1
  relay_legacy_frozen "$record" >/dev/null || return 1
  rules="$(timeout 5 iptables-save | awk -v owner="awg-forge-relay-$relay_id-" 'index($0,owner)')" || return 1
  [[ "$rules" == "$(jq -r '.rules' <<<"$record")" ]] || return 1
  if relay_known_path "$relay_dir/runtime/mapping"; then
    relay_private_file "$relay_dir/runtime/mapping" &&
      [[ "$(cat -- "$relay_dir/runtime/mapping")" == \
        "$(jq -r '.mapping | [.local_ip,.listen_port,.target_ip,.target_port] | join(" ")' <<<"$record")" ]] || return 1
  fi
  # The source record is already durable. Record that its contents matched
  # while the original writer was fenced, before allowing the kill step.
  relay_atomic_write "$manager_owner/$relay_id.frozen" <<<"$(jq -r '.container_id' <<<"$record")"
)

relay_legacy_stopped() {
  local inspect
  inspect="$(relay_legacy_record_inspect "$1")" || return 1
  jq -e '(.State.Status == "exited" or .State.Status == "created") and .State.Pid == 0 and (.State.Running|not) and
    .HostConfig.RestartPolicy.Name == "no"' <<<"$inspect" >/dev/null
}

relay_legacy_kill_frozen() {
  local record="$1" path n inspect
  path="$(relay_legacy_frozen "$record")" || return 1
  printf '1\n' >"$path/cgroup.kill" || return 1
  for ((n=0; n<20; n++)); do
    if relay_legacy_stopped "$record"; then
      inspect="$(relay_legacy_record_inspect "$record")" || return 1
      jq -e '.State.ExitCode == 137' <<<"$inspect" >/dev/null
      return
    fi
    sleep 0.25
  done
  return 1
}

relay_migration_plan_row() {
  local backup state entry owner
  owner="$(relay_owner "$relay_id")" || return 1
  if [[ "$migration_to" == shared && "$owner" == legacy ]]; then
    relay_legacy_plan
    return
  fi
  if [[ "$migration_to" != legacy || "$owner" != shared ]]; then
    fail "FOREIGN_OWNER id=$relay_id"
    return 1
  fi
  relay_private_file "$manager_owner/$relay_id.backup" || return 1
  backup="$(cat -- "$manager_owner/$relay_id.backup")" || return 1
  state="$(relay_disk_state)" || return 1
  entry="$(jq -ce --arg id "$relay_id" --argjson backup "$backup" --arg hash "$(relay_hash <<<"$backup")" '
    .entries[$id] | select(.legacy.backup_hash == $hash and .listen_port == $backup.listen_port and
      .target == $backup.target and .mapping == $backup.mapping)
  ' <<<"$state")" || return 1
  relay_legacy_backup_image_matches "$backup" || return 1
  jq -cS --argjson entry "$entry" --arg image "$(jq -r '.image' <<<"$state")" '
    . + {shared_mapping:$entry.mapping,shared_image:$image,token:$entry.token,backend:"shared"}
  ' <<<"$backup"
}

relay_migration_fact() {
  local status="$1" previous="$2" evidence="$3" request
  request="$(jq -ce --arg status "$status" --arg id "$relay_id" --argjson evidence "$evidence" --arg step "$4" '
    {v:1,op:"migration",step:$step,tx:.tx,id:$id,nonce:.nonce,expected_revision:.revision,plan_hash:.plan_hash,
      host:($evidence|del(.image,.mapping) + {state:$status})}
  ' <<<"$previous")" || return 1
  relay_manager_call "$request"
}

relay_migration_status() {
  local request
  request="$(jq -cn --arg id "$relay_id" --arg tx "$1" '{v:1,op:"status",id:$id,tx:$tx}')" || return 1
  relay_manager_call "$request"
}

relay_migration_evidence() {
  local backup="$1" hash compose
  hash="$(relay_hash <<<"$backup")" || return 1
  compose="$(jq -jr '.compose' <<<"$backup" | relay_hash)" || return 1
  jq -c --arg hash "$hash" --arg compose "$compose" '
    {image:.image_id,container_id,compose_hash:$compose,backup_hash:$hash,mapping}
  ' <<<"$backup"
}

relay_migration_delete_legacy() (
  local backup="$1" container file
  container="$(relay_project_id "awg-forge-relay-$relay_id")" || return 1
  relay_legacy_backup_image_matches "$backup" || return 1
  if [[ -n "$container" ]]; then
    [[ "$container" == "$(jq -r '.container_id' <<<"$backup")" ]] &&
      relay_legacy_stopped "$backup" || return 1
    timeout 10 docker rm "$container" >/dev/null || return 1
  fi
  exec 8</proc/self/ns/net
  flock -x -w 8 8 || return 1
  relay_project_absent "awg-forge-relay-$relay_id" && relay_guard_valid "$relay_dir" || return 1
  for file in "$current" "$relay_dir/runtime/mapping"; do
    if relay_known_path "$file"; then
      relay_private_file "$file" || return 1
    fi
  done
  if relay_known_path "$current"; then
    [[ "$(relay_hash <"$current")" == "$(jq -jr '.compose' <<<"$backup" | relay_hash)" ]] || return 1
  fi
  if relay_known_path "$relay_dir/runtime/mapping"; then
    [[ "$(cat -- "$relay_dir/runtime/mapping")" == \
      "$(jq -r '.mapping | [.local_ip,.listen_port,.target_ip,.target_port] | join(" ")' <<<"$backup")" ]] || return 1
    rm -- "$relay_dir/runtime/mapping" && sync -- "$relay_dir/runtime" || return 1
  fi
  rm -f -- "$current" && sync -- "$relay_dir"
)

relay_migration_publish_legacy() (
  local backup="$1" port listeners rules
  port="$(jq -er '.listen_port' <<<"$backup")" || return 1
  relay_legacy_backup_image_matches "$backup" || return 1
  exec 8</proc/self/ns/net
  flock -x -w 8 8 || return 1
  relay_project_absent "awg-forge-relay-$relay_id" && relay_guard_valid "$relay_dir" &&
    ! relay_known_path "$relay_dir/runtime/mapping" || return 1
  relay_check_local_awg_ports "$port" || return 1
  listeners="$(timeout 5 ss -H -uan "sport = :$port")" && [[ -z "$listeners" ]] || return 1
  rules="$(timeout 5 iptables-save -t nat)" || return 1
  # The writer has already checked DNAT and conntrack. Refuse changes to the
  # PREROUTING/auxiliary chains between its proof and publication.
  [[ "$(awk -v port="$port" '/^-A / && /-j DNAT/ && ($0 ~ /--dports|--dport [0-9]+:/ ||
    $0 ~ ("--dport " port " ")) {print}' <<<"$rules")" == "" ]] || return 1
  mkdir -p -- "$relay_dir/runtime" &&
    relay_private_dir "$relay_dir/runtime" || return 1
  if relay_known_path "$current"; then
    relay_private_file "$current" &&
      [[ "$(relay_hash <"$current")" == "$(jq -jr '.compose' <<<"$backup" | relay_hash)" ]]
  else
    jq -jr '.compose' <<<"$backup" | relay_atomic_write "$current"
  fi
)

relay_migration_restore_legacy() {
  local backup="$1" container inspect
  container="$(relay_project_id "awg-forge-relay-$relay_id")" || return 1
  if [[ -z "$container" ]]; then
    relay_migration_publish_legacy "$backup" || return 1
    timeout 45 docker compose --project-name "awg-forge-relay-$relay_id" --project-directory "$relay_dir" \
      -f "$current" up -d --wait --wait-timeout 35 --pull never --no-recreate relay >&2 || return 1
    container="$(relay_project_id "awg-forge-relay-$relay_id")" && [[ -n "$container" ]] || return 1
  fi
  relay_private_file "$current" &&
    [[ "$(relay_hash <"$current")" == "$(jq -jr '.compose' <<<"$backup" | relay_hash)" ]] || return 1
  inspect="$(relay_legacy_inspect "$container" "$(jq -er '.config_hash' <<<"$backup")" "$(jq -er '.image_id' <<<"$backup")")" || return 1
  jq -e --argjson backup "$backup" '.State.Running and (.State.Paused | not) and (.State.Restarting | not) and
    .Config.Image == $backup.image and .HostConfig.RestartPolicy == $backup.restart' <<<"$inspect" >/dev/null &&
    relay_runtime_action "$current" status >/dev/null
}

relay_migration_release_guard() {
  local marker="$manager_owner/$relay_id.release"
  if ! relay_known_path "$marker"; then
    relay_guard_valid "$relay_dir" && relay_private_file "$current" &&
      relay_atomic_write "$marker" <<<"$relay_id" || return 1
  fi
  relay_private_file "$marker" && [[ "$(cat -- "$marker")" == "$relay_id" ]] || return 1
  if relay_known_path "$next"; then
    relay_guard_valid "$relay_dir" && relay_private_file "$current" &&
      rmdir -- "$next" && sync -- "$relay_dir" || return 1
  fi
  rm -f -- "$manager_owner/$relay_id.json" "$marker" && sync -- "$manager_owner"
}

relay_migration_continue() {
  local direction="$1" backup="$2" evidence="$3" answer="$4" step container
  step="$(jq -er '.step' <<<"$answer")" || return 1
  case "$direction:$step" in
    shared:snapshot)
      relay_legacy_backup_image_matches "$backup" || return 1
      relay_legacy_freeze "$backup" || { fail "STALE_PLAN id=$relay_id"; return 1; }
      answer="$(relay_migration_fact frozen "$answer" "$evidence" snapshot)" || return 1
      relay_migration_continue "$direction" "$backup" "$evidence" "$answer"
      ;;
    shared:activate)
      if ! relay_legacy_stopped "$backup"; then
        relay_legacy_backup_image_matches "$backup" || return 1
        relay_legacy_kill_frozen "$backup" || return 1
      fi
      answer="$(relay_migration_fact stopped "$answer" "$evidence" activate)" || return 1
      relay_migration_continue "$direction" "$backup" "$evidence" "$answer"
      ;;
    shared:finalize)
      relay_migration_delete_legacy "$backup" || return 1
      relay_migration_fact cleared "$answer" "$evidence" finalize >/dev/null
      ;;
    legacy:snapshot|legacy:activate|legacy:restore)
      container="$(relay_project_id "awg-forge-relay-$relay_id")" || return 1
      [[ -z "$container" ]] || return 1
      relay_legacy_backup_image_matches "$backup" || return 1
      answer="$(relay_migration_fact stopped "$answer" "$evidence" "$step")" || return 1
      relay_migration_continue "$direction" "$backup" "$evidence" "$answer"
      ;;
    legacy:finalize)
      relay_migration_restore_legacy "$backup" &&
        relay_migration_fact running "$answer" "$evidence" finalize >/dev/null &&
        relay_migration_release_guard
      ;;
    *) return 1 ;;
  esac
}

relay_reverse_mapping_matches() {
  local record="$1" expected
  relay_private_dir "$relay_dir/runtime" && relay_private_file "$relay_dir/runtime/mapping" &&
    ! relay_known_path "$relay_dir/runtime/mapping.next" || return 1
  expected="$(jq -er '.mapping | [.local_ip,.listen_port,.target_ip,.target_port] | join(" ")' <<<"$record")" || return 1
  [[ "$(cat -- "$relay_dir/runtime/mapping")" == "$expected" ]]
}

relay_reverse_fence() {
  local backup="$1" container inspect record rules marker="$manager_owner/$relay_id.reverse"
  container="$(relay_project_id "awg-forge-relay-$relay_id")" || return 1
  if [[ -z "$container" ]]; then printf '%s' "$backup"; return; fi
  inspect="$(relay_legacy_inspect "$container" "$(jq -er '.config_hash' <<<"$backup")" \
    "$(jq -er '.image_id' <<<"$backup")")" || return 1
  rules="$(timeout 5 iptables-save | awk -v owner="awg-forge-relay-$relay_id-" 'index($0,owner)')" || return 1
  record="$(jq -ce --argjson inspect "$inspect" --arg rules "$rules" '. + {container_id:$inspect.Id,
    pid:$inspect.State.Pid,started:$inspect.State.StartedAt,restart:$inspect.HostConfig.RestartPolicy,rules:$rules}' <<<"$backup")" || return 1
  if jq -e '.State.Running' <<<"$inspect" >/dev/null; then
    if jq -e '.State.Paused' <<<"$inspect" >/dev/null; then
      relay_private_file "$marker" || return 1
      record="$(cat -- "$marker")" || return 1
      jq -e --argjson backup "$backup" --argjson inspect "$inspect" '
        .container_id == $inspect.Id and .pid == $inspect.State.Pid and .started == $inspect.State.StartedAt and
        .mapping == $backup.mapping and .config_hash == $backup.config_hash and
        .image == $backup.image and .image_id == $backup.image_id
      ' <<<"$record" >/dev/null || return 1
    else
      relay_reverse_mapping_matches "$record" || return 1
      relay_atomic_write "$marker" <<<"$record" || return 1
      if ! relay_legacy_freeze "$record"; then
        relay_legacy_unpause "$record" || return 1
        return 1
      fi
    fi
    if ! relay_reverse_mapping_matches "$record" || ! relay_legacy_backup_image_matches "$record"; then
      relay_legacy_unpause "$record" || return 1
      return 1
    fi
    relay_legacy_kill_frozen "$record" || return 1
  else
    relay_legacy_backup_image_matches "$record" || return 1
    timeout 8 docker update --restart=no "$container" >/dev/null || return 1
    relay_legacy_stopped "$record" || return 1
  fi
  printf '%s' "$record"
}

relay_migration_recover() {
  local tx="$1" direction="$2" backup="$3" answer evidence step container
  evidence="$(relay_migration_evidence "$backup")" &&
    answer="$(relay_migration_status "$tx")" || return 1
  step="$(jq -r '.step // ""' <<<"$answer")" || return 1
  if jq -e '.committed' <<<"$answer" >/dev/null; then
    if [[ "$direction" == shared && "$step" == finalize ]]; then
      relay_migration_continue shared "$backup" "$evidence" "$answer"
    elif [[ "$direction" == legacy ]] && relay_guard_valid "$relay_dir"; then
      relay_migration_restore_legacy "$backup" && relay_migration_release_guard
    fi
    return
  fi
  if [[ "$(jq -r '.phase' <<<"$answer")" == ROLLED_BACK ]]; then
    if [[ "$direction" == shared ]]; then relay_migration_release_guard; fi
    return
  fi
  if [[ "$direction" == shared ]]; then
    container="$(relay_project_id "awg-forge-relay-$relay_id")" || return 1
    if [[ "$step" == finalize && -n "$container" && "$container" != "$(jq -er '.container_id' <<<"$backup")" ]]; then
      relay_migration_restore_legacy "$backup" &&
        relay_migration_fact running "$answer" "$evidence" finalize >/dev/null &&
        relay_migration_release_guard
      return
    fi
    if relay_legacy_unpause "$backup"; then
      relay_runtime_action "$current" status >/dev/null &&
        relay_migration_fact running "$answer" "$evidence" abort >/dev/null &&
        relay_migration_release_guard
      return
    fi
    relay_legacy_stopped "$backup" || relay_project_absent "awg-forge-relay-$relay_id" || return 1
    relay_legacy_backup_image_matches "$backup" || return 1
    if [[ "$step" != finalize ]]; then
      answer="$(relay_migration_fact stopped "$answer" "$evidence" restore)" || return 1
    fi
    if relay_legacy_stopped "$backup" || relay_project_absent "awg-forge-relay-$relay_id"; then
      relay_migration_delete_legacy "$backup" || return 1
    fi
    relay_migration_restore_legacy "$backup" &&
      relay_migration_fact running "$answer" "$evidence" finalize >/dev/null &&
      relay_migration_release_guard
  else
    local candidate
    container="$(relay_project_id "awg-forge-relay-$relay_id")" || return 1
    if [[ "$step" == finalize && -n "$container" ]] && relay_migration_restore_legacy "$backup"; then
      relay_migration_fact running "$answer" "$evidence" finalize >/dev/null &&
        relay_migration_release_guard
      return
    fi
    # Before legacy publication, abort can restore shared rules without the image.
    if [[ "$step" == finalize || "$step" == abort ]] &&
      { [[ -n "$container" ]] || relay_known_path "$current" || relay_known_path "$relay_dir/runtime/mapping"; }; then
      relay_legacy_backup_image_matches "$backup" || return 1
      candidate="$(relay_reverse_fence "$backup")" || return 1
      if [[ "$step" == finalize ]] && relay_known_path "$current"; then
        answer="$(relay_migration_fact stopped "$answer" "$evidence" cancel-legacy)" || return 1
      fi
      relay_migration_delete_legacy "$candidate" || return 1
    fi
    relay_project_absent "awg-forge-relay-$relay_id" && ! relay_known_path "$current" &&
      ! relay_known_path "$relay_dir/runtime/mapping" && ! relay_known_path "$relay_dir/runtime/mapping.next" || return 1
    relay_migration_fact stopped "$answer" "$evidence" abort >/dev/null
  fi
}

relay_migration_token_ready() {
  local token="$1" marker="$manager_owner/$1.token" path="$relay_root/$1" rules
  [[ "$token" =~ ^[a-f0-9]{16}$ && "$token" != "$relay_id" ]] || return 1
  if ! relay_known_path "$marker"; then
    relay_legacy_token_free "$token"
    return
  fi
  relay_private_file "$marker" && [[ "$(cat -- "$marker")" == "$relay_id" ]] &&
    relay_project_absent "awg-forge-relay-$token" &&
    ! relay_known_path "$path/compose.yaml" && ! relay_known_path "$path/runtime" || return 1
  rules="$(timeout 6 iptables-save)" || return 1
  [[ "$rules" != *"awg-forge-relay-$token-"* ]] || return 1
  if [[ "${2:-}" == pending ]] && ! relay_known_path "$path/compose.next.yaml"; then
    ! relay_known_path "$path" || relay_private_dir "$path"
  else
    relay_guard_valid "$path"
  fi
}

relay_migrate_one() {
  local row="$1" backup tx token state evidence request answer
  tx="$(relay_random_hex 16)" && state="$(relay_disk_state)" || return 1
  if [[ "$migration_to" == shared ]]; then
    backup="$row"
    relay_atomic_write "$manager_owner/$relay_id.backup" <<<"$backup" || return 1
    token="$(jq -er --arg id "$relay_id" '.tombstones[$id].token // empty' <<<"$state")" || token=""
    if [[ -z "$token" ]]; then token="$(relay_new_token)" || return 1; fi
  else
    backup="$(cat -- "$manager_owner/$relay_id.backup")" || return 1
    token="$(jq -er '.token' <<<"$row")" || return 1
  fi
  evidence="$(relay_migration_evidence "$backup")" || return 1
  request="$(jq -cn --arg id "$relay_id" --arg tx "$tx" --arg token "$token" --arg to "$migration_to" \
    --argjson row "$row" --argjson revision "$(jq -er .revision <<<"$state")" --argjson legacy "$evidence" '
      {v:1,op:"prepare",action:("migrate-to-"+$to),id:$id,tx:$tx,token:$token,
        expected_revision:$revision,listen_port:$row.listen_port,target:$row.target,legacy:$legacy}
    ')" || return 1
  answer="$(relay_manager_call "$request")" || return 1
  if [[ "$migration_to" == shared ]]; then
    [[ "$(relay_owner "$relay_id")" == legacy ]] && relay_migration_token_ready "$token" &&
      relay_record_owner "$token" "$tx" && relay_guard_create "$relay_id" && relay_guard_create "$token" || return 1
  fi
  if ! relay_migration_continue "$migration_to" "$backup" "$evidence" "$answer"; then
    relay_migration_recover "$tx" "$migration_to" "$backup" || fail "RECOVERY_REQUIRED id=$relay_id"
    return 1
  fi
}

relay_migrate() {
  local row plan hash committed="" n=0 prior
  local -a rows=()
  for relay_id in "${relay_ids[@]}"; do
    relay_dir="$relay_root/$relay_id"
    current="$relay_dir/compose.yaml"
    next="$relay_dir/compose.next.yaml"
    row="$(relay_migration_plan_row)" || { fail "migration preflight blocked id=$relay_id"; return 1; }
    rows+=("$row")
  done
  plan="$(printf '%s\n' "${rows[@]}" | jq -csS --arg to "$migration_to" '{to:$to,entries:.}')" || return 1
  hash="$(relay_hash <<<"$plan")" || return 1
  if [[ "$migration_apply" == false ]]; then
    jq '{to,entries:[.entries[] | {id,listen_port,target,backend,image,mapping,shared_mapping}]}' <<<"$plan"
    printf 'PLAN %s\n' "$hash"
    return
  fi
  [[ "$hash" == "$migration_hash" ]] || { fail "STALE_PLAN: run relay migrate without --apply"; return 1; }
  relay_manager_bootstrap || return 1
  for relay_id in "${relay_ids[@]}"; do
    relay_dir="$relay_root/$relay_id"
    current="$relay_dir/compose.yaml"
    next="$relay_dir/compose.next.yaml"
    prior="${rows[n]}"
    row="$(relay_migration_plan_row)" || return 1
    if [[ "$row" != "$prior" ]]; then
      fail "STALE_PLAN: run relay migrate without --apply"
      return 1
    fi
    if ! relay_migrate_one "$row"; then
      printf 'MIGRATION_PARTIAL committed=%s pending=%s\n' "$committed" "${relay_ids[*]:n}" >&2
      return 1
    fi
    committed="$committed $relay_id"
    n=$((n+1))
  done
  if [[ "$migration_to" == legacy ]]; then relay_last_cleanup || return 1; fi
  printf 'MIGRATION_COMMITTED%s\n' "$committed"
}

relay_upgrade_request() {
  local operation="$1" tx="$2" image="$3" revision="$4" request
  request="$(jq -cn --arg op "$operation" --arg tx "$tx" --arg image "$image" --argjson revision "$revision" '
    {v:1,op:$op,tx:$tx,image:$image,expected_revision:$revision}
  ')" || return 1
  relay_manager_call "$request"
}

relay_upgrade_install() {
  local desired="$1" staged="$2" changed
  changed="$(relay_manager_write_compose "$desired" "$staged")" || return 1
  relay_atomic_write "$manager_install" <<<"$desired" &&
    relay_atomic_write "$manager_compose" <<<"$changed" || return 1
  manager_metadata="$desired"
  relay_manager_start
}

relay_upgrade_recover() {
  local record state tx candidate old revision container installed digest
  relay_private_file "$manager_upgrade" || return 1
  record="$(cat -- "$manager_upgrade")" && state="$(relay_disk_state)" || return 1
  tx="$(jq -er '.tx' <<<"$record")" && candidate="$(jq -ce '.candidate' <<<"$record")" &&
    old="$(jq -ce '.old' <<<"$record")" || return 1
  digest="$(jq -er '.digest' <<<"$candidate")" || return 1
  if jq -e --arg tx "$tx" --arg digest "$digest" '
      .upgrade.tx == $tx and .upgrade.phase == "COMMITTED" and .image == $digest
    ' <<<"$state" >/dev/null; then
    manager_metadata="$candidate"
    relay_manager_start || return 1
    rm -- "$manager_upgrade" && sync -- "$manager_dir"
    return
  fi
  container="$(relay_project_id "$RELAY_MANAGER_PROJECT")" || return 1
  if [[ -n "$container" ]]; then
    installed="$(relay_manager_installation)" || return 1
    manager_metadata="$installed"
    # If prepare was rejected, the original manager can still serve all
    # directions. Avoid stopping it only to clear the host-side intent.
    if [[ "$installed" == "$old" ]] && jq -e --arg tx "$tx" '.upgrade.tx != $tx' <<<"$state" >/dev/null &&
      relay_manager_online '{"v":1,"op":"health"}' >/dev/null; then
      state="$(relay_disk_state)" || return 1
      if jq -e --arg tx "$tx" '.upgrade.tx != $tx' <<<"$state" >/dev/null; then
        rm -- "$manager_upgrade" && sync -- "$manager_dir"
        return
      fi
    fi
    relay_manager_shutdown "$container" || return 1
    # A commit reply may have been lost while the new writer was still
    # completing its CAS. Re-read only after that writer has exited.
    state="$(relay_disk_state)" || return 1
    if jq -e --arg tx "$tx" --arg digest "$digest" '
      .upgrade.tx == $tx and .upgrade.phase == "COMMITTED" and .image == $digest
    ' <<<"$state" >/dev/null; then
      relay_upgrade_install "$candidate" true &&
        rm -- "$manager_upgrade" && sync -- "$manager_dir"
      return
    fi
  fi
  if jq -e --arg tx "$tx" '.upgrade.tx == $tx and .upgrade.phase == "PREPARED"' <<<"$state" >/dev/null; then
    manager_metadata="$old"
    manager_mode=offline
    revision="$(jq -er '.revision' <<<"$state")" || return 1
    relay_upgrade_request upgrade-abort "$tx" "$(jq -er '.digest' <<<"$candidate")" "$revision" >/dev/null || return 1
  fi
  relay_upgrade_install "$old" false &&
    rm -- "$manager_upgrade" && sync -- "$manager_dir"
}

relay_manager_upgrade() {
  local state candidate desired digest tx revision prepared container old
  if relay_known_path "$manager_upgrade"; then
    fail "RECOVERY_REQUIRED: run relay recover without --id"
    return 1
  fi
  old="$(relay_manager_installation)" || return 1
  state="$(relay_disk_state)" || return 1
  if [[ "$action" == rollback ]]; then
    desired="$(jq -ce '.previous' <<<"$old")" || { fail "no compatible previous relay manager image"; return 1; }
    digest="$(jq -er '.digest' <<<"$desired")" || return 1
    [[ "$digest" == "$(jq -r '.previous_image' <<<"$state")" ]] || return 1
    relay_manager_ensure_image "$desired" && relay_manager_probe "$digest" || return 1
  else
    desired="$(relay_manager_resolve "$version")" || return 1
  fi
  digest="$(jq -er '.digest' <<<"$desired")" || return 1
  if [[ "$digest" == "$(jq -er '.digest' <<<"$old")" ]]; then
    ok "relay manager image is already active"
    return
  fi
  relay_manager_ensure_image "$old" && relay_manager_probe "$(jq -er '.digest' <<<"$old")" || return 1
  candidate="$(jq -cn --argjson old "$old" --argjson desired "$desired" '
      $desired + {identity:$old.identity,previous:($old|del(.previous))}
    ')" || return 1
  tx="$(relay_random_hex 16)" && relay_manager_mode read && [[ "$manager_mode" == online ]] || return 1
  jq -cn --arg tx "$tx" --argjson old "$old" --argjson candidate "$candidate" '{tx:$tx,old:$old,candidate:$candidate}' |
    relay_atomic_write "$manager_upgrade" || return 1
  revision="$(jq -er '.revision' <<<"$state")" || return 1
  prepared="$(relay_upgrade_request upgrade-prepare "$tx" "$digest" "$revision")" || {
    relay_upgrade_recover || fail "RECOVERY_REQUIRED relay upgrade"
    return 1
  }
  container="$(relay_project_id "$RELAY_MANAGER_PROJECT")" || return 1
  if [[ -z "$container" ]] || ! relay_manager_shutdown "$container" ||
    ! relay_manager_copy_state ||
    ! relay_upgrade_install "$candidate" true ||
    ! revision="$(jq -er '.revision' <<<"$prepared")" ||
    ! relay_upgrade_request upgrade-verify "$tx" "$digest" "$revision" >/dev/null ||
    ! relay_upgrade_request upgrade-commit "$tx" "$digest" "$revision" >/dev/null; then
    relay_upgrade_recover || fail "RECOVERY_REQUIRED relay upgrade"
    return 1
  fi
  rm -- "$manager_upgrade" && sync -- "$manager_dir"
}

relay_manager_copy_state() {
  relay_private_file "$manager_store/state.json" &&
    relay_atomic_write "$manager_dir/upgrade-state.json" <"$manager_store/state.json"
}

relay_recover_host_id() {
  local state transaction tx token direction backup inspect
  relay_manager_mode mutate || return 1
  state="$(relay_disk_state)" || return 1
  transaction="$(jq -ce --arg id "$relay_id" '
    [.transactions[] | select(.id == $id)] | sort_by(.revision) | last // {}
  ' <<<"$state")" || return 1
  tx="$(jq -r '.tx // ""' <<<"$transaction")" || return 1
  direction="$(jq -r '.action // ""' <<<"$transaction")" || return 1
  if [[ "$direction" == migrate-to-* ]]; then
    relay_private_file "$manager_owner/$relay_id.backup" || return 1
    backup="$(cat -- "$manager_owner/$relay_id.backup")" || return 1
    [[ "$(relay_hash <<<"$backup")" == "$(jq -er '.legacy.backup_hash' <<<"$transaction")" &&
      "$(jq -er '.id' <<<"$backup")" == "$relay_id" &&
      "$(jq -er '.container_id' <<<"$backup")" == "$(jq -er '.legacy.container_id' <<<"$transaction")" ]] || return 1
    if [[ "$direction" == migrate-to-shared && "$(jq -r '.step' <<<"$transaction")" == snapshot ]]; then
      token="$(jq -er '.next.token | select(test("^[a-f0-9]{16}$"))' <<<"$transaction")" || return 1
      inspect="$(relay_legacy_record_inspect "$backup")" || return 1
      [[ "$(relay_project_id "awg-forge-relay-$relay_id")" == "$(jq -r '.container_id' <<<"$backup")" ]] &&
        jq -e --argjson backup "$backup" '.State.Pid == $backup.pid and .State.StartedAt == $backup.started' \
          <<<"$inspect" >/dev/null &&
        relay_private_file "$current" && [[ "$(relay_hash <"$current")" == "$(jq -jr '.compose' <<<"$backup" | relay_hash)" ]] &&
        relay_migration_token_ready "$token" pending && relay_record_owner "$token" "$tx" &&
        relay_guard_create "$token" && relay_guard_create "$relay_id" || return 1
    fi
    relay_migration_recover "$tx" "${direction#migrate-to-}" "$backup"
    return
  fi
  token="$(jq -r '.next.token // .old.token // ""' <<<"$transaction")" || return 1
  if [[ "$token" =~ ^[a-f0-9]{16}$ ]] && { ! relay_guard_valid "$relay_dir" || ! relay_guard_valid "$relay_root/$token"; }; then
    # A cached legacy installer could have won the interval before either
    # guard was installed. Reclassify both namespaces before repairing a guard.
    local path id rules
    [[ "$token" != "$relay_id" && -n "$tx" ]] || return 1
    if relay_known_path "$manager_owner/$relay_id.json"; then
      relay_private_file "$manager_owner/$relay_id.json" &&
        jq -e --arg id "$relay_id" --arg token "$token" --arg tx "$tx" \
          '.id == $id and .token == $token and .tx == $tx' "$manager_owner/$relay_id.json" >/dev/null || return 1
    elif relay_known_path "$manager_owner/$token.token"; then
      return 1
    fi
    if relay_known_path "$manager_owner/$token.token"; then
      relay_private_file "$manager_owner/$token.token" &&
        [[ "$(cat -- "$manager_owner/$token.token")" == "$relay_id" ]] || return 1
    fi
    rules="$(timeout 6 iptables-save)" || return 1
    for id in "$relay_id" "$token"; do
      [[ "$rules" != *"awg-forge-relay-$id-"* ]] || return 1
      path="$relay_root/$id"
      relay_project_absent "awg-forge-relay-$id" || return 1
      if relay_known_path "$path"; then
        relay_private_dir "$path" &&
          ! relay_known_path "$path/compose.yaml" && ! relay_known_path "$path/runtime" &&
          { ! relay_known_path "$path/compose.next.yaml" || relay_guard_valid "$path"; } || return 1
      fi
    done
    relay_record_owner "$token" "$tx" &&
      relay_guard_create "$relay_id" && relay_guard_create "$token" || return 1
  fi
  relay_shared_dispatch
}

relay_discard_legacy_candidate() {
  rm -- "$next" || return 1
  if [[ "$owner" == free ]]; then
    rmdir -- "$relay_dir/runtime" "$relay_dir" || return 1
  fi
}

relay_main() (
  local action=apply relay_id="" version="" listen_port="" destination="" target_host target_ip target_port
  local route local_ip interface relay_root=/opt/awg-forge-relays relay_dir current next
  local migration_to=shared migration_apply=false migration_hash="" read_only=false relay_count=0
  local -a relay_ids=()
  case "${1:-}" in
    list|status|diagnose|remove|recover|migrate|upgrade|rollback) action="$1"; shift ;;
  esac
  while (( $# > 0 )); do
    if [[ "$1" == --apply && "$action" == migrate ]]; then
      migration_apply=true
      shift
      continue
    fi
    if (( $# < 2 )); then
      fail "missing value for $1"
      return 1
    fi
    case "$1" in
      --id)
        [[ "$2" =~ ^[0-9a-f]{16}$ ]] && [[  " ${relay_ids[*]:-} " != *" $2 "* ]] || {
          fail "invalid or duplicate relay ID"
          return 1
        }
        relay_id="$2"
        relay_ids+=("$relay_id")
        relay_count=$((relay_count+1))
        ;;
      --version) version="$2" ;;
      --listen-port) listen_port="$2" ;;
      --target) destination="$2" ;;
      --to)
        [[ "$action" == migrate && ( "$2" == legacy || "$2" == shared ) ]] || return 1
        migration_to="$2"
        ;;
      --plan)
        [[ "$action" == migrate && "$2" =~ ^[a-f0-9]{64}$ ]] || return 1
        migration_hash="$2"
        ;;
      *) fail "unknown relay option $1"; return 1 ;;
    esac
    shift 2
  done
  case "$action" in
    status) (( relay_count <= 1 )) || return 1; read_only=true ;;
    list) (( relay_count == 0 )) || return 1; read_only=true ;;
    diagnose) (( relay_count == 1 )) || return 1; read_only=true ;;
    upgrade|rollback) (( relay_count == 0 )) || return 1 ;;
    recover) (( relay_count <= 1 )) || return 1 ;;
    migrate)
      (( relay_count > 0 )) || return 1
      if [[ "$migration_apply" == true ]]; then
        [[ -n "$migration_hash" ]] || { fail "relay migrate --apply requires --plan HASH"; return 1; }
      else
        [[ -z "$migration_hash" ]] || return 1
        read_only=true
      fi
      ;;
    *) (( relay_count == 1 )) || { fail "relay --id requires one 16-character lowercase hexadecimal ID"; return 1; } ;;
  esac
  if [[ "$(uname -s)" != Linux ]] || ! running_as_root; then
    fail "run the relay installer as root on Linux"
    return 1
  fi
  if [[ "$action" == apply ]]; then
    if ! relay_supported_panel "$version"; then
      fail "unsupported panel version $version; use the installer for that release"
      return 1
    fi
    if [[ ! "$listen_port" =~ ^[1-9][0-9]{0,4}$ ||
      ! "$destination" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]{0,253}:[1-9][0-9]{0,4}$ ]]; then
      fail "usage: install.sh relay --id ID --version vX.Y.Z --listen-port PORT --target HOST:PORT"
      return 1
    fi
    target_host="${destination%:*}"
    target_port="${destination##*:}"
    if (( listen_port > 65535 || target_port > 65535 )); then
      fail "UDP ports must be between 1 and 65535"
      return 1
    fi
    if [[ "$(uname -m)" != x86_64 ]]; then
      fail "official relay images currently support x86_64 only"
      return 1
    fi
    ensure_host_dependencies relay || return 1
  elif [[ -n "$listen_port$destination" || ( "$action" != upgrade && -n "$version" ) ]]; then
    fail "relay options do not match $action"
    return 1
  fi
  local dependency
  for dependency in flock jq timeout; do
    have "$dependency" || { fail "relay installer requires $dependency"; return 1; }
  done
  local docker_endpoint="" docker_available=false
  if [[ "$action" != list ]] && ! have docker; then
    fail "DOCKER_UNAVAILABLE: relay installer requires docker"
    return 1
  fi
  if have docker && docker_endpoint="$(docker context inspect --format '{{.Endpoints.docker.Host}}')" &&
    [[ "$docker_endpoint" == unix://* && "${DOCKER_HOST:-unix://}" == unix://* ]] &&
    timeout 10 docker info --format '{{.ServerVersion}}' >/dev/null 2>&1; then
    docker_available=true
  fi
  if [[ "$docker_available" == true ]]; then
    host_compose_available relay || { fail "relay installer requires Docker Compose v2"; return 1; }
  elif [[ "$action" != list && "$action" != status && "$action" != diagnose ]]; then
    fail "DOCKER_UNAVAILABLE: relay installer requires a local Docker daemon"
    return 1
  fi
  local -x COMPOSE_REMOVE_ORPHANS=false
  umask 077
  if ! relay_known_path "$relay_root" && [[ "$read_only" == false ]]; then
    mkdir -m 700 -- "$relay_root" || return 1
  fi
  if ! relay_known_path "$relay_root/.lock"; then
    if [[ "$read_only" == true ]]; then
      if ! relay_known_path "$relay_root" && [[ "$action" == list ]]; then
        if [[ "$docker_available" == false ]]; then printf '%s\n' DOCKER_UNAVAILABLE; fi
        return 0
      fi
      fail "relay installation lock is absent"
      return 1
    fi
    relay_private_dir "$relay_root" && (set -C; : >"$relay_root/.lock") || return 1
  fi
  relay_private_dir "$relay_root" && relay_private_file "$relay_root/.lock" || {
    fail "invalid relay installation directory or lock"
    return 1
  }
  exec 9<>"$relay_root/.lock"
  flock -x -w 30 9 || { fail "relay installer is busy"; return 1; }

  local manager_dir="$relay_root/.manager" manager_store manager_owner manager_compose manager_install manager_upgrade
  local manager_mode=online manager_metadata="" owner
  manager_store="$manager_dir/store"
  manager_owner="$manager_dir/owners"
  manager_compose="$manager_dir/compose.yaml"
  manager_install="$manager_dir/install.json"
  manager_upgrade="$manager_dir/upgrade.json"
  relay_host_paths || return 1
  if [[ "$action" == list ]]; then relay_list; return; fi
  if relay_known_path "$manager_upgrade" && [[ "$read_only" == false ]]; then
    if [[ "$action" == recover && -z "$relay_id" ]]; then relay_upgrade_recover; return; fi
    fail "RECOVERY_REQUIRED: run relay recover without --id"
    return 1
  fi
  if [[ "$action" == migrate ]]; then
    have iptables-save && have ss || { fail "migration requires iptables-save and ss"; return 1; }
    relay_migrate
    return
  fi
  if [[ "$action" == upgrade || "$action" == rollback ]]; then
    relay_manager_upgrade
    return
  fi
  if [[ -z "$relay_id" ]]; then
    if [[ "$action" == status ]]; then relay_shared_dispatch; return; fi
    fail "no pending relay manager upgrade; specify --id to recover a relay"
    return 1
  fi
  relay_dir="$relay_root/$relay_id"
  current="$relay_dir/compose.yaml"
  next="$relay_dir/compose.next.yaml"
  local receipt="$relay_root/.removed-$relay_id"
  if [[ "$action" == recover ]] && relay_known_path "$manager_owner/$relay_id.release"; then
    relay_migration_release_guard
    return
  fi
  owner="$(relay_owner "$relay_id")" || return 1
  # A cached installer can win the interval between a durable PREPARED
  # transaction and the first guard. A legacy directory alone cannot settle
  # ownership while that transaction is still pending.
  if [[ "$owner" == legacy ]] && relay_known_path "$manager_store/state.json"; then
    local disk
    disk="$(relay_disk_state)" || return 1
    if jq -e --arg id "$relay_id" '
      .entries[$id] != null or any(.transactions[]; .id == $id and
        ((.step // "") != "" or .phase == "PREPARED" or .phase == "APPLYING" or .phase == "RECOVERY_REQUIRED"))
    ' <<<"$disk" >/dev/null; then
      owner=recovery
    fi
  fi
  if [[ "$action" == recover && "$owner" != legacy && "$owner" != token ]]; then
    relay_recover_host_id || { fail "RECOVERY_REQUIRED id=$relay_id"; return 1; }
    return
  fi
  if [[ "$action" == apply && ( "$owner" == free || "$owner" == legacy ) ]]; then
    relay_forget_legacy_receipt "$relay_id" || return 1
  fi
  if [[ "$action" == remove && "$owner" == recovery ]] && relay_known_path "$receipt" &&
    ! relay_known_path "$manager_owner/$relay_id.json" && ! relay_known_path "$manager_owner/$relay_id.release" &&
    ! relay_known_path "$current" && ! relay_known_path "$next" && ! relay_known_path "$relay_dir/runtime"; then
    relay_legacy_receipt_valid "$receipt" && rmdir -- "$relay_dir" && sync -- "$relay_root" || {
      fail "RECOVERY_REQUIRED id=$relay_id"
      return 1
    }
    owner=free
  fi
  case "$owner" in
    token) fail "FOREIGN_OWNER id=$relay_id"; return 1 ;;
    recovery) fail "RECOVERY_REQUIRED id=$relay_id"; return 1 ;;
    shared) relay_shared_dispatch; return ;;
    free)
      if [[ "$action" == remove ]] && relay_known_path "$receipt"; then
        relay_legacy_receipt_valid "$receipt" || { fail "RECOVERY_REQUIRED id=$relay_id"; return 1; }
        printf 'RELAY_REMOVED id=%s cleanup=verified mode=offline\n' "$relay_id"
        return
      fi
      if [[ "$action" != apply ]]; then
        printf 'RELAY_UNKNOWN id=%s\n' "$relay_id" >&2
        return 1
      fi
      local status=0
      relay_shared_dispatch || status=$?
      if (( status == 0 )); then return 0; fi
      [[ "$status" == 2 && "$version" =~ ^v0\.21\.[2-5]$ ]] || return 1
      relay_legacy_token_free "$relay_id" || return 1
      warn "installing legacy relay $relay_id with image $version"
      ;;
  esac
  if [[ "$docker_available" == false ]]; then
    printf '%s\n' DOCKER_UNAVAILABLE
    return 1
  fi
  if [[ "$action" == apply && ! "$version" =~ ^v0\.21\.[0-5]$ ]]; then
    fail "image $version does not support the legacy installer; migrate relay $relay_id first"
    return 1
  fi
  if [[ -L "$relay_dir" || -L "$current" || -L "$next" ||
    ( -e "$current" && ! -f "$current" ) || ( -e "$next" && ! -f "$next" ) ]]; then
    fail "unexpected relay installation files; inspect $relay_dir"
    return 1
  fi
  if [[ -L "$relay_dir/runtime" ]] ||
    { [[ -e "$relay_dir/runtime" ]] && [[ ! -d "$relay_dir/runtime" || "$(stat -c '%u:%a' "$relay_dir/runtime")" != 0:700 ]]; }; then
    fail "relay runtime directory must be root-owned with mode 0700; inspect $relay_dir"
    return 1
  fi
  local live="" legacy_container
  legacy_container="$(relay_project_id "awg-forge-relay-$relay_id")" || return 1
  if [[ -n "$legacy_container" ]]; then
    live="$(relay_live_config)" && [[ -n "$live" ]] || return 1
    relay_legacy_identity "$live" "$legacy_container" || {
      fail "FOREIGN_OWNER id=$relay_id"
      return 1
    }
  fi
  if [[ "$action" == recover ]]; then
    if [[ -f "$next" ]]; then relay_recover_update; return; fi
    action=status
  fi
  if [[ -f "$next" ]]; then
    if [[ "$action" == apply ]]; then
      relay_recover_update || { fail "could not recover relay update; inspect $relay_dir"; return 1; }
    else
      live="$(relay_live_config)" || return 1
    fi
  fi
  case "$action" in
    status|diagnose)
      if [[ -f "$next" ]]; then
        warn "relay update was interrupted; run the install command again to recover"
        [[ -n "$live" ]] || { fail "relay has no container"; return 1; }
      else
        live="$current"
      fi
      [[ -f "$live" ]] || { fail "relay is not installed"; return 1; }
      relay_runtime_action "$live" "$action"
      return
      ;;
    remove)
      local cleanup_mode=offline
      if [[ -n "$legacy_container" ]] &&
        [[ "$(docker inspect --type container --format '{{.State.Running}} {{.State.Paused}}' "$legacy_container")" == "true false" ]]; then
        cleanup_mode=online
      fi
      if relay_known_path "$receipt" && relay_legacy_receipt_matches "$receipt"; then
        relay_legacy_receipt_valid "$receipt" || { fail "RECOVERY_REQUIRED id=$relay_id"; return 1; }
        relay_finish_legacy_remove || return 1
      else
        relay_forget_legacy_receipt "$relay_id" && relay_remove_installation "$live" "$receipt" || return 1
      fi
      sync -- "$relay_root" || return 1
      printf 'RELAY_REMOVED id=%s cleanup=verified mode=%s\n' "$relay_id" "$cleanup_mode"
      return
      ;;
  esac
  if [[ "$(cat /proc/sys/net/ipv4/ip_forward)" != 1 ]]; then
    fail "enable IPv4 forwarding on the host before installing a relay"
    return 1
  fi
  if [[ "$target_host" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    target_ip="$target_host"
    route="$(ip -4 route get "$target_ip")" || return 1
    local_ip="$(route_field "$route" src)"
    interface="$(route_field "$route" dev)"
    if [[ ! "$local_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ||
      ! "$interface" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,14}$ ||
      "$route" == local\ * || "$local_ip" == "$target_ip" ]]; then
      fail "target must be routed through a non-local IPv4 interface"
      return 1
    fi
  else
    local_ip=auto
    interface=auto
  fi

  relay_check_local_awg_ports "$listen_port" || return 1

  # Claim a free path exclusively so a concurrent installer cannot supply
  # directories that this attempt would later remove.
  if [[ "$owner" == free ]]; then
    mkdir -- "$relay_dir" || return 1
    if ! mkdir -- "$relay_dir/runtime"; then
      rmdir -- "$relay_dir"
      return 1
    fi
  else
    mkdir -p -- "$relay_dir/runtime" || return 1
  fi
  local draft=""
  trap 'if [[ -n "$draft" ]]; then rm -f -- "$draft"; fi
    if [[ "$owner" == free ]]; then rmdir -- "$relay_dir/runtime" "$relay_dir"; fi' EXIT
  draft="$(mktemp "$relay_dir/.compose.XXXXXX")" || return 1
  relay_write_compose "$draft" && mv -f -- "$draft" "$next" || return 1
  trap - EXIT
  if ! relay_compose "$next" pull; then
    relay_discard_legacy_candidate
    return 1
  fi
  if [[ -f "$current" ]] && cmp -s -- "$current" "$next"; then
    rm -- "$next"
    if relay_compose "$current" exec -T relay /usr/local/bin/udp-relay.sh status "$relay_id" "$listen_port" "$target_host" "$target_port" "$local_ip" "$interface" >/dev/null 2>&1; then
      ok "relay $relay_id is already active"
      return
    fi
    relay_compose "$current" up -d --force-recreate --wait --wait-timeout 45
    return
  fi
  if ! relay_validate "ghcr.io/astronaut808/awg-forge:${version#v}" \
    "$relay_id" "$listen_port" "$target_host" "$target_port" "$local_ip" "$interface"; then
    relay_discard_legacy_candidate
    return 1
  fi
  if [[ -f "$current" ]]; then
    if ! relay_stop_for_replacement; then
      if relay_restore; then rm -- "$next"; else fail "previous relay could not be restarted"; fi
      return 1
    fi
  fi
  if relay_compose "$next" up -d --wait --wait-timeout 45 && mv -f -- "$next" "$current"; then
    ok "relay $relay_id is active"
    return
  fi
  if ! relay_runtime_action "$next" remove; then
    fail "could not clean up the failed relay; inspect $relay_dir"
    return 1
  fi
  if [[ -f "$current" ]]; then
    relay_restore || { fail "previous relay could not be restarted"; return 1; }
  fi
  relay_discard_legacy_candidate
  return 1
)

main() (
  if [[ "${1:-}" == "relay" ]]; then
    shift
    relay_main "$@"
    return
  fi
  local INSTALL_ACTION=fresh
  if [[ "${1:-}" == upgrade ]]; then
    [[ $# == 1 ]] || { fail "usage: install.sh upgrade"; return 1; }
    INSTALL_ACTION=upgrade
    bold "awg-forge upgrade"
  elif (( $# == 0 )); then
    bold "awg-forge quick installer"
    muted "Recommended mode: Docker host networking, Web UI bound to 127.0.0.1, access through SSH tunnel."
  else
    fail "usage: install.sh [upgrade|relay]"
    return 1
  fi
  if [[ "$(uname -s)" != Linux ]]; then
    fail "install.sh is intended for Linux servers"
    return 1
  fi
  require_tty
  local target compose mode=server locked=false opened=false
  target="$(installation_directory)" || return 1
  if [[ -d "$target" ]]; then
    cd -P -- "$target" || return 1
    opened=true
    ok "working directory: $PWD"
    # A minimal host may need util-linux before we can lock the directory.
    if have flock; then
      lock_installation || return 1
      locked=true
    fi
    check_upgrade_pending || return 1
    if [[ "$INSTALL_ACTION" != upgrade ]] && existing_install_found; then
      choose_install_action || return 1
    fi
  fi
  if [[ "$INSTALL_ACTION" == upgrade ]]; then
    if ! $opened || ! existing_install_found; then
      fail "no existing installation to upgrade"
      return 1
    fi
    mode=upgrade
  elif [[ "$(uname -m)" != x86_64 && "$IMAGE" == ghcr.io/astronaut808/awg-forge:* ]]; then
    fail "official images currently support x86_64 only; use a compatible custom IMAGE for this architecture"
    return 1
  fi
  ensure_host_dependencies "$mode" || return 1
  compose="$(compose_cmd)" || return 1
  ok "$compose found"
  if ! $opened; then
    mkdir -p -- "$target" && cd -P -- "$target" || return 1
    ok "working directory: $PWD"
  fi
  if ! $locked; then
    lock_installation || return 1
  fi
  check_upgrade_pending || return 1
  if existing_install_found; then
    [[ "$INSTALL_ACTION" != fresh ]] || { fail "installation appeared during preparation; retry"; return 1; }
  elif [[ "$INSTALL_ACTION" != fresh ]]; then
    fail "installation disappeared during preparation; retry"
    return 1
  fi
  case "$INSTALL_ACTION" in
    upgrade) upgrade_locked "$compose"; return ;;
    reinstall) full_reinstall "$compose" || return 1; INSTALL_ACTION=fresh ;;
    fresh) cleanup_stale_interfaces ;;
  esac
  local existing_state=false
  if [[ -f "$(state_path)" ]]; then
    existing_state=true
  fi

  local route default_interface default_host
  route="$(detect_route)"
  default_interface="$(route_field "$route" "dev")"
  default_host="$(detect_public_ip "$route")"
  default_interface="${default_interface:-eth0}"
  default_host="${default_host:-vpn.example.com}"

  printf '\n'
  bold "Network"
  local server_name server_host external_interface webui_host webui_port tls_mode tls_acme_domain tls_acme_ip tls_acme_email
  server_name=""
  server_host="$default_host"
  if ! $existing_state; then
    server_name="$(prompt "Server name (optional, letters and numbers only)")"
    while ! validate_server_name "$server_name"; do
      warn "Use at most 32 English letters or numbers, or leave the name empty"
      server_name="$(prompt "Server name (optional, letters and numbers only)")"
    done
    if [[ "$default_host" != "vpn.example.com" ]]; then
      muted "Detected outbound address: $default_host. Verify it is the public endpoint; NAT or floating IP can differ."
    fi
    server_host="$(prompt "Server host or public IP" "$default_host")"
  else
    ok "existing state.json found; tunnel settings will be kept"
  fi
  local existing_external_interface existing_webui_host existing_webui_port
  existing_external_interface="$(env_value EXTERNAL_INTERFACE)"
  existing_webui_host="$(env_value WEBUI_HOST)"
  existing_webui_port="$(env_value WEBUI_PORT)"
  external_interface="$(prompt "External interface" "${existing_external_interface:-$default_interface}")"

  tls_mode="off"
  tls_acme_domain=""
  tls_acme_ip=""
  tls_acme_email=""
  local webui_default_host="${existing_webui_host:-127.0.0.1}"
  if [[ "$INSTALL_ACTION" == "fresh" ]]; then
    printf '\n'
    bold "Web UI TLS"
    printf '1) HTTP for loopback or SSH tunnel (default)\n'
    printf '2) ACME certificate for a public DNS domain with automatic renewal (HTTP-01 on TCP/80)\n'
    printf '3) Short-lived ACME certificate for a public IP with automatic renewal (HTTP-01 on TCP/80)\n'
    local tls_choice
    tls_choice="$(prompt "Choose TLS mode" "1")"
    while [[ "$tls_choice" != "1" && "$tls_choice" != "2" && "$tls_choice" != "3" ]]; do
      warn "Choose 1, 2, or 3"
      tls_choice="$(prompt "Choose TLS mode" "1")"
    done
    case "$tls_choice" in
      1)
        webui_default_host="127.0.0.1"
        ;;
      2)
        tls_mode="acme-domain"
        while ! tls_acme_domain="$(normalize_acme_domain "$(prompt "Public DNS domain for the Web UI")")"; do
          warn "Enter a public DNS name, for example panel.example.com"
        done
        webui_default_host="0.0.0.0"
        ;;
      3)
        tls_mode="acme-ip"
        tls_acme_ip="$(prompt "Public IPv4 or IPv6 address for the Web UI" "${default_host:-}")"
        [[ -n "$tls_acme_ip" ]] || { fail "public IP address is required"; exit 1; }
        webui_default_host="$(acme_ip_default_webui_host "$tls_acme_ip")"
        ;;
    esac
  else
    muted "Existing TLS settings will be kept. Use 'awg-forge tls status' to inspect them."
  fi

  printf '\n'
  bold "Web UI"
  webui_host="$(prompt "Web UI bind host" "$webui_default_host")"
  while [[ "$tls_mode" == "acme-domain" ]] && is_loopback_webui_host "$webui_host"; do
    warn "ACME requires a publicly reachable Web UI bind."
    webui_host="$(prompt "Web UI bind host" "0.0.0.0")"
  done
  while [[ "$tls_mode" == "acme-ip" ]] && ! acme_ip_webui_host_matches "$tls_acme_ip" "$webui_host"; do
    warn "ACME IP TLS requires its matching wildcard bind or the exact certificate IP."
    webui_host="$(prompt "Web UI bind host" "$(acme_ip_default_webui_host "$tls_acme_ip")")"
  done
  if ! is_loopback_webui_host "$webui_host"; then
    if [[ "$tls_mode" == "off" ]]; then
      warn "The Web UI will be publicly reachable over HTTP. HTTPS is recommended."
    else
      muted "The Web UI will be publicly reachable over HTTPS. Restrict administration with a firewall or VPN when possible."
    fi
    confirm "Continue with this public Web UI bind?" "n" || exit 1
  fi
  webui_port="$(prompt "Web UI TCP port" "${existing_webui_port:-51821}")"
  while ! validate_port "$webui_port"; do
    warn "Port must be 1..65535"
    webui_port="$(prompt "Web UI TCP port" "${existing_webui_port:-51821}")"
  done
  if port_in_use_tcp "$webui_port"; then
    warn "TCP port $webui_port appears to be in use"
  fi
  if [[ "$INSTALL_ACTION" == "fresh" && ( "$tls_mode" == "acme-domain" || "$tls_mode" == "acme-ip" ) ]]; then
    tls_acme_email="$(prompt "ACME contact email")"
    [[ -n "$tls_acme_email" ]] || { fail "ACME contact email is required"; exit 1; }
    warn "The selected public identifier must reach this host and TCP/80 must be reachable before startup."
    confirm "Accept the certificate authority terms of service?" "n" || exit 1
  fi

  local profile="existing state"
  local tunnel_name="" listen_port="" ipv4_subnet="" dns="" allowed_ips="" keepalive="" mtu=""
  if ! $existing_state; then
    profile="$(choose_install_profile)" || exit 1

    printf '\n'
    bold "Tunnel defaults"
    tunnel_name="$(prompt "Tunnel name / interface" "$(profile_default_name "$profile")")"
    printf '1) Choose a free UDP port automatically (%s)\n' "$DEFAULT_TUNNEL_UDP_PORT_RANGE"
    printf '2) Enter a UDP port manually\n'
    local port_choice
    port_choice="$(prompt "UDP port selection" "1")"
    while [[ "$port_choice" != "1" && "$port_choice" != "2" ]]; do
      warn "Choose 1 or 2"
      port_choice="$(prompt "UDP port selection" "1")"
    done
    if [[ "$port_choice" == "1" ]]; then
      if ! listen_port="$(random_available_udp_port "$DEFAULT_TUNNEL_UDP_PORT_RANGE")"; then
        fail "no free UDP port is available in $DEFAULT_TUNNEL_UDP_PORT_RANGE"
        exit 1
      fi
      ok "selected UDP port $listen_port"
    else
      listen_port="$(prompt "AmneziaWG UDP listen port" "$(profile_default_port "$profile")")"
      while ! validate_port "$listen_port"; do
        warn "Port must be 1..65535"
        listen_port="$(prompt "AmneziaWG UDP listen port" "$(profile_default_port "$profile")")"
      done
      local relay_ports
      relay_ports="$(managed_relay_ports)" || exit 1
      if [[ "$relay_ports" == *" $listen_port "* ]]; then
        fail "UDP port $listen_port is reserved by an awg-forge relay"
        exit 1
      fi
      if port_in_use_udp "$listen_port"; then
        warn "UDP port $listen_port appears to be in use"
      fi
    fi
    ipv4_subnet="$(prompt "IPv4 subnet" "$(profile_default_subnet "$profile")")"
    dns="$(prompt "DNS" "1.1.1.1")"
    allowed_ips="$(prompt "Allowed IPs" "0.0.0.0/0")"
    keepalive="$(prompt "Persistent keepalive" "0")"
    if [[ "$profile" == "awg_3" ]]; then
      mtu="$(prompt "MTU, 0 uses the 3.x default of 1280" "0")"
    else
      mtu="$(prompt "MTU, 0 means Auto" "0")"
    fi
  fi

  printf '\n'
  bold "Security"
  local password session_secret password_generated=false
  password="$(env_value PASSWORD)"
  session_secret="$(env_value SESSION_SECRET)"
  if [[ -z "$password" ]]; then
    password="$(random_hex 12)"
    password_generated=true
    ok "admin password generated"
  else
    ok "existing admin password kept"
  fi
  if [[ -z "$session_secret" ]]; then
    session_secret="$(random_hex 32)"
    ok "session secret generated"
  else
    ok "existing session secret kept"
  fi

  printf '\n'
  bold "Files"
  if [[ -f "$ENV_FILE" ]]; then
    warn "$ENV_FILE already exists; changed runtime values will be backed up and updated"
    confirm "Continue and update $ENV_FILE?" "n" || exit 1
  fi
  if is_loopback_webui_host "$webui_host" && managed_acme_tls_configured; then
    warn "Managed ACME TLS cannot run with a loopback Web UI bind."
    confirm "Disable managed ACME TLS before restricting Web UI access?" "n" || exit 1
    if ! $compose run --rm --no-deps awg-forge tls disable; then
      fail "could not disable managed ACME TLS; Web UI bind was not changed"
      exit 1
    fi
    ok "managed ACME TLS disabled"
  fi
  backup_existing_env
  write_env "$webui_host" "$webui_port" "$password" "$session_secret" "$external_interface" "$INSTALL_ACTION"
  if ! $existing_state; then
    set_env_value SERVER_NAME "$server_name"
  fi
  if [[ "$INSTALL_ACTION" == "fresh" ]]; then
    chmod 600 "$ENV_FILE" || true
  fi
  mkdir -p "$DATA_DIR"
  chmod 700 "$DATA_DIR" || true
  ok "created $DATA_DIR/"
  write_compose_if_missing

  printf '\n'
  bold "Prepare Docker image"
  if confirm "Pull $IMAGE before initialization/start?" "y"; then
    docker pull "$IMAGE"
  fi

  if ! $existing_state; then
    printf '\n'
    bold "Initialize state"
    initialize_state "$server_host" "$tunnel_name" "$listen_port" "$external_interface" "$ipv4_subnet" "$dns" "$allowed_ips" "$keepalive" "$mtu" "$profile"

    printf '\n'
    bold "Configure Web UI TLS"
    if ! configure_tls "$compose" "$tls_mode" "$tls_acme_domain" "$tls_acme_email" "$tls_acme_ip"; then
      fail "could not save Web UI TLS configuration"
      exit 1
    fi
  fi

  migrate_sqlite "$compose"

  printf '\n'
  bold "Start Docker"
  start_compose_service "$compose"

  printf '\n'
  post_start_reconcile
  printf '\n'
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if docker exec "$APP_NAME" awg-forge doctor >/tmp/awg-forge-install-doctor.log 2>&1; then
      cat /tmp/awg-forge-install-doctor.log
      if ! doctor_has_failures /tmp/awg-forge-install-doctor.log; then
        ok "doctor completed"
        if $password_generated; then
          print_next_steps "$server_host" "$webui_host" "$webui_port" "$password" "$profile" "$compose"
        else
          print_next_steps "$server_host" "$webui_host" "$webui_port" "" "$profile" "$compose"
        fi
        return
      fi
      warn "doctor still reports failures; retrying"
    fi
    sleep 2
  done
  if [[ -f /tmp/awg-forge-install-doctor.log ]]; then
    cat /tmp/awg-forge-install-doctor.log
  fi
  if docker exec "$APP_NAME" awg-forge doctor; then
    warn "doctor completed; inspect output above"
  else
    warn "doctor reported issues; inspect output above and run: docker exec $APP_NAME awg-forge doctor"
  fi

  if $password_generated; then
    print_next_steps "$server_host" "$webui_host" "$webui_port" "$password" "$profile" "$compose"
  else
    print_next_steps "$server_host" "$webui_host" "$webui_port" "" "$profile" "$compose"
  fi
)

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
