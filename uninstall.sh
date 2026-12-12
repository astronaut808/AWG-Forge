#!/usr/bin/env bash
set -euo pipefail

APP_NAME="awg-forge"
INSTALL_DIR_DEFAULT="/opt/awg-forge"
ENV_FILE=".env"
COMPOSE_FILE="docker-compose.yml"
DATA_DIR="data"

YES=false
PURGE=false
DRY_RUN=false
REMOVE_ORPHANS=false

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
muted() { printf '\033[2m%s\033[0m\n' "$*"; }
ok() { printf '\033[32mOK\033[0m   %s\n' "$*"; }
warn() { printf '\033[33mWARN\033[0m %s\n' "$*"; }
fail() { printf '\033[31mERR\033[0m  %s\n' "$*" >&2; }

usage() {
  cat <<'EOF'
Usage: uninstall.sh [--yes] [--purge] [--dry-run] [--remove-orphans]

Stops awg-forge, removes AWG runtime interfaces, and deletes managed firewall
rules. Data is kept by default.

Options:
  --yes       Do not prompt for confirmation.
  --purge     Remove .env, data/, and docker-compose.yml after shutdown.
  --dry-run   Print actions without changing the system.
  --remove-orphans
              Also remove AWG-like runtime interfaces missing from state.json.
  --help      Show this help.
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --yes|-y) YES=true ;;
      --purge) PURGE=true ;;
      --dry-run) DRY_RUN=true ;;
      --remove-orphans) REMOVE_ORPHANS=true ;;
      --help|-h) usage; exit 0 ;;
      *) fail "unknown option: $1"; usage; exit 1 ;;
    esac
    shift
  done
}

confirm() {
  local label="$1"
  local default="${2:-n}"
  local value suffix
  if $YES; then
    return 0
  fi
  if [[ ! -r /dev/tty ]]; then
    fail "confirmation requires a TTY; pass --yes for non-interactive uninstall"
    exit 1
  fi
  if [[ "$default" == "y" ]]; then suffix="Y/n"; else suffix="y/N"; fi
  printf '%s [%s]: ' "$label" "$suffix" > /dev/tty
  read -r value < /dev/tty
  value="${value:-$default}"
  [[ "$value" =~ ^[Yy]$ ]]
}

have() { command -v "$1" >/dev/null 2>&1; }

run() {
  if $DRY_RUN; then
    printf 'DRY '
    printf '%q' "$1"
    shift || true
    printf ' %q' "$@"
    printf '\n'
    return 0
  fi
  "$@"
}

compose_cmd() {
  if have docker && docker compose version >/dev/null 2>&1; then
    printf 'docker compose'
    return
  fi
  if have docker-compose; then
    printf 'docker-compose'
    return
  fi
  return 1
}

run_compose() {
  local compose="$1"
  shift
  local -a command
  read -r -a command <<<"$compose"
  run "${command[@]}" "$@"
}

prepare_workdir() {
  local script_dir script_source target
  script_source="${BASH_SOURCE[0]:-}"
  script_dir=""
  if [[ -n "$script_source" ]]; then
    script_dir="$(cd "$(dirname "$script_source")" >/dev/null 2>&1 && pwd -P || true)"
  fi
  target="${AWG_FORGE_HOME:-}"
  if [[ -z "$target" ]]; then
    if [[ -n "$script_dir" && -f "$script_dir/$COMPOSE_FILE" ]]; then
      target="$script_dir"
    else
      target="$INSTALL_DIR_DEFAULT"
    fi
  fi
  if [[ ! -d "$target" ]]; then
    fail "install directory not found: $target"
    exit 1
  fi
  cd "$target"
  ok "working directory: $target"
}

env_value() {
  local key="$1"
  if [[ -f "$ENV_FILE" ]]; then
    awk -F= -v key="$key" '$1 == key {print substr($0, length(key) + 2); exit}' "$ENV_FILE"
  fi
}

state_path() {
  local config_dir
  if [[ -f "$DATA_DIR/state.json" ]]; then
    printf '%s/state.json' "$DATA_DIR"
    return
  fi
  config_dir="$(env_value CONFIG_DIR)"
  if [[ -n "$config_dir" && "$config_dir" != "/etc/awg-forge" && -f "$config_dir/state.json" ]]; then
    printf '%s/state.json' "$config_dir"
    return
  fi
  printf '%s/state.json' "$DATA_DIR"
}

state_external_interface() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  awk -F'"' '/"external_interface":/ { print $4; exit }' "$file"
}

state_tunnels() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  awk '
    function brace_delta(line, i, char, escaped, in_string, opens, closes) {
      for (i = 1; i <= length(line); i++) {
        char = substr(line, i, 1)
        if (in_string) {
          if (escaped) {
            escaped = 0
          } else if (char == "\\") {
            escaped = 1
          } else if (char == "\"") {
            in_string = 0
          }
          continue
        }
        if (char == "\"") {
          in_string = 1
        } else if (char == "{") {
          opens++
        } else if (char == "}") {
          closes++
        }
      }
      return opens - closes
    }

    /"tunnels": \[/ { in_tunnels=1; next }
    !in_tunnels { next }
    depth == 0 && /^[[:space:]]*\]/ { exit }
    {
      delta = brace_delta($0)
      if (depth == 0) {
        if (delta > 0) {
          depth += delta
          id=iface=port=subnet=egress=enabled=""
        }
        next
      }
      previous_depth = depth
      if (depth == 1) {
        if (/"id":/) { id=$2; gsub(/[",]/, "", id) }
        if (/"interface_name":/) { iface=$2; gsub(/[",]/, "", iface) }
        if (/"listen_port":/) { port=$2; gsub(/,/, "", port) }
        if (/"ipv4_subnet":/) { subnet=$2; gsub(/[",]/, "", subnet) }
        if (/"egress_mode":/) { egress=$2; gsub(/[",]/, "", egress) }
        if (/"enabled":/) { enabled=$2; gsub(/,/, "", enabled) }
      }
      depth += delta
      if (previous_depth == 1 && depth == 0 && iface && port && subnet && enabled) {
        print id "|" iface "|" port "|" subnet "|" egress "|" enabled
      }
      next
    }
  ' "$file"
}

state_warp_interface() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  awk -F'"' '
    /"warp":/ { in_warp=1; next }
    in_warp && /"tunnels":/ { exit }
    in_warp && /"interface_name":/ { iface=$4 }
    in_warp && /"private_key":/ { configured=1 }
    END {
      if (configured) print (iface == "" ? "warp0" : iface)
    }
  ' "$file"
}

state_warp_private_key() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  awk -F'"' '
    /"warp":/ { in_warp=1; next }
    in_warp && /"tunnels":/ { exit }
    in_warp && /"private_key":/ {
      key=$4
      sub(/#.*/, "", key)
      gsub(/[[:space:]]/, "", key)
      if (key != "") print key
      exit
    }
  ' "$file"
}

state_interfaces() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  awk '
    /"interface_name":/ {
      iface=$2
      gsub(/[",]/, "", iface)
      if (iface != "") print iface
    }
  ' "$file"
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

iptables_delete_all() {
  local table="$1"
  shift
  local args=("$@")
  have iptables || return 0
  if $DRY_RUN; then
    if [[ -n "$table" ]]; then
      iptables -t "$table" -C "${args[@]}" >/dev/null 2>&1 || return 0
      run iptables -t "$table" -D "${args[@]}"
    else
      iptables -C "${args[@]}" >/dev/null 2>&1 || return 0
      run iptables -D "${args[@]}"
    fi
    return 0
  fi
  while true; do
    if [[ -n "$table" ]]; then
      iptables -t "$table" -C "${args[@]}" >/dev/null 2>&1 || break
      run iptables -t "$table" -D "${args[@]}" || break
    else
      iptables -C "${args[@]}" >/dev/null 2>&1 || break
      run iptables -D "${args[@]}" || break
    fi
  done
}

remove_warp_policy_entry() {
  have ip || return 0
  if $DRY_RUN; then
    run ip -4 "$@"
  else
    ip -4 "$@" >/dev/null 2>&1 || true
  fi
}

cleanup_warp_tunnel_policy() {
  local iface="$1" subnet="$2"
  [[ -n "$iface" && "$subnet" =~ ^[0-9.]+/[0-9]+$ ]] || return 0
  # Match the entries emitted by internal/warp for this persisted tunnel.
  remove_warp_policy_entry rule del from "$subnet" lookup 51821 protocol 242
  remove_warp_policy_entry route del "$subnet" dev "$iface" table 51821 proto 242
}

owned_warp_interface() {
  local iface="$1" state="$2" expected actual
  [[ "$iface" =~ ^[A-Za-z][A-Za-z0-9_.-]*$ ]] || return 1
  have ip && have awg || return 1
  ip link show "$iface" >/dev/null 2>&1 || return 1
  expected="$(state_warp_private_key "$state" | awg pubkey 2>/dev/null)" || return 1
  actual="$(awg show "$iface" public-key 2>/dev/null)" || return 1
  [[ -n "$expected" && "$actual" == "$expected" ]]
}

cleanup_tunnel_rules() {
  local tunnel_id="$1"
  local iface="$2"
  local port="$3"
  local subnet="$4"
  local external_interface="$5"
  [[ -n "$subnet" && -n "$external_interface" ]] && iptables_delete_all nat POSTROUTING -s "$subnet" -o "$external_interface" -j MASQUERADE
  [[ -n "$subnet" && "$external_interface" != "warp0" ]] && iptables_delete_all nat POSTROUTING -s "$subnet" -o warp0 -j MASQUERADE
  [[ -n "$port" ]] && iptables_delete_all "" INPUT -p udp -m udp --dport "$port" -j ACCEPT
  [[ -n "$iface" ]] && iptables_delete_all "" FORWARD -i "$iface" -j ACCEPT
  [[ -n "$iface" ]] && iptables_delete_all "" FORWARD -o "$iface" -j ACCEPT
  cleanup_tagged_tunnel_rules "$tunnel_id" "$iface" "$port" "$subnet" "$external_interface"
}

cleanup_tagged_tunnel_rules() {
  local tunnel_id="$1"
  local iface="$2"
  local port="$3"
  local subnet="$4"
  local external_interface="$5"
  local tag egress
  local -a egresses
  [[ -n "$tunnel_id" && -n "$iface" && -n "$port" && -n "$subnet" && -n "$external_interface" ]] || return 0
  if [[ ! "$tunnel_id" =~ ^[A-Za-z0-9_-]+$ ]] || (( ${#tunnel_id} > 220 )); then
    warn "cannot derive managed firewall tags for tunnel $iface from an invalid state ID"
    return 0
  fi
  tag="awg-forge-$tunnel_id"
  egresses=("$external_interface")
  if [[ "$external_interface" != "warp0" ]]; then
    egresses+=("warp0")
  fi
  iptables_delete_all "" INPUT -p udp -m udp --dport "$port" -m comment --comment "$tag-input-udp" -j ACCEPT
  for egress in "${egresses[@]}"; do
    iptables_delete_all nat POSTROUTING -s "$subnet" -o "$egress" -m comment --comment "$tag-masquerade" -j MASQUERADE
    iptables_delete_all "" FORWARD -i "$iface" -s "$subnet" -o "$egress" -m conntrack --ctstate NEW,ESTABLISHED,RELATED -m comment --comment "$tag-forward-egress" -j ACCEPT
    iptables_delete_all "" FORWARD -i "$egress" -o "$iface" -d "$subnet" -m conntrack --ctstate ESTABLISHED,RELATED -m comment --comment "$tag-forward-return" -j ACCEPT
  done
}

cleanup_interface() {
  local iface="$1" use_hooks="${2:-true}"
  [[ -n "$iface" ]] || return
  if [[ "$use_hooks" == true ]] && have awg-quick && [[ -f "/etc/amnezia/amneziawg/$iface.conf" ]]; then
    if $DRY_RUN; then
      run awg-quick down "$iface"
    else
      awg-quick down "$iface" >/dev/null 2>&1 || true
    fi
  fi
  if have ip && ip link show "$iface" >/dev/null 2>&1; then
    if $DRY_RUN; then
      run ip link delete "$iface"
    else
      ip link delete "$iface" >/dev/null 2>&1 || true
    fi
  fi
}

cleanup_orphan_interfaces() {
  local state_file="${1:-}"
  local known=" "
  local iface
  if [[ -n "$state_file" && -f "$state_file" ]]; then
    while IFS= read -r iface; do
      [[ -n "$iface" ]] || continue
      known+="$iface "
    done < <(state_interfaces "$state_file")
  fi
  while IFS= read -r iface; do
    [[ -n "$iface" ]] || continue
    if [[ "$known" == *" $iface "* ]]; then
      continue
    fi
    warn "found runtime interface without state cleanup context: $iface"
    cleanup_interface "$iface"
    iptables_delete_all "" FORWARD -i "$iface" -j ACCEPT
    iptables_delete_all "" FORWARD -o "$iface" -j ACCEPT
  done < <(awg_like_interfaces)
}

main() (
  bold "awg-forge uninstall"
  prepare_workdir
  if ! $DRY_RUN &&
     { ! command -v flock >/dev/null || ! exec 9<. || ! flock -n 9; }; then
    fail "could not lock this installation (flock is required); check for another installer or uninstall process"
    return 1
  fi
  if ! $DRY_RUN && [[ -e .awg-forge-upgrade-pending || -L .awg-forge-upgrade-pending ]]; then
    fail "an interrupted upgrade needs manual recovery; inspect .awg-forge-upgrade-pending for the backup location"
    return 1
  fi
  confirm "Stop awg-forge and remove runtime interfaces/firewall rules?" "n" || exit 1

  local compose=""
  compose="$(compose_cmd || true)"
  local state
  state="$(state_path)"

  if [[ -n "$compose" && -f "$COMPOSE_FILE" ]]; then
    if ! run_compose "$compose" rm --stop --force "$APP_NAME"; then
      fail "could not stop and remove awg-forge; uninstall cancelled"
      return 1
    fi
    ok "awg-forge container removed if it existed"
  elif have docker; then
    if $DRY_RUN; then
      run docker rm -f "$APP_NAME"
    else
      local containers
      if ! containers="$(docker ps -a --format '{{.Names}}')" ||
         { grep -Fxq "$APP_NAME" <<<"$containers" && ! docker rm -f "$APP_NAME"; }; then
        fail "could not stop and remove awg-forge; uninstall cancelled"
        return 1
      fi
    fi
    ok "container removed if it existed"
  fi

  local external_interface
  external_interface="$(state_external_interface "$state")"
  external_interface="${external_interface:-$(env_value EXTERNAL_INTERFACE)}"
  external_interface="${external_interface:-eth0}"

  if [[ -f "$state" ]]; then
    local warp_interface="" warp_configured=false
    if state_warp_private_key "$state" | grep . >/dev/null; then
      warp_configured=true
    fi
    while IFS='|' read -r tunnel_id iface port subnet egress _enabled; do
      [[ -n "$iface" ]] || continue
      warn "cleaning tunnel $iface"
      cleanup_tunnel_rules "$tunnel_id" "$iface" "$port" "$subnet" "$external_interface"
      if [[ "$egress" == "warp" && "$iface" != -* ]] && $warp_configured; then
        warp_interface="${warp_interface:-$(state_warp_interface "$state")}"
        warp_interface="${warp_interface:-warp0}"
        cleanup_warp_tunnel_policy "$iface" "$subnet"
      fi
      cleanup_interface "$iface"
    done < <(state_tunnels "$state")
    if [[ -n "$warp_interface" ]] && owned_warp_interface "$warp_interface" "$state"; then
      remove_warp_policy_entry route del default dev "$warp_interface" table 51821 proto 242
      cleanup_interface "$warp_interface" false
    elif [[ -n "$warp_interface" ]]; then
      warn "leaving WARP interface $warp_interface: ownership could not be verified"
    fi
    if $REMOVE_ORPHANS; then
      cleanup_orphan_interfaces "$state"
    fi
  else
    warn "state file not found; exact managed interfaces and firewall rules cannot be determined"
    if $REMOVE_ORPHANS; then
      cleanup_orphan_interfaces
    else
      warn "leaving AWG-like interfaces untouched; use --remove-orphans only after reviewing them"
    fi
  fi

  if $PURGE || { ! $YES && confirm "Remove .env, data/, and docker-compose.yml?" "n"; }; then
    run rm -rf "$DATA_DIR" "$ENV_FILE" "$COMPOSE_FILE"
    ok "local install files removed"
  else
    ok "kept local data and .env"
  fi
  ok "uninstall completed"
)

if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
  parse_args "$@"
  main
fi
