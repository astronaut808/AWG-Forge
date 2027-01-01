#!/usr/bin/env bash
set -euo pipefail

# Run as root on a disposable Linux Docker host with the image preloaded.
# The firewall and traffic fixtures stay inside a private bridge netns.
if [[ "$(uname -s)" != Linux || "$(id -u)" != 0 ]]; then
  printf '%s\n' 'fence test requires root on Linux' >&2
  exit 77
fi
default_image=ghcr.io/astronaut808/awg-forge@sha256:4f4590a3e00f263b3e384f9a698bfcc4455e1edcc1d8265c8f6ea01d7733c5ce
image="${LEGACY_IMAGE:-$default_image}"
[[ "$image" =~ ^(ghcr\.io/astronaut808/awg-forge@)?sha256:[a-f0-9]{64}$ ]]
[[ "$(docker info --format '{{.OSType}} {{.CgroupVersion}}')" == "linux 2" ]]
image="$(docker image inspect --format '{{.Id}}' "$image")"
[[ "$image" =~ ^sha256:[a-f0-9]{64}$ ]]
repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
dir="$(mktemp -d)"
chmod 700 "$dir"
fixture="awg-relay-fence-$$-$RANDOM"
network=""
ids=()
cleanup() {
  local id
  for id in "${ids[@]}"; do
    [[ "$id" =~ ^[a-f0-9]{64}$ ]] || continue
    docker unpause "$id" >/dev/null 2>&1 || :
    docker rm -f "$id" >/dev/null 2>&1 || :
  done
  [[ -z "$network" ]] || docker network rm "$network" >/dev/null 2>&1 || :
  rm -rf -- "$dir"
}
trap cleanup EXIT

network="$(docker network create --label "io.awg-forge.fence-test=$fixture" "$fixture")"
keeper="$(docker run --rm -d --pull never --network "$network" --sysctl net.ipv4.ip_forward=1 \
  --cap-add NET_ADMIN --entrypoint sleep "$image" infinity)"
ids+=("$keeper")
target="$(docker run --rm -d --pull never --network "$network" --entrypoint perl "$image" -MIO::Socket::INET -e '
  $s=IO::Socket::INET->new(LocalPort=>42420,Proto=>"udp") or die $!;
  while ($p=$s->recv($buf,128)) { $s->send($buf,0,$p) }
')"
ids=("$target" "${ids[@]}")
client="$(docker run --rm -d --pull never --network "$network" --entrypoint sleep "$image" infinity)"
ids=("$client" "${ids[@]}")
addr() { docker inspect --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1"; }
keeper_ip="$(addr "$keeper")"
target_ip="$(addr "$target")"
client_ip="$(addr "$client")"
keeper_pid="$(docker inspect --format '{{.State.Pid}}' "$keeper")"
[[ "$keeper_pid" =~ ^[1-9][0-9]*$ && "$(readlink "/proc/$keeper_pid/ns/net")" != "$(readlink /proc/self/ns/net)" ]]
[[ "$(docker exec "$keeper" readlink /proc/self/ns/net)" == "$(readlink "/proc/$keeper_pid/ns/net")" ]]
[[ "$(docker exec "$keeper" sha256sum /usr/local/bin/udp-relay.sh | cut -d ' ' -f1)" == \
  3e2cfba9bcb5b7029700dc379b0b227f079e17979877bdcf9a59351740e77799 ]]

rules() { docker exec "$keeper" iptables-save | awk '/^-A /'; }
flow() {
  docker exec "$keeper" conntrack -L -f ipv4 -p udp --dst-nat --orig-src "$client_ip" \
    --orig-dst "$keeper_ip" --sport "$source_port" --dport "$listen_port" --reply-src "$target_ip" --reply-port-src 42420
}
ping_relay() {
  docker exec "$client" perl -MIO::Socket::INET -e '
    $s=IO::Socket::INET->new(LocalPort=>$ARGV[1],PeerAddr=>$ARGV[0],PeerPort=>$ARGV[2],Proto=>"udp") or die $!;
    alarm 3; $s->send("awg-fence-fixture") or die $!; $s->recv($got,128);
    die "unexpected reply" unless $got eq "awg-fence-fixture";
  ' "$keeper_ip" "$source_port" "$listen_port"
}
state() { docker inspect --format "$1" "$writer"; }
for mode in term fence; do
  listen_port=40420
  source_port=41420
  owner=0000000000000020
  if [[ "$mode" == fence ]]; then
    listen_port=40421
    source_port=41421
    owner=0000000000000021
  fi
  mapping_dir="$dir/$mode"
  mkdir -m 700 -- "$mapping_dir"
  baseline="$(rules)"
  writer="$(docker run -d --pull never --restart always --network "container:$keeper" --cap-drop ALL \
    --cap-add NET_ADMIN --security-opt no-new-privileges --read-only --tmpfs /run --tmpfs /etc/awg-forge \
    --mount "type=bind,src=$mapping_dir,dst=/var/lib/awg-forge-relay" "$image" \
    relay serve "$owner" "$listen_port" "$target_ip" 42420 "$keeper_ip" eth0)"
  ids=("$writer" "${ids[@]}")
  for ((n=0; n<30; n++)); do
    if [[ -f "$mapping_dir/mapping" ]] &&
      [[ "$(rules | awk -v owner="awg-forge-relay-$owner-" 'index($0,owner){n++} END{print n+0}')" == 4 ]]; then
      break
    fi
    sleep 0.3
  done
  mapping="$(cat -- "$mapping_dir/mapping")"
  [[ "$mapping" == "$keeper_ip $listen_port $target_ip 42420" ]]
  ping_relay
  [[ -n "$(flow)" ]]
  if [[ "$mode" == term ]]; then
    timeout 15 docker stop --time 10 "$writer" >/dev/null
    [[ "$(state '{{.State.Status}} {{.State.ExitCode}}')" == "exited 0" ]]
    [[ "$(rules)" == "$baseline" && ! -e "$mapping_dir/mapping" && -z "$(flow)" ]]
    printf '%s\n' RELAY_FENCE_TERM_CONTROL_OK
    continue
  fi

  docker update --restart=no "$writer" >/dev/null
  pid="$(state '{{.State.Pid}}')"
  initial="$(state '{{.State.StartedAt}} {{.RestartCount}}')"
  before="$(rules)"
  since="$(date +%s)"
  cgroup="$(timeout 20 nsenter --net="/proc/$keeper_pid/ns/net" bash -ceu '
    source "$1"
    exec 8</proc/self/ns/net
    flock -x -w 5 8
    path="$(relay_fence_path "$2" "$3")"
    timeout 5 docker pause "$2" >&2
    grep -Fxq "frozen 1" "$path/cgroup.events"
    grep -Fxq "populated 1" "$path/cgroup.events"
    grep -Fxq "nr_descendants 0" "$path/cgroup.stat"
    printf "%s\n" "$path"
  ' bash "$repo_dir/install.sh" "$writer" "$pid")"
  [[ "$(state '{{.State.Paused}} {{.State.Pid}} {{.HostConfig.RestartPolicy.Name}}')" == "true $pid no" ]]
  [[ "$(rules)" == "$before" && "$(cat -- "$mapping_dir/mapping")" == "$mapping" && -n "$(flow)" ]]
  {
    printf 'writer=%s\ncgroup=%s\nmapping=%s\n' "$writer" "$cgroup" "$mapping"
    cat "$cgroup/cgroup.events"
    printf '%s\n' "$before"
  } >"$dir/snapshot"
  sync -- "$dir/snapshot" "$dir"
  nsenter --net="/proc/$keeper_pid/ns/net" flock -n /proc/self/ns/net true
  grep -Fxq 'frozen 1' "$cgroup/cgroup.events"
  printf '1\n' >"$cgroup/cgroup.kill"
  [[ "$(timeout 10 docker wait "$writer")" == 137 ]]
  [[ "$(state '{{.State.Status}} {{.State.Pid}} {{.State.Restarting}} {{.HostConfig.RestartPolicy.Name}}')" == "exited 0 false no" ]]
  [[ "$(state '{{.State.StartedAt}} {{.RestartCount}}')" == "$initial" && ! -e "$cgroup" ]]
  [[ "$(rules)" == "$before" && "$(cat -- "$mapping_dir/mapping")" == "$mapping" && -n "$(flow)" ]]
  ping_relay
  sleep 2
  [[ "$(state '{{.State.Status}} {{.State.Pid}} {{.State.Restarting}}')" == "exited 0 false" ]]
  events="$(timeout 10 docker events --since "$since" --until "$(date +%s)" \
    --filter "container=$writer" --format '{{.Action}}')"
  grep -Fxq pause <<<"$events"
  grep -Fxq die <<<"$events"
  ! grep -Fxq unpause <<<"$events"
done
printf '%s\n' RELAY_FENCE_CGROUP_KILL_OK
