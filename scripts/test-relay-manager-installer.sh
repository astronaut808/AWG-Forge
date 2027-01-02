#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2154
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
dir="$(mktemp -d)"
trap 'rm -rf -- "$dir"' EXIT
umask 077
relay_root="$dir/relays"
mkdir -- "$relay_root"
: >"$relay_root/.lock"
# Redirect the standalone entry point into the private fixture. All Docker
# calls below are mocks, and the fixture never uses /opt or the network.
printf '1\n' >"$dir/ip_forward"
sed -e "s@relay_root=/opt/awg-forge-relays@relay_root=$relay_root@" \
  -e "s@/proc/sys/net/ipv4/ip_forward@$dir/ip_forward@" "$repo_dir/install.sh" >"$dir/install.sh"
source "$dir/install.sh"

if command -v gstat >/dev/null; then
  relay_test_stat=gstat
else
  relay_test_stat=stat
fi
stat() {
  local format="$2" value
  value="$(command "$relay_test_stat" "$@")" || return 1
  case "$format" in
    %u:%a|%u:%a:%h) printf '0:%s\n' "${value#*:}" ;;
    *) printf '%s\n' "$value" ;;
  esac
}
sync() { :; }
if command -v gmv >/dev/null; then
  mv() { gmv "$@"; }
fi
uname() { if [[ "$1" == -s ]]; then printf '%s' Linux; else printf '%s' x86_64; fi; }
running_as_root() { :; }
ensure_host_dependencies() { [[ "$1" == relay ]]; }
host_compose_available() { [[ "$1" == relay ]]; }
docker() {
  case "$1 $2" in
    'context inspect') printf '%s\n' unix:///test/docker.sock ;;
    'ps -aq') printf '%s' "${TEST_FOREIGN_PROJECT:-}" ;;
    *) printf 'unexpected docker arguments: %s\n' "$*" >&2; return 1 ;;
  esac
}
timeout() {
  shift
  if [[ "$1 ${2:-}" == 'docker info' ]]; then
    [[ "${TEST_DOCKER_UP:-true}" == true ]]
  else
    "$@"
  fi
}
flock() { :; }
iptables-save() { printf '%s' "${TEST_SAVED_RULES:-}"; }
ss() { :; }
have() { command -v "$1" >/dev/null; }
mkdir -- "$relay_root/.manager" "$relay_root/.manager/owners" "$relay_root/.manager/store"
manager_dir="$relay_root/.manager"
manager_store="$manager_dir/store"
manager_owner="$manager_dir/owners"
manager_compose="$manager_dir/compose.yaml"
manager_install="$manager_dir/install.json"
manager_upgrade="$manager_dir/upgrade.json"
docker_available=true
relay_id=1011121314151617
token=9999999999999999
legacy_id=0102030405060708

# Enforcing blocks bootstrap for both a normal apply and an approved migration
# before shared resources are created or Docker is touched.
(
  manager_dir="$dir/enforcing-manager"
  manager_store="$manager_dir/store"
  manager_owner="$manager_dir/owners"
  manager_compose="$manager_dir/compose.yaml"
  manager_install="$manager_dir/install.json"
  getenforce() { printf '%s\n' Enforcing; }
  docker() { touch "$dir/enforcing-docker"; return 1; }
  relay_check_local_awg_ports() { :; }
  relay_shared_change() { touch "$dir/enforcing-change"; return 1; }
  relay_migrate_one() { touch "$dir/enforcing-change"; return 1; }
  action=apply
  listen_port=30001
  if relay_shared_dispatch 2>"$dir/enforcing-error"; then exit 1; fi
  grep -Fq 'shared relay requires a host with SELinux permissive or disabled' "$dir/enforcing-error"
  migration_to=shared
  migration_apply=false
  relay_ids=("$legacy_id")
  relay_migration_plan_row() {
    jq -cn --arg id "$relay_id" '{id:$id,listen_port:30001,target:"relay.example:51820",backend:"legacy",image:"0.21.5"}'
  }
  plan="$(relay_migrate)"
  migration_hash="$(awk '$1=="PLAN" {print $2}' <<<"$plan")"
  [[ "$migration_hash" =~ ^[a-f0-9]{64}$ ]]
  migration_apply=true
  if relay_migrate 2>"$dir/enforcing-error"; then exit 1; fi
  grep -Fq 'shared relay requires a host with SELinux permissive or disabled' "$dir/enforcing-error"
  [[ ! -e "$manager_dir" && ! -e "$dir/enforcing-docker" && ! -e "$dir/enforcing-change" ]]
  selinux_volume_suffix() { printf ':Z'; }
  [[ "$(relay_runtime_mount)" == '      - ./runtime:/var/lib/awg-forge-relay:Z' ]]
)
printf '%s\n' RELAY_MANAGER_INSTALLER_SELINUX_OK

[[ "$(relay_owner "$relay_id")" == free ]]
TEST_SAVED_RULES="-A PREROUTING --comment awg-forge-relay-$relay_id-dnat"
if relay_legacy_token_free "$relay_id"; then exit 1; fi
TEST_SAVED_RULES=""
relay_record_owner "$token" abc01
[[ "$(relay_owner "$relay_id")" == recovery ]]
relay_guard_create "$relay_id"
relay_guard_create "$token"
[[ "$(relay_owner "$relay_id")" == recovery ]]
jq -cn --arg id "$relay_id" --arg token "$token" '{schema:1,revision:1,entries:{($id):{id:$id,token:$token}},
  tombstones:{},transactions:{}}' >"$manager_store/state.json"
[[ "$(relay_owner "$relay_id")" == shared && "$(relay_owner "$token")" == token ]]
touch "$relay_root/$token/compose.next.yaml/foreign"
[[ "$(relay_owner "$relay_id")" == recovery ]]
rm -- "$relay_root/$token/compose.next.yaml/foreign"
TEST_FOREIGN_PROJECT="$(printf '%064d' 1)"
[[ "$(relay_owner "$relay_id")" == recovery ]]
TEST_FOREIGN_PROJECT=""
mkdir -- "$relay_root/$legacy_id"
printf '%s\n' 'services:' '  relay:' \
  '    command: ["relay","serve","0102030405060708","30001","relay.example","51820","auto","auto"]' \
  >"$relay_root/$legacy_id/compose.yaml"
[[ "$(relay_owner "$legacy_id")" == legacy ]]
relay_shared_dispatch() { printf 'MOCK_SHARED %s %s\n' "$action" "$relay_id"; }
[[ "$(relay_main --id "$relay_id" --listen-port 30001 --target relay.example:51820 --version v0.21.1)" == \
  "MOCK_SHARED apply $relay_id" ]]
if relay_main --id "$legacy_id" --listen-port 30001 --target relay.example:51820 --version v0.22.0 2>"$dir/legacy-error"; then
  exit 1
fi
grep -Fq 'does not support the legacy installer' "$dir/legacy-error"
if relay_main --id "$relay_id" --listen-port 30001 --target relay.example:51820 --version v9.1.1 2>"$dir/version-error"; then
  exit 1
fi
grep -Fq 'unsupported panel version' "$dir/version-error"
TEST_DOCKER_UP=false
result="$(relay_main list)"
grep -Fxq DOCKER_UNAVAILABLE <<<"$result"
grep -Fxq "$legacy_id"$'\tlegacy\t30001\trelay.example:51820\tUNVERIFIED' <<<"$result"
printf '%s\n' 'RELAY_MANAGER_INSTALLER_OWNERSHIP_OK'

(
  TEST_DOCKER_UP=true
  : >"$manager_upgrade"
  relay_upgrade_recover() { touch "$dir/upgrade-recovery"; }
  for op in recover remove upgrade rollback; do
    case "$op" in
      recover|remove) args=("$op" --id "$legacy_id") ;;
      upgrade) args=(upgrade --version v0.22.0) ;;
      rollback) args=(rollback) ;;
    esac
    if relay_main "${args[@]}" 2>"$dir/error"; then exit 1; fi
    grep -Fq 'run relay recover without --id' "$dir/error"
    [[ ! -e "$dir/upgrade-recovery" && -f "$manager_upgrade" ]]
  done
  relay_main recover
  [[ -f "$dir/upgrade-recovery" ]]
  rm -- "$manager_upgrade"
)
printf '%s\n' RELAY_MANAGER_INSTALLER_UPGRADE_SCOPE_OK

(
  TEST_DOCKER_UP=true
  id=1234567890abcdef
  cp -- "$manager_store/state.json" "$dir/original-state"
  path="$relay_root/$id"
  marker="$relay_root/.removed-$id"
  cleanup_fail=""
  interrupted=false
  interrupt_rmdir=false
  rules_fail=false
  fail_after_cleanup=false
  fail_receipt=false
  mv() {
    if [[ "$fail_receipt" == true && "${!#}" == "$marker" ]]; then return 1; fi
    if command -v gmv >/dev/null; then gmv "$@"; else command mv "$@"; fi
  }
  iptables-save() { [[ "$rules_fail" == false ]] && printf '%s' "$TEST_SAVED_RULES"; }
  docker() {
    case "$1 $2" in
      'context inspect') printf '%s\n' unix:///test/docker.sock ;;
      'ps -aq') printf '%s' "$TEST_FOREIGN_PROJECT" ;;
      'image inspect') [[ "$3" == fixture ]] ;;
      *) return 1 ;;
    esac
  }
  relay_compose() { [[ "$2 $3" == 'config --images' ]] && printf '%s\n' fixture; }
  relay_runtime_action() {
    [[ "$2" == remove ]] || return 1
    cat -- "$1" >>"$dir/removal-actions"
    if [[ "$fail_after_cleanup" == true ]]; then rules_fail=true; fi
    [[ "${1##*/}" != "$cleanup_fail" ]]
  }
  rmdir() {
    if [[ "$interrupt_rmdir" == true && "${!#}" == "$path" ]]; then return 1; fi
    command rmdir "$@"
  }
  rm() {
    if [[ "$interrupted" == true && "${!#}" == "$path/compose.next.yaml" ]]; then
      command rm -- "$path/compose.yaml" || return 1
      return 1
    fi
    command rm "$@"
  }
  remove() { relay_main remove --id "$id" >"$dir/result" 2>&1; }
  reject_remove() {
    if remove; then exit 1; fi
    if grep -Fq RELAY_REMOVED "$dir/result"; then exit 1; fi
  }
  confirm_remove() {
    remove
    grep -Fxq "RELAY_REMOVED id=$id cleanup=verified mode=offline" "$dir/result"
    [[ ! -e "$path" && -f "$marker" ]]
  }
  reject_remove
  grep -Fq RELAY_UNKNOWN "$dir/result"
  mkdir -p -- "$path/runtime"
  printf '%s\n' 30001 >"$path/compose.yaml"
  printf '%s\n' 30002 >"$path/compose.next.yaml"
  rules_fail=true
  reject_remove
  [[ ! -e "$dir/removal-actions" && -d "$path/runtime" ]]
  rules_fail=false
  cleanup_fail=compose.yaml
  reject_remove
  [[ -f "$path/compose.yaml" && -f "$path/compose.next.yaml" && ! -e "$marker" ]]
  [[ "$(cat -- "$dir/removal-actions")" == $'30002\n30001' ]]
  cleanup_fail=""
  fail_after_cleanup=true
  reject_remove
  [[ -d "$path/runtime" && -f "$path/compose.yaml" && -f "$path/compose.next.yaml" && ! -e "$marker" ]]
  fail_after_cleanup=false
  fail_receipt=true
  reject_remove
  [[ -d "$path/runtime" && -f "$path/compose.yaml" && -f "$path/compose.next.yaml" && ! -e "$marker" ]]
  fail_receipt=false
  interrupted=true
  reject_remove
  [[ -f "$marker" && ! -e "$path/compose.yaml" && -f "$path/compose.next.yaml" ]]
  interrupted=false
  rules_fail=true
  reject_remove
  [[ -f "$marker" && -f "$path/compose.next.yaml" ]]
  rules_fail=false
  : >"$dir/removal-actions"
  interrupt_rmdir=true
  reject_remove
  [[ -d "$path" && ! -e "$path/compose.next.yaml" && -f "$marker" ]]
  interrupt_rmdir=false
  touch "$path/foreign"
  reject_remove
  [[ -f "$path/foreign" ]]
  rm -- "$path/foreign"
  confirm_remove
  confirm_remove
  [[ ! -s "$dir/removal-actions" ]]
  TEST_DOCKER_UP=false
  reject_remove
  TEST_DOCKER_UP=true
  TEST_FOREIGN_PROJECT="$(printf '%064d' 1)"
  reject_remove
  TEST_FOREIGN_PROJECT=""
  rules_fail=true
  reject_remove
  rules_fail=false
  TEST_SAVED_RULES="--comment awg-forge-relay-$id-dnat"
  reject_remove
  TEST_SAVED_RULES=""
  for phase in PREPARED ROLLED_BACK COMMITTED; do
    jq -cn --arg id "$id" --arg phase "$phase" '
      {schema:1,revision:1,entries:{},tombstones:{},transactions:{tx:{id:$id,phase:$phase}}} |
      if $phase == "COMMITTED" then .transactions.tx.action="migrate-to-legacy" |
        .tombstones[$id]={id:$id} else . end
    ' >"$manager_store/state.json"
    if [[ "$phase" == PREPARED ]]; then reject_remove; else confirm_remove; fi
  done
  # A reused ID must never inherit an old receipt, even if its new apply fails.
  relay_shared_dispatch() { return 1; }
  if relay_main --id "$id" --version v0.21.5 --listen-port 30001 --target relay.example:51820 \
    >"$dir/result" 2>&1; then exit 1; fi
  [[ ! -e "$marker" ]]
  reject_remove
  grep -Fq RELAY_UNKNOWN "$dir/result"
  mkdir -- "$path"
  printf '%s\n' 30003 >"$path/compose.yaml"
  confirm_remove
  relay_id=1234567890abcdee
  relay_record_owner "$id" test
  [[ ! -e "$marker" ]]
  reject_remove
  grep -Fq FOREIGN_OWNER "$dir/result"
  rm -- "$manager_owner/$relay_id.json" "$manager_owner/$id.token"
  mv -- "$dir/original-state" "$manager_store/state.json"
)
printf '%s\n' RELAY_MANAGER_INSTALLER_LEGACY_RECEIPT_OK

# A removed local manifest can only be recovered by its pinned digest. A
# different image ID after the pull must fail before any service mutation.
(
  hash="$(printf '%064d' 7)"
  digest="$RELAY_MANAGER_IMAGE_REPO@sha256:$hash"
  image_id="sha256:$(printf '%064d' 8)"
  metadata="$(jq -cn --arg digest "$digest" --arg image_id "$image_id" '{digest:$digest,image_id:$image_id}')"
  docker() {
    case "$1 $2" in
      'image inspect')
        [[ "${!#}" == "$digest" && -f "$dir/pulled" ]] || return 1
        printf '%s\n' "${TEST_IMAGE_ID:-$image_id}"
        ;;
      'pull --platform')
        [[ "$3" == linux/amd64 && "$4" == "$digest" ]] || return 1
        printf '%s\n' "$4" >>"$dir/pulled"
        ;;
      *) return 1 ;;
    esac
  }
  relay_manager_ensure_image "$metadata"
  relay_manager_ensure_image "$metadata"
  [[ "$(cat -- "$dir/pulled")" == "$digest" ]]
  TEST_IMAGE_ID="sha256:$(printf '%064d' 9)"
  if relay_manager_ensure_image "$metadata"; then exit 1; fi
  if relay_manager_ensure_image "$(jq -c '.digest="ghcr.io/foreign/image@sha256:"+(.digest | split(":")[-1])' <<<"$metadata")"; then exit 1; fi
  [[ "$(cat -- "$dir/pulled")" == "$digest" ]]
)
printf '%s\n' RELAY_MANAGER_INSTALLER_DIGEST_OK

# No bootstrap may happen on a dry run or with a stale, reordered selection.
(
  migration_to=shared
  migration_apply=false
  migration_hash=""
  relay_ids=("$legacy_id" "$relay_id")
  relay_migration_plan_row() {
    jq -cn --arg id "$relay_id" --arg target "$test_target" \
      '{id:$id,listen_port:30001,target:$target,backend:"legacy",image:"0.21.5"}'
  }
  relay_manager_bootstrap() { touch "$dir/started"; return 1; }
  test_target=relay.example:51820
  plan="$(relay_migrate)"
  migration_hash="$(awk '$1=="PLAN" {print $2}' <<<"$plan")"
  [[ "$migration_hash" =~ ^[a-f0-9]{64}$ && ! -e "$dir/started" ]]
  migration_apply=true
  relay_ids=("$relay_id" "$legacy_id")
  if relay_migrate 2>"$dir/stale"; then exit 1; fi
  grep -Fq STALE_PLAN "$dir/stale"
  relay_ids=("$legacy_id" "$relay_id")
  test_target=relay.example:51821
  if relay_migrate 2>"$dir/stale"; then exit 1; fi
  grep -Fq STALE_PLAN "$dir/stale"
  [[ ! -e "$dir/started" ]]
)
printf '%s\n' RELAY_MANAGER_INSTALLER_PLAN_OK

# A complete checkout can exercise the original installers themselves. In a
# shallow checkout, keep the default test independent of release history.
if [[ "${1:-}" == --cached-legacy ]]; then
  (
    for patch in 0 1 2 3 4 5; do
      release="v0.21.$patch"
      git -C "$repo_dir" show "$release:install.sh" |
        sed "s@relay_root=/opt/awg-forge-relays@relay_root=$relay_root@" >"$dir/cached.sh"
      # shellcheck source=/dev/null
      source "$dir/cached.sh"
      uname() { if [[ "$1" == -s ]]; then printf '%s' Linux; else printf '%s' x86_64; fi; }
      running_as_root() { :; }
      ensure_host_dependencies() { [[ "$1" == relay ]]; }
      host_compose_available() { [[ "$1" == relay ]]; }
      have() { :; }
      docker() {
        if [[ "$1 $2" == 'context inspect' ]]; then
          printf '%s\n' unix:///test/docker.sock
        else
          printf '%s\n' "$*" >>"$dir/unexpected-docker"
          return 1
        fi
      }
      for id in "$relay_id" "$token"; do
        for operation in apply status diagnose remove; do
          if [[ "$operation" == diagnose && "$patch" -lt 2 ]]; then continue; fi
          args=("$operation" --id "$id")
          if [[ "$operation" == apply ]]; then
            args=(--id "$id" --version "$release" --listen-port 30001 --target relay.example:51820)
          fi
          if relay_main "${args[@]}" >"$dir/log" 2>&1; then exit 1; fi
          grep -Fq 'unexpected relay installation files' "$dir/log"
          [[ ! -e "$dir/unexpected-docker" ]]
        done
      done
      printf 'RELAY_MANAGER_CACHED_GUARDS_OK %s\n' "$release"
    done
  )
fi

# Simulate a process crash after the persisted PREPARED transaction and an
# old cached installer winning either unguarded ID. Recovery must preserve
# the newly installed legacy artifacts and avoid taking over either path.
(
  TEST_DOCKER_UP=true
  relay_id=1111111111111111
  token=2222222222222222
  relay_dir="$relay_root/$relay_id"
  manager_mode=online
  relay_manager_mode() { :; }
  jq -cn --arg id "$relay_id" --arg token "$token" '
    {schema:1,revision:2,entries:{},tombstones:{},
      transactions:{crash:{tx:"crash",id:$id,action:"apply",phase:"PREPARED",revision:2,next:{id:$id,token:$token}}}}
  ' >"$manager_store/state.json"
  mkdir -- "$relay_root/$token"
  printf '%s\n' competing >"$relay_root/$token/compose.yaml"
  if relay_recover_host_id; then exit 1; fi
  [[ ! -e "$relay_dir" && ! -e "$relay_root/$token/compose.next.yaml" ]]
  [[ "$(cat -- "$relay_root/$token/compose.yaml")" == competing ]]
  mkdir -- "$relay_dir"
  printf '%s\n' competing >"$relay_dir/compose.yaml"
  if relay_main remove --id "$relay_id" 2>"$dir/crash"; then exit 1; fi
  grep -Fq RECOVERY_REQUIRED "$dir/crash"
  if relay_main recover --id "$relay_id" 2>"$dir/crash"; then exit 1; fi
  grep -Fq RECOVERY_REQUIRED "$dir/crash"
  [[ "$(cat -- "$relay_dir/compose.yaml")" == competing && ! -e "$relay_dir/compose.next.yaml" ]]
)
printf '%s\n' RELAY_MANAGER_INSTALLER_CRASH_OWNERSHIP_OK

(
  digest="$RELAY_MANAGER_IMAGE_REPO@sha256:$(printf '%064d' 1)"
  fixture_manifest="$(jq -cn --arg image "$digest" '{schema:1,version:"v0.22.0",image:$image}')"
  curl() {
    [[ "${!#}" == https://github.com/astronaut808/awg-forge/releases/download/v0.22.0/relay-manager-linux-amd64.json ]] || return 1
    printf '%s\n' "$fixture_manifest"
    printf '%s\n' '200:1'
  }
  [[ "$(relay_manager_manifest v0.22.0)" == "$digest" ]]
  for invalid in '.version="v0.21.5"' '.schema=2' '.image="ghcr.io/astronaut808/awg-forge:0.22.0"' \
    '.image="ghcr.io/other/repo@sha256:"+(.image|split(":")[-1])'; do
    original="$fixture_manifest"
    fixture_manifest="$(jq -c "$invalid" <<<"$original")"
    if relay_manager_manifest v0.22.0; then exit 1; fi
    fixture_manifest="$original"
  done
  fixture_manifest="$fixture_manifest"$'\n'"$fixture_manifest"
  if relay_manager_manifest v0.22.0; then exit 1; fi
)
printf '%s\n' RELAY_MANAGER_INSTALLER_MANIFEST_OK

# Test the panel command against an empty host. Only a direct, completed
# GitHub 404 can select the legacy lifecycle, and only for v0.21.2–5.
(
  first="$dir/first"
  sed -n -e "s@relay_root=$relay_root@relay_root=$first@" -e '/^relay_main() (/,/^)/p' \
    -e '/^relay_shared_dispatch() {/,/^}/p' \
    "$dir/install.sh" >"$dir/first.sh"
  # shellcheck source=/dev/null
  source "$dir/first.sh"
  TEST_DOCKER_UP=true
  INSTALL_DIR_DEFAULT="$dir/awg"
  mkdir -p -- "$INSTALL_DIR_DEFAULT/data"
  state="$INSTALL_DIR_DEFAULT/data/state.json"
  printf '%s\n' '{"tunnels":[]}' >"$state"
  selinux_volume_suffix() { :; }
  curl() {
    [[ "$1" == -q && "$*" == *'--write-out \n%{http_code}:%{num_redirects}'* ]] || return 1
    [[ "${!#}" == https://github.com/astronaut808/awg-forge/releases/download/v0.22.0/relay-manager-linux-amd64.json ]] || return 1
    touch "$dir/manifest-request"
    printf '%s\n' "$body" "$http"
    return "$curl_status"
  }
  relay_compose() {
    grep -Fxq "    image: $RELAY_IMAGE_REPO:${version#v}" "$1" || return 1
    printf '%s\n' "$2" >>"$dir/legacy-actions"
    [[ "$2" != "$fail_step" ]]
  }
  relay_validate() {
    [[ "$1" == "$RELAY_IMAGE_REPO:${version#v}" ]] || return 1
    printf '%s\n' validate >>"$dir/legacy-actions"
    if [[ "$leave_runtime" == true ]]; then touch "$relay_dir/runtime/foreign"; fi
    [[ "$fail_step" != validate ]]
  }
  relay_runtime_action() {
    [[ "$2" == remove && -f "$1" ]] || return 1
    printf '%s\n' remove >>"$dir/legacy-actions"
    [[ "$cleanup_ok" == true ]]
  }
  fail_step=""
  cleanup_ok=true
  leave_runtime=false
  apply_panel() {
    relay_main --id "$1" --version "$2" --listen-port 30001 --target relay.example:51820
  }
  reject_panel() {
    if apply_panel "$relay_id" "$1" >"$dir/result" 2>&1; then exit 1; fi
    [[ ! -e "$first/$relay_id" && ! -e "$dir/legacy-actions" ]]
  }
  body='Not Found'
  http=404:0
  curl_status=0
  for release in v0.21.0 v0.21.1 v0.22.0; do reject_panel "$release"; done
  for http in 403:0 404:1 429:0 500:0 200:1; do reject_panel v0.21.5; done
  http=404:0
  curl_status=28
  reject_panel v0.21.5
  curl_status=0
  http=200:1
  body='{"schema":1,"version":"v0.22.0","image":"ghcr.io/foreign/image@sha256:0123456789abcdef"}'
  reject_panel v0.21.5
  body="$(jq -cn --arg image "$RELAY_MANAGER_IMAGE_REPO@sha256:$(printf '%064d' 1)" \
    '{schema:1,version:"v0.22.0",image:$image}')"
  reject_panel v0.21.5
  grep -Fq 'official relay manager image' "$dir/result"
  body='Not Found'
  http=404:0
  printf '%s\n' '{"tunnels":[{"listen_port":30001}]}' >"$state"
  reject_panel v0.21.5
  grep -Fq 'configured on the local AWG Forge server' "$dir/result"
  printf '%s\n' '{"tunnels":[]}' >"$state"
  TEST_SAVED_RULES="-A PREROUTING --comment awg-forge-relay-$relay_id-dnat"
  reject_panel v0.21.5
  TEST_SAVED_RULES=""
  mkdir -p -- "$first/.manager/store"
  printf '%s\n' '{"schema":1,"revision":1,"entries":{},"tombstones":{},"transactions":{"pending":{"id":"1011121314151617","phase":"PREPARED"}}}' \
    >"$first/.manager/store/state.json"
  reject_panel v0.21.5
  rm -- "$first/.manager/store/state.json"
  reject_panel v0.21.5
  rmdir -- "$first/.manager/store" "$first/.manager"
  for patch in 2 3 4 5; do
    id="$(printf '%016d' "$patch")"
    case "$patch" in
      2) fail_step=pull ;;
      3) fail_step=validate ;;
      4) fail_step=up ;;
      5) fail_step="" ;;
    esac
    if [[ -n "$fail_step" ]]; then
      if apply_panel "$id" "v0.21.$patch" >"$dir/result" 2>&1; then exit 1; fi
      grep -Fxq "$fail_step" "$dir/legacy-actions"
      if [[ "$fail_step" == up ]]; then grep -Fxq remove "$dir/legacy-actions"; fi
      [[ ! -e "$first/$id" ]]
      rm -- "$dir/legacy-actions"
      fail_step=""
    fi
    apply_panel "$id" "v0.21.$patch" >"$dir/result" 2>&1
    grep -Fq 'HTTP 404' "$dir/result"
    [[ "$(cat -- "$dir/legacy-actions")" == $'pull\nvalidate\nup' ]]
    [[ -f "$first/$id/compose.yaml" && ! -e "$first/.manager" ]]
    rm -- "$dir/legacy-actions"
  done
  # A failed update must preserve an existing installation, even with an
  # empty runtime. A failed cleanup must preserve the pending candidate.
  fail_step=pull
  if apply_panel "$id" v0.21.5 >"$dir/result" 2>&1; then exit 1; fi
  [[ -f "$first/$id/compose.yaml" && -d "$first/$id/runtime" ]]
  rm -- "$dir/legacy-actions"
  fail_step=up
  cleanup_ok=false
  pending=0000000000000006
  if apply_panel "$pending" v0.21.5 >"$dir/result" 2>&1; then exit 1; fi
  [[ -f "$first/$pending/compose.next.yaml" && -d "$first/$pending/runtime" ]]
  rm -- "$dir/legacy-actions"
  fail_step=validate
  leave_runtime=true
  nonempty=0000000000000007
  if apply_panel "$nonempty" v0.21.5 >"$dir/result" 2>&1; then exit 1; fi
  [[ -f "$first/$nonempty/runtime/foreign" && ! -e "$first/$nonempty/compose.next.yaml" ]]
  rm -- "$dir/legacy-actions"
  fail_step=""
  cleanup_ok=true
  # Migration has a separate, explicit plan and cannot select a legacy install.
  relay_migration_plan_row() {
    jq -cn --arg id "$relay_id" '{id:$id,listen_port:30001,target:"relay.example:51820",backend:"legacy",image:"0.21.5"}'
  }
  relay_migrate_one() { touch "$dir/migration"; }
  plan="$(relay_main migrate --id "$id")"
  migration_hash="$(awk '$1=="PLAN" {print $2}' <<<"$plan")"
  if relay_main migrate --id "$id" --apply --plan "$migration_hash" >"$dir/result" 2>&1; then exit 1; fi
  grep -Fq 'HTTP 404' "$dir/result"
  [[ ! -e "$dir/migration" && ! -e "$dir/legacy-actions" && -f "$first/$id/compose.yaml" ]]

  # A shared ID must keep its pinned installation even if the manager fails.
  cp -R -- "$relay_root/.manager" "$relay_root/$relay_id" "$relay_root/$token" "$first/"
  jq -cn --arg id "$relay_id" --arg token "$token" '{schema:1,revision:1,entries:{($id):{id:$id,token:$token}},
    tombstones:{},transactions:{}}' >"$first/.manager/store/state.json"
  jq -cn --arg version "$RELAY_MANAGER_VERSION" \
    --arg digest "$RELAY_MANAGER_IMAGE_REPO@sha256:$(printf '%064d' 1)" \
    --arg image_id "sha256:$(printf '%064d' 2)" --arg identity "$(printf '%032d' 3)" \
    '{version:$version,digest:$digest,image_id:$image_id,identity:$identity}' >"$first/.manager/install.json"
  relay_manager_start() { touch "$dir/start-request"; return 2; }
  rm -- "$dir/manifest-request"
  if apply_panel "$relay_id" v0.21.5 >"$dir/result" 2>&1; then exit 1; fi
  [[ -e "$dir/start-request" && ! -e "$dir/manifest-request" && ! -e "$dir/legacy-actions" ]]
  relay_guard_valid "$first/$relay_id"
)
printf '%s\n' RELAY_MANAGER_INSTALLER_FIRST_ID_OK

(
  TEST_DOCKER_UP=true
  action=recover
  relay_manager_mode() { :; }
  for n in 1 2; do
    relay_id="$(printf '%016d' "$n")"
    token="$(printf '%016d' "$((n+20))")"
    relay_dir="$relay_root/$relay_id"
    jq -cn --arg id "$relay_id" --arg token "$token" '
      {schema:1,revision:7,entries:{},tombstones:{},
        transactions:{crash:{tx:"crash",id:$id,action:"apply",phase:"PREPARED",revision:7,next:{id:$id,token:$token}}}}
    ' >"$manager_store/state.json"
    relay_record_owner "$token" crash
    if [[ "$n" == 1 ]]; then rm -- "$manager_owner/$token.token"; fi
    relay_recover_host_id
    relay_guard_valid "$relay_dir" && relay_guard_valid "$relay_root/$token"
    [[ "$(relay_owner "$relay_id")" == shared ]]
  done
)
printf '%s\n' RELAY_MANAGER_INSTALLER_PARTIAL_MARKERS_OK

(
  listen_port=30003
  destination=relay.example:51820
  jq -cn --arg id "$relay_id" --arg token "$token" '
    {schema:1,revision:730,entries:{($id):{id:$id,listen_port:30003,target:"relay.example:51820",token:$token}},
     tombstones:{},transactions:([range(240)|{key:(tostring),value:{phase:"COMMITTED",padding:("x"*1024)}}]|from_entries)}
  ' >"$manager_store/state.json"
  [[ "$(wc -c <"$manager_store/state.json")" -gt 200000 ]]
  relay_manager_call() {
    jq -e '.op == "prepare" and .expected_revision == 730' <<<"$1" >/dev/null || return 1
    printf '%s\n' '{"committed":true}'
  }
  relay_shared_change apply
  result="$(relay_main list)"
  grep -Fxq "$relay_id"$'\tshared\t30003\trelay.example:51820\tUNVERIFIED' <<<"$result"
)
printf '%s\n' RELAY_MANAGER_INSTALLER_LARGE_JOURNAL_OK

(
  # Exercise the real status path with a successful transport and a failing
  # directional health result. Diagnostics can still print the reason.
  source "$dir/install.sh"
  TEST_DOCKER_UP=true
  action=status
  relay_manager_mode() { manager_mode=online; }
  relay_manager_call() {
    jq -cn --arg status "$test_status" '{code:"OK",entry:{status:$status}}'
  }
  for test_status in ERROR RECOVERY_REQUIRED REMOVED; do
    if relay_shared_dispatch >"$dir/status"; then exit 1; fi
    grep -Fq "$test_status" "$dir/status"
  done
  test_status=ACTIVE
  relay_shared_dispatch >"$dir/status"
  grep -Fq ACTIVE "$dir/status"
)
printf '%s\n' RELAY_MANAGER_INSTALLER_STATUS_OK

(
  # A failed or ambiguous lookup is not evidence that a Compose project is absent.
  TEST_FOREIGN_PROJECT=""
  relay_project_absent awg-forge-relay-fixture
  TEST_FOREIGN_PROJECT="$(printf '%064d\n%064d' 1 2)"
  if relay_project_absent awg-forge-relay-fixture 2>"$dir/ambiguous"; then exit 1; fi
  grep -Fq 'ambiguous Docker project' "$dir/ambiguous"
  timeout() { return 124; }
  if relay_project_absent awg-forge-relay-fixture; then exit 1; fi
)
printf '%s\n' RELAY_MANAGER_INSTALLER_DOCKER_PROOF_OK

(
  relay_dir="$relay_root/$legacy_id"
  relay_id="$legacy_id"
  mkdir -m 700 -- "$relay_dir/runtime"
  backup='{"mapping":{"local_ip":"192.0.2.1","listen_port":30100,"target_ip":"192.0.2.2","target_port":51820},"image_id":"image","config_hash":"hash"}'
  printf '%s\n' '192.0.2.1 30100 192.0.2.2 51820' >"$relay_dir/runtime/mapping"
  relay_project_id() { printf '%064d' 1; }
  relay_legacy_inspect() {
    jq -cn --argjson paused "$paused" '{Id:"container",State:{Running:true,Paused:$paused,Pid:2,StartedAt:"time"},
      HostConfig:{RestartPolicy:{Name:"unless-stopped"}}}'
  }
  relay_legacy_freeze() { printf '%s\n' '192.0.2.1 30100 192.0.2.3 51820' >"$relay_dir/runtime/mapping"; }
  relay_legacy_unpause() { touch "$dir/resumed"; }
  relay_legacy_kill_frozen() { touch "$dir/killed"; }
  paused=false
  if relay_reverse_fence "$backup"; then exit 1; fi
  [[ -f "$dir/resumed" && ! -e "$dir/killed" ]]
  rm -- "$dir/resumed"
  paused=true
  if relay_reverse_fence "$backup"; then exit 1; fi
  [[ -f "$dir/resumed" && ! -e "$dir/killed" ]]
)
printf '%s\n' RELAY_MANAGER_INSTALLER_REVERSE_DRIFT_OK

(
  # A commit can reach disk between the lost RPC reply and writer shutdown.
  # Recover against the final disk state, preserving any later CRUD.
  old='{"digest":"old"}'
  candidate='{"digest":"candidate"}'
  TEST_FOREIGN_PROJECT="$(printf '%064d' 1)"
  relay_manager_installation() { printf '%s' "$candidate"; }
  relay_manager_shutdown() {
    [[ "$1" == "$TEST_FOREIGN_PROJECT" ]] || return 1
    if [[ "$commit_during_stop" == true ]]; then
      jq -c '.upgrade.phase="COMMITTED" | .image="candidate" | .entries.later={id:"later"}' \
        "$manager_store/state.json" >"$dir/committed"
      mv -- "$dir/committed" "$manager_store/state.json"
    fi
  }
  relay_upgrade_request() { printf '%s\n' "$1" >>"$dir/upgrade-actions"; }
  relay_upgrade_install() { printf '%s %s\n' "$1" "$2" >>"$dir/upgrade-actions"; }
  for commit_during_stop in false true; do
    jq -cn --argjson old "$old" --argjson candidate "$candidate" \
      '{tx:"upgrade",old:$old,candidate:$candidate}' >"$manager_upgrade"
    printf '%s\n' '{"schema":1,"revision":3,"image":"old","upgrade":{"tx":"upgrade","phase":"PREPARED"},"entries":{},"tombstones":{},"transactions":{}}' \
      >"$manager_store/state.json"
    : >"$dir/upgrade-actions"
    relay_upgrade_recover
    [[ ! -e "$manager_upgrade" ]]
    if [[ "$commit_during_stop" == true ]]; then
      [[ "$(cat "$dir/upgrade-actions")" == "$candidate true" ]]
      jq -e '.entries.later.id == "later"' "$manager_store/state.json" >/dev/null
    else
      [[ "$(cat "$dir/upgrade-actions")" == $'upgrade-abort\n'"$old false" ]]
    fi
  done
)
printf '%s\n' RELAY_MANAGER_INSTALLER_UPGRADE_RECOVERY_OK
