#!/usr/bin/env bash
set -euo pipefail

# Run only in a dedicated Linux guest. A private Compose project and store
# isolate the test from installed relays. Its forwarding uses the host netns.
if [[ "${1:-}" != --disposable-host || "$(uname -s)" != Linux || "$(id -u)" != 0 ]]; then
  printf '%s\n' 'usage: sudo IMAGE=repo@sha256:DIGEST bash test-docker-relay-manager.sh --disposable-host' >&2
  exit 77
fi
command -v python3 >/dev/null && command -v nsenter >/dev/null || exit 77
image="${IMAGE:?supply a preloaded immutable manager image}"
[[ "$image" =~ ^(ghcr\.io/astronaut808/awg-forge|localhost:5000/awg-forge-acceptance)@sha256:[a-f0-9]{64}$ ]]
image_id="$(docker image inspect --format '{{.Id}}' "$image")"
[[ "$image_id" =~ ^sha256:[a-f0-9]{64}$ ]]
repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
umask 077
dir="$(mktemp -d /tmp/awg-host-test.XXXXXXXX)"
suffix="${dir##*.}"
project="awg-relay-test-${suffix,,}"
network=""
target=""
client=""
traffic=""
cleanup() {
  local container
  if [[ -n "$traffic" ]]; then
    touch "$dir/end" >/dev/null 2>&1 || :
    wait "$traffic" || :
  fi
  if [[ -f "$dir/relays/.manager/store/state.json" ]]; then
    # Ask the installer to clean up only the fixture's own active IDs.
    local id
    while IFS= read -r id; do
      [[ "$id" == "${a:-}" || "$id" == "${b:-}" ]] || continue
      relay_main remove --id "$id" || :
    done < <(jq -r '.entries | keys[]' "$dir/relays/.manager/store/state.json")
  fi
  for container in "$client" "$target"; do
    [[ "$container" =~ ^[a-f0-9]{64}$ ]] || continue
    docker rm -f "$container" >/dev/null 2>&1 || :
  done
  [[ -z "$network" ]] || docker network rm "$network" >/dev/null 2>&1 || :
  local containers
  if containers="$(docker ps -aq --filter "label=com.docker.compose.project=$project")" && [[ -z "$containers" ]]; then
    rm -rf -- "$dir"
  else
    printf 'Retained test store for recovery at %s\n' "$dir" >&2
  fi
}
trap cleanup EXIT
network="$(docker network create "$project")"
target="$(docker run --rm -d --pull never --network "$network" --entrypoint perl "$image" -MIO::Socket::INET -e '
  $s=IO::Socket::INET->new(LocalPort=>42420,Proto=>"udp") or die $!;
  while ($p=$s->recv($buf,128)) { $s->send($buf,0,$p) }
')"
client="$(docker run --rm -d --pull never --network "$network" --entrypoint sleep "$image" infinity)"
listen_ip="$(docker network inspect --format '{{(index .IPAM.Config 0).Gateway}}' "$network")"
addr() { docker inspect --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1"; }
target_ip="$(addr "$target")"
client_ip="$(addr "$client")"
a="$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
b="$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
[[ "$a" != "$b" ]]
printf 'image=%s id=%s host=%s\n' "$image" "$image_id" "$(uname -sm)"
sed -e "s@relay_root=/opt/awg-forge-relays@relay_root=$dir/relays@" \
  -e "s@^RELAY_MANAGER_PROJECT=awg-forge-relay-manager@RELAY_MANAGER_PROJECT=$project@" \
  "$repo_dir/install.sh" >"$dir/install.sh"
source "$dir/install.sh"
export RELAY_MANAGER_IMAGE_REPO="${image%@*}"
# Supply a release fixture only at the HTTP boundary. Docker still pulls
# and validates that manifest's exact digest and probes the real binary.
curl() {
  [[ "${!#}" == https://github.com/astronaut808/awg-forge/releases/download/v0.22.0/relay-manager-linux-amd64.json ]] || return 1
  jq -cn --arg image "$image" '{schema:1,version:"v0.22.0",image:$image}'
  printf '%s\n' '200:1'
}
apply() { relay_main --id "$1" --version v0.21.1 --listen-port "$2" --target "$target_ip:42420"; }
flow() {
  conntrack -L -f ipv4 -p udp --zone 0 --dst-nat --orig-src "$client_ip" --orig-dst "$listen_ip" \
    --sport "$1" --dport "$2" --reply-src "$target_ip" --reply-port-src 42420 -o id |
    awk '{for(i=1;i<=NF;i++) if ($i ~ /^id=/) print $i}'
}
ping() {
  docker exec "$client" perl -MIO::Socket::INET -e '
    $s=IO::Socket::INET->new(PeerAddr=>$ARGV[0],PeerPort=>$ARGV[1],LocalPort=>$ARGV[2],ReuseAddr=>1,Proto=>"udp") or die $!;
    alarm 4; $s->send("awg-acceptance") or die $!; $s->recv($got,128);
    die "unexpected reply" unless $got eq "awg-acceptance";
  ' "$listen_ip" "$1" "$2"
}

# Keep one connected socket alive through the DNAT gap. The kernel event
# stream must show that the specific new untranslated tuple was removed.
connected_switch() {
  local pid client_pid event_pid
  docker exec -d "$target" perl -MIO::Socket::INET -e '
    $s=IO::Socket::INET->new(LocalPort=>42421,Proto=>"udp") or die $!;
    while ($p=$s->recv($buf,128)) { $s->send("new:$buf",0,$p) }
  '
  apply "$a" 39515
  client_pid="$(docker inspect --format '{{.State.Pid}}' "$client")"
  [[ "$client_pid" =~ ^[1-9][0-9]*$ &&
    "$(readlink "/proc/$client_pid/ns/net")" == "$(docker exec "$client" readlink /proc/self/ns/net)" &&
    "$(readlink "/proc/$client_pid/ns/net")" != "$(readlink /proc/self/ns/net)" ]]
  timeout 75 conntrack -E -o id --event-mask NEW,DESTROY -p udp --orig-src "$client_ip" \
    --orig-dst "$listen_ip" --sport 39516 --dport 39515 >"$dir/events.log" 2>"$dir/events.err" &
  event_pid=$!
  sleep 1
  timeout 70 nsenter --net="/proc/$client_pid/ns/net" python3 - "$listen_ip" "$dir" <<'PYTHON' &
import os
import socket
import sys
import time

s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("", 39516))
s.connect((sys.argv[1], 39515))
s.settimeout(.01)
start = time.monotonic()
while time.monotonic() - start < 60:
    try:
        s.send(b"switch")
        reply = s.recv(64)
        if reply == b"switch":
            open(sys.argv[2] + "/old", "w").close()
        if reply == b"new:switch":
            print("RELAY_MANAGER_CONNECTED_SWITCH_OK")
            break
    except (TimeoutError, ConnectionRefusedError):
        pass
    time.sleep(.001)
else:
    raise SystemExit("new target did not answer the original connected socket")
PYTHON
  pid=$!
  for _ in {1..20}; do [[ -f "$dir/old" ]] && break; sleep .1; done
  [[ -f "$dir/old" ]] || return 1
  relay_main --id "$a" --version v0.21.1 --listen-port 39515 --target "$target_ip:42421" || return 1
  wait "$pid" || return 1
  kill "$event_pid" 2>/dev/null || :
  wait "$event_pid" 2>/dev/null || :
  cat "$dir/events.log"
  awk -v local_ip="$listen_ip" '
    /\[NEW\]/ && index($0, "src=" local_ip " ") && /sport=39515 / {
      for (i=1;i<=NF;i++) if ($i ~ /^id=/) pending[$i]=1
    }
    /\[DESTROY\]/ {
      for (i=1;i<=NF;i++) if (pending[$i]) confirmed=1
    }
    END {exit !confirmed}
  ' "$dir/events.log" || return 1
  relay_main remove --id "$a" || return 1
  printf '%s\n' RELAY_MANAGER_UNTRANSLATED_FLOW_ID_OK
}

if [[ "${2:-}" == --switch-only ]]; then
  connected_switch
  exit
fi
apply "$a" 39484
manager_identity() {
  local container
  container="$(relay_project_id "$project")" && [[ -n "$container" ]] || return 1
  docker inspect --format '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' "$container"
}
initial_identity="$(manager_identity)"
[[ "$(jq -er .digest "$dir/relays/.manager/install.json")" == "$image" ]]
[[ "$(jq -er .image_id "$dir/relays/.manager/install.json")" == "$image_id" ]]
docker exec "${initial_identity%% *}" awg-forge relay-manager health | jq -e '.code == "OK"' >/dev/null
printf 'manager=%s\n' "$initial_identity"
client_pid="$(docker inspect --format '{{.State.Pid}}' "$client")"
[[ "$client_pid" =~ ^[1-9][0-9]*$ &&
  "$(readlink "/proc/$client_pid/ns/net")" == "$(docker exec "$client" readlink /proc/self/ns/net)" &&
  "$(readlink "/proc/$client_pid/ns/net")" != "$(readlink /proc/self/ns/net)" ]]
timeout 260 nsenter --net="/proc/$client_pid/ns/net" python3 - "$listen_ip" "$dir/end" >"$dir/traffic.log" <<'PYTHON' &
import os
import socket
import sys
import time

client = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
client.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
client.bind(("", 39489))
client.connect((sys.argv[1], 39484))
client.settimeout(3)
count = 0
start = last = time.monotonic()
max_gap = 0
while not os.path.exists(sys.argv[2]):
    count += 1
    packet = f"awg-live-test-{count}".encode()
    client.send(packet)
    if client.recv(128) != packet:
        raise SystemExit(f"incorrect A sequence at {count}")
    now = time.monotonic()
    max_gap = max(max_gap, now - last)
    last = now
    time.sleep(max(0, start + count / 100 - now))
elapsed = time.monotonic() - start
print(f"A_PACKETS={count} seconds={elapsed:.3f} rate={count / elapsed:.2f} max_gap={max_gap:.3f}")
if count < 6000 or count / elapsed < 99:
    raise SystemExit("insufficient test traffic")
PYTHON
traffic=$!
sleep 30
original_flow="$(flow 39489 39484)"
[[ "$original_flow" =~ ^id=[0-9]+$ ]]
if apply "$b" 39484 >"$dir/conflict.log" 2>&1; then exit 1; fi
grep -Fq PORT_CONFLICT "$dir/conflict.log"
[[ "$(manager_identity)" == "$initial_identity" ]]
apply "$b" 39485
ping 39485 39489
[[ -n "$(flow 39489 39485)" ]]
apply "$b" 39486
[[ -z "$(flow 39489 39485)" ]]
ping 39486 39489
[[ -n "$(flow 39489 39486)" ]]
[[ "$(flow 39489 39484)" == "$original_flow" ]]
relay_main remove --id "$b"
[[ -z "$(flow 39489 39486)" ]]
[[ "$(flow 39489 39484)" == "$original_flow" ]]
# Interrupt after the durable PREPARED response but before the execute call.
if ( relay_commit_request() { return 1; }; apply "$b" 39485 ); then exit 1; fi
jq -e --arg id "$b" 'any(.transactions[]; .id == $id and .phase == "PREPARED")' \
  "$dir/relays/.manager/store/state.json" >/dev/null
relay_main recover --id "$b"
jq -e --arg id "$b" 'all(.transactions[]; .id != $id or .phase == "ROLLED_BACK" or .phase == "COMMITTED")' \
  "$dir/relays/.manager/store/state.json" >/dev/null
[[ "$(flow 39489 39484)" == "$original_flow" ]]
sleep 30
[[ "$(manager_identity)" == "$initial_identity" && "$(flow 39489 39484)" == "$original_flow" ]]
touch "$dir/end"
wait "$traffic"
traffic=""
cat "$dir/traffic.log"
printf '%s\n' RELAY_MANAGER_HOT_CRUD_RECOVERY_OK
# Stop the exact, isolated test service. Offline cleanup must remove only A
# and leave a durable tombstone and the compatibility guard for each ID.
container="$(relay_project_id "$project")"
[[ "$container" =~ ^[a-f0-9]{64}$ ]]
docker stop --timeout 15 "$container" >/dev/null
relay_main remove --id "$a" | tee "$dir/remove.log"
grep -Fxq "RELAY_REMOVED id=$a cleanup=verified mode=offline" "$dir/remove.log"
[[ -z "$(flow 39489 39484)" && -z "$(relay_project_id "$project")" ]]
[[ ! -e "$dir/relays/.manager/compose.yaml" ]]
relay_guard_valid "$dir/relays/$a"
relay_guard_valid "$dir/relays/$b"
relay_main remove --id "$a"
printf '%s\n' RELAY_MANAGER_OFFLINE_IDEMPOTENT_OK
