#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$repo_root/uninstall.sh"

assert_equal() {
  local got="$1"
  local want="$2"
  local label="$3"
  if [[ "$got" != "$want" ]]; then
    printf 'FAIL %s\nwant: %q\ngot:  %q\n' "$label" "$want" "$got" >&2
    exit 1
  fi
}

assert_contains() {
  local got="$1"
  local want="$2"
  local label="$3"
  if [[ "$got" != *"$want"* ]]; then
    printf 'FAIL %s\nmissing: %q\ngot:     %q\n' "$label" "$want" "$got" >&2
    exit 1
  fi
}

assert_not_contains() {
  local got="$1"
  local want="$2"
  local label="$3"
  if [[ "$got" == *"$want"* ]]; then
    printf 'FAIL %s\nunexpected: %q\ngot:        %q\n' "$label" "$want" "$got" >&2
    exit 1
  fi
}

test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT
cd "$test_dir"

mkdir -p bin data custom
cat > data/state.json <<'EOF'
{
  "external_interface": "ens3",
  "warp": {
    "interface_name": "warp0",
    "private_key": "test-private-key"
  },
  "tunnels": [
    {
      "id": "0123456789abcdef",
      "interface_name": "awg0",
      "enabled": true,
      "listen_port": 51820,
      "ipv4_subnet": "10.8.0.0/24",
      "egress_mode": "warp",
      "protocol_params": {
        "Jc": "4"
      },
      "clients": [
        {
          "id": "client-1",
          "enabled": true,
          "notes": "keep { literal braces }"
        }
      ]
    },
    {
      "id": "fedcba9876543210",
      "interface_name": "awg20",
      "enabled": true,
      "listen_port": 51821,
      "ipv4_subnet": "10.20.0.0/24"
    }
  ]
}
EOF
printf 'CONFIG_DIR=%s\n' "$test_dir/custom" > .env

for command in docker docker-compose ip iptables; do
  printf '#!/usr/bin/env bash\nexit 1\n' > "bin/$command"
  chmod +x "bin/$command"
done
printf '#!/usr/bin/env bash\n[[ "$*" == "compose version" ]]\n' > bin/docker
printf 'services:\n  awg-forge: {}\n  sidecar: {}\n' > docker-compose.yml

pipe_output="$(PATH="$test_dir/bin:$PATH" AWG_FORGE_HOME="$test_dir" bash -s -- --dry-run --yes < "$repo_root/uninstall.sh")"
assert_contains "$pipe_output" "uninstall completed" "piped uninstall dry run"
assert_contains "$pipe_output" "cleaning tunnel awg0" "piped uninstall first tunnel"
assert_contains "$pipe_output" "cleaning tunnel awg20" "piped uninstall second tunnel"
assert_contains "$pipe_output" "kept local data and .env" "piped uninstall keeps data by default"
assert_not_contains "$pipe_output" "DRY rm -rf" "piped uninstall does not purge without --purge"
assert_contains "$pipe_output" "DRY docker compose rm --stop --force awg-forge" "the actual uninstall selects the AWG-Forge service"
assert_not_contains "$pipe_output" "down --remove-orphans" "uninstall preserves other services"
assert_contains "$pipe_output" "rule del from 10.8.0.0/24 lookup 51821 protocol 242" "WARP rule matched to persisted subnet"
assert_not_contains "$pipe_output" "10.20.0.0/24 lookup 51821" "WAN subnet has no WARP cleanup"
assert_not_contains "$pipe_output" "route del default dev warp0" "unverified WARP interface is left alone"

printf '#!/usr/bin/env bash\nexit 0\n' > bin/flock
chmod +x bin/flock
if failed_output="$(PATH="$test_dir/bin:$PATH" AWG_FORGE_HOME="$test_dir" bash -s -- --purge --yes 2>&1 < "$repo_root/uninstall.sh")"; then
  printf 'FAIL   uninstall succeeded despite a Compose removal failure\n' >&2
  exit 1
fi
assert_contains "$failed_output" "uninstall cancelled" "Compose removal failure is reported"
[[ -f data/state.json && -f docker-compose.yml && -f .env ]]

mkdir -p no-warp/data
cat > no-warp/data/state.json <<'EOF'
{
  "external_interface": "ens3",
  "tunnels": [
    {
      "id": "0123456789abcdef",
      "interface_name": "awg0",
      "enabled": true,
      "listen_port": 51820,
      "ipv4_subnet": "10.8.0.0/24"
    }
  ]
}
EOF
no_warp_output="$(PATH="$test_dir/bin:$PATH" AWG_FORGE_HOME="$test_dir/no-warp" bash -s -- --dry-run --yes < "$repo_root/uninstall.sh")"
assert_not_contains "$no_warp_output" "51821 proto" "uninstall without configured WARP keeps policy routes"
assert_not_contains "$no_warp_output" "lookup 51821" "uninstall without configured WARP keeps policy rules"

purge_output="$(PATH="$test_dir/bin:$PATH" AWG_FORGE_HOME="$test_dir" bash -s -- --dry-run --yes --purge < "$repo_root/uninstall.sh")"
assert_contains "$purge_output" "DRY rm -rf data .env docker-compose.yml" "piped uninstall purges only with --purge"

printf 'OK   uninstall supports curl pipe execution with strict shell options\n'

assert_equal "$(state_path)" "data/state.json" "state path"
assert_equal "$(state_external_interface "$(state_path)")" "ens3" "external interface"
assert_equal "$(state_tunnels "$(state_path)")" $'0123456789abcdef|awg0|51820|10.8.0.0/24|warp|true\nfedcba9876543210|awg20|51821|10.20.0.0/24||true' "tunnel state"
assert_equal "$(state_warp_interface "$(state_path)")" "warp0" "WARP interface"

printf 'OK   uninstall reads managed tunnels and external interface from host state\n'

DRY_RUN=true
have() {
  [[ "$1" == "iptables" ]]
}
iptables() {
  return 0
}

output="$(iptables_delete_all "" FORWARD -i awg0 -j ACCEPT)"
assert_equal "$output" "DRY iptables -D FORWARD -i awg0 -j ACCEPT" "legacy forward cleanup"

printf 'OK   uninstall dry-run terminates when an iptables rule exists\n'

output="$(cleanup_tunnel_rules "0123456789abcdef" "awg0" "51820" "10.8.0.0/24" "ens3")"
assert_contains "$output" "-t nat -D POSTROUTING -s 10.8.0.0/24 -o ens3 -j MASQUERADE" "WAN legacy NAT cleanup"
assert_contains "$output" "-t nat -D POSTROUTING -s 10.8.0.0/24 -o warp0 -j MASQUERADE" "WARP legacy NAT cleanup"
assert_contains "$output" "--comment awg-forge-0123456789abcdef-masquerade" "tagged NAT cleanup"
assert_contains "$output" "--comment awg-forge-0123456789abcdef-input-udp" "tagged input cleanup"
assert_contains "$output" "--comment awg-forge-0123456789abcdef-forward-egress" "tagged egress cleanup"
assert_contains "$output" "--comment awg-forge-0123456789abcdef-forward-return" "tagged return cleanup"

printf 'OK   uninstall dry-run removes legacy and tagged managed firewall rules\n'

warp_output="$(cleanup_tunnel_rules "0123456789abcdef" "awg0" "51820" "10.8.0.0/24" "warp0")"
assert_equal "$(grep -Fxc 'DRY iptables -t nat -D POSTROUTING -s 10.8.0.0/24 -o warp0 -j MASQUERADE' <<< "$warp_output")" "1" "single WARP legacy NAT cleanup"

printf 'OK   uninstall does not duplicate legacy WARP cleanup when WARP is the external interface\n'

have() {
  [[ "$1" == "iptables" || "$1" == "ip" ]]
}
output="$(cleanup_warp_tunnel_policy awg0 10.8.0.0/24)"
assert_contains "$output" "DRY ip -4 rule del from 10.8.0.0/24 lookup 51821 protocol 242" "scoped WARP policy rule cleanup"
assert_contains "$output" "DRY ip -4 route del 10.8.0.0/24 dev awg0 table 51821 proto 242" "scoped WARP route cleanup"
assert_not_contains "$output" "flush" "cleanup leaves other entries in the WARP routing table"

printf 'OK   uninstall dry-run removes WARP policy routing\n'

output="$(run_compose "docker compose" rm --stop --force awg-forge)"
assert_equal "$output" "DRY docker compose rm --stop --force awg-forge" "Compose service-only dry run"

printf 'OK   uninstall dry-run removes only the awg-forge Compose service\n'
