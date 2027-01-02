#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$repo_root/install.sh"

test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT

unset DOCKER_HOST DOCKER_CONTEXT
require_tty() { :; }
upgrade_main() { AWG_FORGE_HOME="$CURRENT_CASE" main upgrade; }
have() { [[ "$1" == docker || "$1" == flock ]]; }
missing_host_packages() { :; }
uname() { printf 'Linux'; }
timeout() { shift 3; "$@"; }
stat() {
  [[ "$*" == "-c %d:%i -- data" && -n "$fixture_host_data_identity" ]] || return 1
  printf '%s\n' "$fixture_host_data_identity"
}
sleep() { SECONDS=$((SECONDS + 2)); }

if ! command -v flock >/dev/null; then
  # Match Linux flock semantics on the inherited directory descriptor in macOS tests.
  flock() {
    python3 -c 'import fcntl, sys; fcntl.flock(int(sys.argv[1]), fcntl.LOCK_EX | fcntl.LOCK_NB)' "$2" 2>/dev/null
  }
fi

findmnt() {
  jq -n --arg target "${host_mount:-/}" '{filesystems: [{target: $target}]}'
}

confirm() {
  printf '%s\n' "$1" >>"$DOCKER_LOG"
  [[ "$confirm_answer" == "y" ]]
}

cp() {
  if [[ "$copy_failure" == backup && "${2:-}" == "$DATA_DIR" && "${3:-}" == upgrade-backup-* ]] ||
     [[ "$copy_failure" == restore && "${2:-}" == upgrade-backup-*/"$DATA_DIR" && "${3:-}" == .upgrade-restore.* ]]; then
    return 1
  fi
  command cp "$@"
}

fixture_env() {
  jq -n --arg mode "$(env_value DATABASE_MODE)" --arg password "$(env_value PASSWORD)" \
    --arg config "$1" --arg db "$2" --arg apply "${3:-$fixture_apply}" \
    '{DATABASE_MODE:$mode,PASSWORD:$password,CONFIG_DIR:$config,DATABASE_PATH:$db,APPLY_CONFIG:$apply}'
}

curl() {
  printf 'probe %s\n' "${*: -1}" >>"$DOCKER_LOG"
  printf 'probe-options %s\n' "$*" >>"$DOCKER_LOG"
  if [[ ( "$runtime_result" == timeout || "$runtime_result" == warp-retained-apply-disabled ||
          "$runtime_result" == warp-postup-* ) &&
        "$(<.fixture-image)" == "$NEW_IMAGE" ]]; then
    printf 503
  else
    printf 401
  fi
}

fixture_warp_policy() {
  local kind="$1" phase="$2"
  if [[ "$runtime_result" != warp-postup-* ]]; then
    printf '[]\n'
    return
  fi
  case "$kind $phase" in
    'rule before') printf '[{"priority":32760,"src":"10.12.0.0","srclen":24,"table":"51821","protocol":"242"}]\n' ;;
    'rule during') printf '[{"priority":32760,"src":"10.12.0.0","srclen":24,"table":"51821","protocol":"242"},{"priority":32759,"src":"10.8.0.0","srclen":24,"table":"51821","protocol":"242"},{"priority":32758,"src":"10.8.0.0","srclen":24,"table":"200"}]\n' ;;
    'route before') printf '[{"dst":"10.12.0.0/24","dev":"awg2","table":"51821","protocol":"242"}]\n' ;;
    'route during') printf '[{"dst":"10.12.0.0/24","dev":"awg2","table":"51821","protocol":"242"},{"dst":"10.8.0.0/24","dev":"awg0","table":"51821","protocol":"242"}]\n' ;;
    *) return 1 ;;
  esac
}

docker() {
  printf '%s\n' "$*" >>"$DOCKER_LOG"
  local override="" phase image
  if [[ "$1" == compose && "${2:-}" == -f && "${3:-}" != - ]]; then
    override="$5"
    shift 5
    set -- compose "$@"
  fi
  case "$1 ${2:-} ${3:-}" in
    "compose version "|"info  ") return 0 ;;
    "compose -f -")
      local input
      input="$(cat)"
      [[ "$compose_no_interpolate" == true ]] || return 1
      if [[ "$input" == *x-awg-source:* ]]; then
        jq -n --arg shape "$compose_env_file_shape" \
          '{ "x-awg-source": ({services: {"awg-forge": {env_file: "${AWG_ENV_FILE:-.env}"}}} +
            if $shape == "legacy-included" then {include:["another.yml"]} else {} end) }'
      elif [[ "$input" == *AWG_FORGE_ENV_FILE_CHECK* ]]; then
        jq -n --arg path "$compose_interpolated_path" \
          '{services:{"awg-forge":{environment:{AWG_FORGE_ENV_FILE_CHECK:$path}}}}'
      elif [[ "$5" == --format ]]; then
        if [[ "$compose_env_file_shape" == resolved-yaml ]]; then
          printf 'services:\n  awg-forge:\n    image: scratch\n'
        else
          printf '{"services":{"awg-forge":{"image":"scratch"}}}\n'
        fi
      elif [[ "$compose_env_file_shape" == missing-metadata ]]; then
        printf '{"services":{"awg-forge":{}}}\n'
      else
        printf '{"services":{"awg-forge":{"env_file":[{"path":"/dev/null"}]}}}\n'
      fi
      ;;
    "context inspect --format") printf 'unix:///var/run/docker.sock\n' ;;
    "inspect --format {{.Id}}") printf 'fixture-container\n' ;;
    "inspect --format {{index .Config.Labels"*)
      if [[ "$3" == *'"com.docker.compose.project"'* ]]; then
        printf '%s\n' "$fixture_project"
        return
      fi
      printf '%s/docker-compose.yml' "$fixture_path"
      case "$compose_override" in
        custom) printf ',%s/docker-compose.override.yml' "$fixture_path" ;;
        rollback) printf ',%s/.awg-forge-rollback.Ab12Cd' "$fixture_path" ;;
        upgrade) printf ',%s/.awg-forge-upgrade.Ab12Cd' "$fixture_path" ;;
      esac
      printf '\n'
      ;;
    "inspect --format {{json .Mounts}}")
      jq -n --arg path "$fixture_path/data" --arg extra "$existing_mount" '
        [{Type:"bind",Source:$path,Destination:"/etc/awg-forge",RW:true}] +
        (if $extra == "" then [] else [{Type:"volume",Destination:$extra,RW:true}] end)'
      ;;
    "inspect --format {{.HostConfig.NetworkMode}}:{{len .HostConfig.Tmpfs}}") printf 'host:0\n' ;;
    "inspect fixture-container --format"|"inspect awg-forge --format")
      local actual_apply="$fixture_apply"
      if [[ "$(<.fixture-image)" == "$NEW_IMAGE" ]]; then
        if [[ "$2" == awg-forge && "$fixture_replacement_env_unknown" == true ]]; then
          return 124
        fi
        actual_apply="${fixture_replacement_apply:-$fixture_apply}"
      fi
      fixture_env "$existing_config" "" "$actual_apply" | jq '[to_entries[] | .key + "=" + .value]'
      ;;
    "image inspect --format")
      case "$4" in
        '{{.Id}}') printf '%s\n' "$NEW_IMAGE" ;;
        '{{json .Config.Volumes}}') printf '{"/etc/awg-forge":{}}\n' ;;
      esac
      ;;
    "image inspect sha256:"*)
      jq -cn --arg apply "$fixture_image_apply" 'if $apply == "" then [] else ["APPLY_CONFIG=" + $apply] end'
      ;;
    "compose ps -aq")
      [[ "${COMPOSE_PROJECT_NAME:-}" == "$fixture_project" ]] || return 1
      printf '%s\n' "$compose_container"
      ;;
    "inspect --format {{.Image}}") printf '%s\n' "$(<.fixture-image)" ;;
    "inspect --format {{.State.Running}}")
      [[ "$stop_inspect_failure" != true ]] || return 1
      printf 'false\n'
      ;;
    "inspect --format {{.Image}} {{.State.Status}} {{.RestartCount}} {{.State.StartedAt}}")
      image=$(<.fixture-image)
      phase=running
      if [[ "$image" == "$NEW_IMAGE" ]]; then
        if [[ "$runtime_result" == fail ]]; then
          phase=exited
        elif [[ "$runtime_result" == late ]] && grep -Fq 'probe ' "$DOCKER_LOG"; then
          phase=exited
        fi
      fi
      printf '%s %s 0 fixture-timestamp\n' "$image" "$phase"
      ;;
    "compose config --no-env-resolution"|"compose config --no-interpolate"|"compose config --format")
      local data_path image_ref=ghcr.io/astronaut808/awg-forge:latest target_apply="$fixture_apply" apply_model=explicit
      [[ -z "$override" ]] || image_ref="$(awk '/image:/{print $2}' "$override")"
      [[ -z "$override" ]] || target_apply="${fixture_replacement_apply:-$fixture_apply}"
      [[ -z "$override" ]] || apply_model="$fixture_target_apply_model"
      if [[ -n "$override" && "$runtime_result" == warp-postup-disabled-config-changed && "$(<.fixture-image)" == "$NEW_IMAGE" ]]; then
        target_apply=true
      fi
      data_path="$(pwd -P)/data"
      [[ "$target_layout" != wrong ]] || data_path="$(pwd -P)/other"
      fixture_env "$target_config" "$target_db" "$target_apply" | jq --argjson devices "$target_devices" --arg dir "$PWD" --arg data "$data_path" --arg extra "$target_mount" --arg option "$3" --arg image "$image_ref" --arg shape "$compose_env_file_shape" --arg apply_model "$apply_model" '
        ($dir + "/.env") as $env |
        {services: {"awg-forge": ({
          devices: $devices, image: $image, container_name: "awg-forge", network_mode: "host",
          volumes: ([{type:"bind",source:$data,target:"/etc/awg-forge"}] +
            if $extra == "" then [] else [{type:"volume",target:$extra}] end)
        } + (if $option == "--no-interpolate" then
          {env_file: (if $shape == "string" then [$env]
            elif $shape == "wrong" then [$env + ".override"]
            elif ($shape | IN("interpolated", "legacy-interpolated", "legacy-included")) then ["${AWG_ENV_FILE:-.env}"]
            else [{path:$env}] end)} +
          (if $shape == "env-list" then {environment:["LOG_LEVEL=info"]}
            elif $shape == "db-override-list" then {environment:["DATABASE_MODE=off"]}
            else {} end)
          elif $option == "--no-env-resolution" and $shape == "interpolated" then {env_file:[{path:$env}]}
          elif $option == "--no-env-resolution" and $shape == "wrong-resolved" then {env_file:[$env + ".override"]}
          elif $option == "--no-env-resolution" and $shape == "db-dependent" then
            {env_file: [if .DATABASE_MODE == "sqlite" then $env + ".override" else $env end]}
          else {environment: (if $apply_model == "inherit" then del(.APPLY_CONFIG)
            elif $apply_model == "unset" then .APPLY_CONFIG = null else . end)} end))}}'
      ;;
    "compose pull awg-forge")
      printf 'pulled-image %s\n' "$(awk '/image:/{print $2}' "$override")" >>"$DOCKER_LOG"
      [[ "$pull_result" != fail ]] || return 1
      if [[ "$wait_in_pull" == true ]]; then
        touch .fixture-pulling
        for _ in {1..250}; do
          [[ ! -e .fixture-continue ]] || return 0
          command sleep 0.02
        done
        return 1
      fi
      ;;
    "compose stop awg-forge")
      if [[ "$rollback_stop_failure" == true && "$(<.fixture-image)" == "$NEW_IMAGE" ]]; then
        return 1
      fi
      ;;
    "compose start awg-forge") return 0 ;;
    "compose run --rm")
      if [[ "$*" == *'--entrypoint ip awg-forge'* ]]; then
        [[ "$(awk '/image:/{print $2}' "$override")" == "$OLD_IMAGE" ]] || return 1
        case "$*" in
          *'-4 -j -N rule show table 51821 protocol 242') fixture_warp_policy rule during ;;
          *'-4 -j -N route show table all proto 242') fixture_warp_policy route during ;;
          *'-4 -batch -')
            cat >.fixture-warp-policy-removed
            [[ "$runtime_result" != warp-postup-cleanup-failed ]]
            ;;
          *) return 1 ;;
        esac
        return
      fi
      if [[ "$*" == *'--entrypoint /bin/sh'* ]]; then
        [[ "$(awk '/image:/{print $2}' "$override")" == "$OLD_IMAGE" ]] || return 1
        if [[ "$runtime_result" == warp-preflight-failed || "$runtime_result" == warp-retained-foreign ||
              "$runtime_result" == warp-retained-apply-disabled ]]; then
          while [[ "$1" != awg-forge ]]; do shift; done
          shift
          PATH="$CURRENT_CASE/retained-bin:$PATH" RETAINED_WARP_KEY="$retained_warp_key" APPLY_CONFIG="$fixture_apply" /bin/sh "$@"
          return
        fi
        cat >/dev/null
        return 0
      fi
      [[ "$(awk '/image:/{print $2}' "$override")" == "$NEW_IMAGE" ]] || return 1
      if [[ "$migration_result" == "fail" ]]; then
        printf 'modified during migration\n' >"$DATA_DIR/sentinel"
        return 1
      fi
      touch "$DATA_DIR/awg-forge.db"
      printf 'migrated\n' >>"$DATA_DIR/migration.log"
      printf 'OK   database: sqlite\nOK   schema: 4\n'
      ;;
    "compose up -d")
      image="$(awk '/image:/{print $2}' "$override")"
      printf '%s\n' "$image" >.fixture-image
      if [[ "$image" == "$NEW_IMAGE" ]]; then
        printf 'replacement wrote data\n' >"$DATA_DIR/sentinel"
        if [[ "$runtime_result" == warp-start-failed || "$runtime_result" == warp-preflight-failed ||
              "$runtime_result" == warp-retained-foreign || "$runtime_result" == warp-retained-apply-disabled ]]; then
          printf '{"tunnels":[{"enabled":true,"egress_mode":"warp"}],"warp":{"last_apply_error":"start WARP runtime: unavailable"}}\n' >"$DATA_DIR/state.json"
        fi
      elif [[ ( "$runtime_result" == warp-preflight-failed || "$runtime_result" == warp-retained-foreign ||
                "$runtime_result" == warp-retained-apply-disabled ) &&
               ! -e .fixture-kernel-retired ]]; then
        printf '{"tunnels":[{"enabled":true,"egress_mode":"warp"}],"warp":{"last_apply_error":"missing warp0.conf for retained kernel interface"}}\n' >"$DATA_DIR/state.json"
      fi
      ;;
    "exec awg-forge awg-forge")
      if [[ "${4:-}" == "doctor" ]]; then
        if [[ "$doctor_result" == "fail" ]]; then
          printf 'FAIL runtime: unavailable\n'
        else
          printf 'OK   runtime: healthy\n'
        fi
        return 0
      fi
      return 1
      ;;
    "exec fixture-container stat")
      [[ "${4:-} ${5:-} ${6:-} ${7:-}" == "-c %d:%i -- /etc/awg-forge" &&
         -n "$fixture_mounted_data_identity" ]] || return 1
      printf '%s\n' "$fixture_mounted_data_identity"
      ;;
    "exec fixture-container awg-forge")
      [[ "${4:-} ${5:-}" == "db status" ]] || return 1
      printf 'OK   database: %s\nOK   schema: %s\n' "$fixture_database_status" "$fixture_schema"
      ;;
    "exec fixture-container ip")
      case "${*:4}" in
        '-4 -j -N rule show table 51821 protocol 242')
          [[ "$warp_policy_baseline_unknown" == false ]] || return 124
          fixture_warp_policy rule before
          return
          ;;
        '-4 -j -N route show table all proto 242') fixture_warp_policy route before; return ;;
        '-j link show') ;;
        *) return 1 ;;
      esac
      if [[ "$warp_baseline_unknown" == true ]] && ! grep -Fxq 'compose start awg-forge' "$DOCKER_LOG"; then
        return 124
      fi
      if { [[ "$runtime_result" == warp-link-down && "$(<.fixture-image)" == "$NEW_IMAGE" ]]; } ||
         { [[ "$runtime_result" == warp-rollback-link-down ]] && grep -Fxq 'compose start awg-forge' "$DOCKER_LOG"; }; then
        printf '[{"ifname":"warp0","flags":["LOWER_UP"]}]\n'
      else
        printf '[{"ifname":"warp0","flags":["UP","LOWER_UP"]}]\n'
      fi
      ;;
    *)
      printf 'unexpected docker invocation: %s\n' "$*" >&2
      return 1
      ;;
  esac
}

setup_case() {
  local name="$1"
  CURRENT_CASE="$test_dir/$name"
  mkdir -p "$CURRENT_CASE/data"
  cd "$CURRENT_CASE"
  ENV_FILE=.env
  COMPOSE_FILE=docker-compose.yml
  DATA_DIR=data
  APP_NAME=awg-forge
  UPGRADE_IMAGE=""
  DOCKER_LOG="$CURRENT_CASE/docker.log"
  : >"$DOCKER_LOG"
  cat >"$COMPOSE_FILE" <<'EOF'
services:
  awg-forge:
    image: ghcr.io/astronaut808/awg-forge:latest
    env_file: .env
    volumes:
      - ./data:/etc/awg-forge
EOF
  cat >"$ENV_FILE" <<'EOF'
WEBUI_HOST=127.0.0.1
WEBUI_PORT=51821
PASSWORD=password
SESSION_SECRET=secret
EXTERNAL_INTERFACE=eth0
DATABASE_MODE=off
DATABASE_PATH=/etc/awg-forge/awg-forge.db
EOF
  printf 'original\n' >"$DATA_DIR/sentinel"
  printf '{}\n' >"$DATA_DIR/state.json"
  OLD_IMAGE="$(printf 'sha256:%064d' 1)"
  NEW_IMAGE="$(printf 'sha256:%064d' 2)"
  printf '%s\n' "$OLD_IMAGE" >.fixture-image
  confirm_answer=n
  host_mount=""
  existing_mount=""
  existing_config=""
  target_mount=""
  target_devices='[]'
  target_layout=managed
  target_config=""
  target_db=""
  wait_in_pull=false
  pull_result=ok
  rollback_stop_failure=false
  stop_inspect_failure=false
  fixture_schema=4
  doctor_result=ok
  migration_result=ok
  runtime_result=ok
  fixture_apply=true
  fixture_replacement_apply=""
  fixture_replacement_env_unknown=false
  fixture_image_apply=""
  fixture_target_apply_model=explicit
  warp_baseline_unknown=false
  warp_policy_baseline_unknown=false
  copy_failure=none
  compose_container=fixture-container
  compose_override=none
  fixture_project=fixture-awg
  fixture_path="$(pwd -P)"
  fixture_host_data_identity=100:200
  fixture_mounted_data_identity=100:200
  compose_no_interpolate=true
  compose_env_file_shape=object
  compose_interpolated_path=.env
  fixture_database_status=sqlite
}

assert_contains() {
  local value="$1"
  local file="$2"
  if ! grep -Fqx -- "$value" "$file"; then
    printf 'FAIL expected %q in %s\n' "$value" "$file" >&2
    exit 1
  fi
}

assert_log_contains() {
  local value="$1"
  if ! grep -Fq -- "$value" "$DOCKER_LOG"; then
    printf 'FAIL expected %q in %s\n' "$value" "$DOCKER_LOG" >&2
    exit 1
  fi
}

# Bootstrap: an upgrade installs nothing when Docker and Compose already exist.
DOCKER_LOG="$test_dir/upgrade-bootstrap-docker.log"
: >"$DOCKER_LOG"
ensure_host_dependencies upgrade >"$test_dir/upgrade-bootstrap.log" 2>&1
if ! grep -Fq 'Docker and Compose are ready' "$test_dir/upgrade-bootstrap.log" || grep -Eq 'apt-get|dnf|systemctl' "$test_dir/upgrade-bootstrap.log"; then
  printf 'FAIL upgrade bootstrap gate misbehaved\n' >&2
  exit 1
fi
printf 'OK   upgrade bootstrap installs nothing when Docker and Compose exist\n'

(
  cd "$test_dir"
  if AWG_FORGE_HOME=absent main upgrade >missing.log 2>&1; then exit 1; fi
  [[ ! -e absent ]]
  grep -q 'no existing installation' missing.log
  mkdir interrupted
  ln -s nowhere interrupted/.awg-forge-upgrade-pending
  ensure_host_dependencies() { touch "$test_dir/unexpected-bootstrap"; return 1; }
  if AWG_FORGE_HOME=interrupted main upgrade >pending.log 2>&1; then exit 1; fi
  grep -q 'manual recovery' pending.log
  [[ ! -e unexpected-bootstrap ]]
)
printf 'OK   upgrade rejects missing and interrupted installations before preparation\n'

setup_case deferred-lock
(
  have() { [[ "$1" == docker ]]; }
  lock_installation() { touch .awg-forge-upgrade-pending; }
  if upgrade_main >deferred.log 2>&1; then exit 1; fi
  grep -q 'Docker and Compose are ready' deferred.log
  grep -q 'manual recovery' deferred.log
  if grep -q 'pulled-image' "$DOCKER_LOG"; then exit 1; fi
)
printf 'OK   upgrade rechecks recovery marker after deferred locking\n'

setup_case newline-home
(
  ensure_host_dependencies() { touch unexpected-bootstrap; return 1; }
  if AWG_FORGE_HOME="$CURRENT_CASE"$'\n' main upgrade >upgrade.log 2>&1; then exit 1; fi
  grep -q 'cannot contain a newline' upgrade.log
  [[ ! -e unexpected-bootstrap ]]
  script_home="$CURRENT_CASE"$'\n'
  mkdir "$script_home"
  cp "$repo_root/install.sh" "$script_home/install.sh"
  touch "$script_home/.env.example"
  # shellcheck disable=SC1091
  source "$script_home/install.sh"
  unset AWG_FORGE_HOME
  if installation_directory >directory.log 2>&1; then exit 1; fi
  grep -q 'cannot contain a newline' directory.log
)
printf 'OK   newline home rejected\n'

setup_case standalone-fallback
(
  have() { [[ "$1" == docker || "$1" == flock || "$1" == docker-compose ]]; }
  compose_no_interpolate=false
  docker-compose() {
    local compose_no_interpolate=true
    printf 'standalone %s\n' "$*" >>"$DOCKER_LOG"
    docker compose "$@"
  }
  upgrade_main
)
assert_log_contains 'standalone stop awg-forge'
grep -Eq '^standalone .* up -d ' "$DOCKER_LOG"
printf 'OK   compatible standalone selected\n'

setup_case missing-tun
(
  tun_device_available() { return 1; }
  for target_devices in '["/dev/net/tun:/dev/net/tun"]' '[{"source":"/dev/net/tun","target":"/dev/net/tun"}]'; do
    if upgrade_main >upgrade.log 2>&1; then exit 1; fi
    grep -q 'Compose requires /dev/net/tun' upgrade.log
    if grep -q '^compose stop ' "$DOCKER_LOG"; then exit 1; fi
  done
  tun_device_available() { return 0; }
  upgrade_main
)
assert_log_contains 'compose stop awg-forge'
printf 'OK   missing required TUN blocks stop\n'

setup_case interactive-upgrade
(
  uname() { if [[ "$1" == -m ]]; then printf x86_64; else printf Linux; fi; }
  prompt() { printf 3; }
  ensure_tun_device() { return 1; }
  cd "$test_dir"
  AWG_FORGE_HOME=interactive-upgrade main
)
assert_log_contains 'pulled-image ghcr.io/astronaut808/awg-forge:latest'
printf 'OK   interactive upgrade skips server dependencies and TUN\n'

setup_case sqlite-off
upgrade_main
assert_contains 'pulled-image ghcr.io/astronaut808/awg-forge:latest' "$DOCKER_LOG"
assert_contains 'DATABASE_MODE=off' "$ENV_FILE"
if grep -Fq 'run --rm --no-deps --pull never -T awg-forge db migrate' "$DOCKER_LOG"; then
  printf 'FAIL disabled SQLite unexpectedly migrated\n' >&2
  exit 1
fi
assert_log_contains 'up -d --no-deps --force-recreate --pull never --no-build awg-forge'
printf 'OK   upgrade keeps SQLite disabled when declined\n'

setup_case compose-string-env-file
compose_env_file_shape=string
upgrade_main
printf 'OK   upgrade accepts Compose string env_file paths\n'

setup_case compose-interpolated-env-file
compose_env_file_shape=interpolated
upgrade_main
printf 'OK   upgrade accepts a resolved managed env_file path\n'

setup_case compose-legacy-interpolated-env-file
compose_env_file_shape="legacy-interpolated"
upgrade_main
printf 'OK   upgrade uses Compose interpolation when resolved metadata is unavailable\n'

setup_case compose-legacy-interpolated-wrong-path
compose_env_file_shape="legacy-interpolated"
compose_interpolated_path=.env.override
if upgrade_main >upgrade.log 2>&1; then
  printf 'FAIL upgrade accepted a non-managed env_file resolved by older Compose\n' >&2
  exit 1
fi
grep -Fq 'cannot be restored safely' upgrade.log
printf 'OK   upgrade rejects a non-managed env_file resolved by older Compose\n'

setup_case compose-legacy-included-env-file
compose_env_file_shape="legacy-included"
if upgrade_main >upgrade.log 2>&1; then
  printf 'FAIL upgrade used outer interpolation for an included service\n' >&2
  exit 1
fi
grep -Fq 'cannot be restored safely' upgrade.log
printf 'OK   upgrade rejects ambiguous interpolation in older Compose include models\n'

setup_case compose-wrong-resolved-env-file
compose_env_file_shape=wrong-resolved
if upgrade_main >upgrade.log 2>&1; then
  printf 'FAIL upgrade accepted the raw path after rejecting the resolved env_file\n' >&2
  exit 1
fi
grep -Fq 'cannot be restored safely' upgrade.log
printf 'OK   upgrade refuses a resolved path outside the managed env_file\n'

setup_case compose-env-file-changes-after-sqlite
compose_env_file_shape=db-dependent
confirm_answer=y
if upgrade_main >upgrade.log 2>&1; then
  printf 'FAIL upgrade accepted a changed env_file after enabling SQLite\n' >&2
  exit 1
fi
grep -Fq 'could not update SQLite settings with a safe Compose layout' upgrade.log
assert_contains 'DATABASE_MODE=off' "$ENV_FILE"
assert_contains "$OLD_IMAGE" .fixture-image
assert_log_contains 'compose start awg-forge'
if grep -Eq ' (run --rm|up -d) ' "$DOCKER_LOG"; then
  printf 'FAIL upgrade used the changed Compose layout\n' >&2
  exit 1
fi
[[ ! -e .awg-forge-upgrade-pending ]]
printf 'OK   upgrade rolls back when enabling SQLite changes the resolved env_file\n'

setup_case compose-symlink-workdir
ln -s "$CURRENT_CASE" "$test_dir/linked-installation"
fixture_path="$test_dir/linked-installation"
fixture_project=linked-installation
CURRENT_CASE="$fixture_path"
compose_override=upgrade
COMPOSE_PROJECT_NAME=other-project upgrade_main
awk '
  /^exec fixture-container stat / { checked = NR }
  /^compose stop awg-forge$/ && !stopped { stopped = NR }
  END { exit !(checked && stopped && checked < stopped) }
' "$DOCKER_LOG"
printf 'OK   upgrade uses the existing project and accepts managed paths through a symlink\n'

for identity_failure in retargeted-symlink device-mismatch host-unavailable container-unavailable; do
  setup_case "data-identity-$identity_failure"
  case "$identity_failure" in
    retargeted-symlink)
      fixture_path="$test_dir/retargeted-installation"
      mkdir -p "$test_dir/original-installation/data"
      ln -s "$test_dir/original-installation" "$fixture_path"
      ln -sfn "$CURRENT_CASE" "$fixture_path"
      fixture_project=retargeted-installation
      CURRENT_CASE="$fixture_path"
      fixture_mounted_data_identity=100:201
      ;;
    device-mismatch) fixture_mounted_data_identity=101:200 ;;
    host-unavailable) fixture_host_data_identity="" ;;
    container-unavailable) fixture_mounted_data_identity="" ;;
  esac
  if upgrade_main >upgrade.log 2>&1; then
    printf 'FAIL upgrade accepted unverified data identity (%s)\n' "$identity_failure" >&2
    exit 1
  fi
  grep -Fq 'could not verify that the running container uses this data directory' upgrade.log
  if grep -Eq '^compose (stop|start) | (run --rm|up -d) ' "$DOCKER_LOG" ||
     compgen -G 'upgrade-backup-*' >/dev/null || [[ -e .awg-forge-upgrade-pending ]]; then
    printf 'FAIL unverified data identity changed the installation (%s)\n' "$identity_failure" >&2
    exit 1
  fi
  assert_contains "$OLD_IMAGE" .fixture-image
  assert_contains 'original' "$DATA_DIR/sentinel"
  printf 'OK   upgrade aborts before stop and backup on data identity failure (%s)\n' "$identity_failure"
done

setup_case compose-list-environment
compose_env_file_shape=env-list
upgrade_main
printf 'OK   upgrade accepts Compose environment lists with safe keys\n'

setup_case compose-list-database-override
compose_env_file_shape=db-override-list
if upgrade_main >upgrade.log 2>&1; then
  printf 'FAIL upgrade accepted a DATABASE_MODE override in an environment list\n' >&2
  exit 1
fi
grep -Fq 'cannot be restored safely' upgrade.log
printf 'OK   upgrade rejects DATABASE_MODE overrides in Compose environment lists\n'

setup_case compose-wrong-env-file
compose_env_file_shape=wrong
if upgrade_main >upgrade.log 2>&1; then
  printf 'FAIL upgrade accepted an unexpected env_file path\n' >&2
  exit 1
fi
grep -Fq 'cannot be restored safely' upgrade.log
if grep -Eq '^compose (pull|stop) ' "$DOCKER_LOG"; then
  printf 'FAIL env_file validation failure changed Docker state\n' >&2
  exit 1
fi
printf 'OK   upgrade rejects an unexpected Compose env_file path\n'

setup_case compose-no-interpolate
compose_no_interpolate=false
if upgrade_main >upgrade.log 2>&1; then
  printf 'FAIL upgrade accepted unsupported Compose\n' >&2
  exit 1
fi
grep -Fq 'update Docker Compose and retry' upgrade.log
if grep -Eq '^compose (pull|stop) ' "$DOCKER_LOG"; then
  printf 'FAIL unsupported Compose changed Docker state\n' >&2
  exit 1
fi
printf 'OK   upgrade reports unsupported Compose before pulling or stopping\n'

setup_case compose-missing-env-metadata
compose_env_file_shape=missing-metadata
if upgrade_main >upgrade.log 2>&1; then
  printf 'FAIL upgrade accepted a Compose model without env_file metadata\n' >&2
  exit 1
fi
grep -Fq 'update Docker Compose and retry' upgrade.log
if grep -Eq '^compose (pull|stop) ' "$DOCKER_LOG"; then
  printf 'FAIL incomplete Compose model changed Docker state\n' >&2
  exit 1
fi
printf 'OK   upgrade diagnoses Compose versions that silently omit env_file\n'

setup_case compose-resolved-model-not-json
compose_env_file_shape="resolved-yaml"
if upgrade_main >upgrade.log 2>&1; then
  printf 'FAIL upgrade accepted Compose that emits YAML for its resolved config\n' >&2
  exit 1
fi
grep -Fq 'update Docker Compose and retry' upgrade.log
if grep -Eq '^compose (pull|stop) ' "$DOCKER_LOG"; then
  printf 'FAIL unsupported Compose output changed Docker state\n' >&2
  exit 1
fi
printf 'OK   upgrade diagnoses Compose versions with YAML in resolved config output\n'

setup_case explicit-image
UPGRADE_IMAGE=ghcr.io/astronaut808/awg-forge:rc-fixture
cp "$COMPOSE_FILE" compose-before
upgrade_main
assert_contains "pulled-image $UPGRADE_IMAGE" "$DOCKER_LOG"
assert_contains "image inspect --format {{.Id}} $UPGRADE_IMAGE" "$DOCKER_LOG"
cmp compose-before "$COMPOSE_FILE"
[[ ! -e .awg-forge-upgrade-pending ]]
printf 'OK   IMAGE selects the inspected and pinned target without rewriting base Compose\n'

setup_case invalid-image
UPGRADE_IMAGE=$'ghcr.io/astronaut808/awg-forge:rc\nservices:'
if upgrade_main; then
  printf 'FAIL invalid IMAGE unexpectedly upgraded\n' >&2
  exit 1
fi
if grep -Eq '^pulled-image |^compose (stop|start)| (run --rm|up -d) ' "$DOCKER_LOG"; then
  printf 'FAIL invalid IMAGE changed Docker state\n' >&2
  exit 1
fi
printf 'OK   invalid IMAGE is rejected before pulling or stopping\n'

setup_case explicit-image-pull-failure
UPGRADE_IMAGE=ghcr.io/astronaut808/awg-forge:rc-fixture
pull_result=fail
if upgrade_main; then
  printf 'FAIL failed IMAGE pull unexpectedly upgraded\n' >&2
  exit 1
fi
assert_contains 'original' "$DATA_DIR/sentinel"
if grep -Eq '^compose (stop|start)| (run --rm|up -d) ' "$DOCKER_LOG"; then
  printf 'FAIL failed IMAGE pull stopped or recreated the service\n' >&2
  exit 1
fi
printf 'OK   failed IMAGE pull preserves the running installation\n'

setup_case explicit-image-rollback
UPGRADE_IMAGE=ghcr.io/astronaut808/awg-forge:rc-fixture
runtime_result=late
cp "$COMPOSE_FILE" compose-before
if upgrade_main; then
  printf 'FAIL failed IMAGE startup unexpectedly upgraded\n' >&2
  exit 1
fi
assert_contains "$OLD_IMAGE" .fixture-image
assert_contains 'original' "$DATA_DIR/sentinel"
assert_contains 'PASSWORD=password' "$ENV_FILE"
cmp compose-before "$COMPOSE_FILE"
[[ ! -e .awg-forge-upgrade-pending ]]
printf 'OK   failed IMAGE startup restores the actual previous image and base configuration\n'

setup_case sqlite-enable
confirm_answer=y
upgrade_main
assert_contains 'DATABASE_MODE=sqlite' "$ENV_FILE"
assert_log_contains 'run --rm --no-deps --pull never -T awg-forge db migrate'
assert_contains 'exec fixture-container awg-forge db status' "$DOCKER_LOG"
printf 'OK   upgrade enables and migrates SQLite on confirmation\n'

setup_case sqlite-existing
set_env_value DATABASE_MODE sqlite
touch "$DATA_DIR/awg-forge.db"
upgrade_main
assert_log_contains 'run --rm --no-deps --pull never -T awg-forge db migrate'
if grep -Fq 'Enable SQLite during this upgrade?' "$DOCKER_LOG"; then
  printf 'FAIL enabled SQLite prompted again\n' >&2
  exit 1
fi
printf 'OK   upgrade migrates existing SQLite without prompting\n'

setup_case sqlite-missing
set_env_value DATABASE_MODE sqlite
if upgrade_main; then
  printf 'FAIL missing SQLite database unexpectedly succeeded without confirmation\n' >&2
  exit 1
fi
if grep -Eq '^compose (pull|stop|run|up|down|start)|^compose .* (pull|run|up) ' "$DOCKER_LOG"; then
  printf 'FAIL missing SQLite database changed Docker state\n' >&2
  exit 1
fi
printf 'OK   missing SQLite database requires confirmation before upgrade\n'

setup_case migration-failure
set_env_value DATABASE_MODE sqlite
touch "$DATA_DIR/awg-forge.db"
migration_result=fail
if upgrade_main; then
  printf 'FAIL migration failure unexpectedly succeeded\n' >&2
  exit 1
fi
assert_contains 'compose start awg-forge' "$DOCKER_LOG"
if grep -Eq ' up -d ' "$DOCKER_LOG"; then
  printf 'FAIL migration failure started the target container\n' >&2
  exit 1
fi
assert_contains 'original' "$DATA_DIR/sentinel"
printf 'OK   migration failure restores the stopped container\n'

setup_case backup-copy-failure
copy_failure=backup
if upgrade_main; then
  printf 'FAIL incomplete backup unexpectedly allowed an upgrade\n' >&2
  exit 1
fi
assert_contains 'compose start awg-forge' "$DOCKER_LOG"
assert_contains 'original' "$DATA_DIR/sentinel"
if grep -Eq ' (run --rm|up -d) ' "$DOCKER_LOG"; then
  printf 'FAIL incomplete backup allowed migration or recreation\n' >&2
  exit 1
fi
printf 'OK   incomplete backup prevents migration and restarts the old container\n'

setup_case stopped-check-failure
stop_inspect_failure=true
if upgrade_main; then
  printf 'FAIL failed stop verification unexpectedly allowed an upgrade\n' >&2
  exit 1
fi
assert_contains 'compose start awg-forge' "$DOCKER_LOG"
assert_contains 'original' "$DATA_DIR/sentinel"
[[ ! -e .awg-forge-upgrade-pending ]]
if grep -Eq ' (run --rm|up -d) ' "$DOCKER_LOG"; then
  printf 'FAIL failed stop verification allowed migration or recreation\n' >&2
  exit 1
fi
printf 'OK   failed stop verification restarts the old container\n'

setup_case restore-copy-failure
set_env_value DATABASE_MODE sqlite
touch "$DATA_DIR/awg-forge.db"
migration_result=fail
copy_failure=restore
if upgrade_main; then
  printf 'FAIL incomplete restore unexpectedly succeeded\n' >&2
  exit 1
fi
assert_contains 'modified during migration' "$DATA_DIR/sentinel"
if grep -Eq ' (start awg-forge|up -d)($| )' "$DOCKER_LOG"; then
  printf 'FAIL incomplete restore restarted a container\n' >&2
  exit 1
fi
printf 'OK   restore copy failure retains data and leaves the service stopped\n'

setup_case doctor-failure
set_env_value DATABASE_MODE sqlite
touch "$DATA_DIR/awg-forge.db"
doctor_result=fail
if ! upgrade_main; then
  printf 'FAIL doctor warning unexpectedly rolled back the upgrade\n' >&2
  exit 1
fi
if grep -Fq 'compose down --remove-orphans' "$DOCKER_LOG"; then
  printf 'FAIL doctor warning rolled back the upgraded container\n' >&2
  exit 1
fi
printf 'OK   Doctor warning does not roll back a running service\n'

setup_case startup-failure
set_env_value DATABASE_MODE sqlite
touch "$DATA_DIR/awg-forge.db"
runtime_result=fail
if upgrade_main; then
  printf 'FAIL stopped target container unexpectedly succeeded\n' >&2
  exit 1
fi
[[ "$(grep -Fxc 'compose stop awg-forge' "$DOCKER_LOG")" == 2 ]]
assert_log_contains 'compose -f docker-compose.yml -f '
assert_log_contains 'up -d --no-deps --force-recreate --pull never --no-build awg-forge'
assert_contains 'original' "$DATA_DIR/sentinel"
printf 'OK   startup failure restores backup and previous image\n'

setup_case database-disabled
set_env_value DATABASE_MODE sqlite
touch "$DATA_DIR/awg-forge.db"
fixture_database_status=disabled
if upgrade_main; then
  printf 'FAIL SQLite verification accepted a disabled database\n' >&2
  exit 1
fi
assert_log_contains 'compose -f docker-compose.yml -f '
printf 'OK   SQLite status mismatch restores the previous image\n'

setup_case different-compose-container
compose_container=other-container
if upgrade_main; then
  printf 'FAIL mismatched Compose container unexpectedly upgraded\n' >&2
  exit 1
fi
if grep -Eq '^compose (pull|stop|run|up|start)|^compose .* (pull|run|up) ' "$DOCKER_LOG"; then
  printf 'FAIL mismatched Compose container changed Docker state\n' >&2
  exit 1
fi
printf 'OK   mismatched Compose container is rejected before Docker changes\n'

setup_case compose-override
compose_override=custom
if upgrade_main; then
  printf 'FAIL Compose override unexpectedly allowed a managed upgrade\n' >&2
  exit 1
fi
if grep -Eq '^compose (pull|stop|run|up|start)|^compose .* (pull|run|up) ' "$DOCKER_LOG"; then
  printf 'FAIL Compose override changed Docker state\n' >&2
  exit 1
fi
printf 'OK   Compose override is rejected before Docker changes\n'

setup_case retry-after-rollback
compose_override=rollback
upgrade_main
assert_log_contains 'up -d --no-deps --force-recreate --pull never --no-build awg-forge'
printf 'OK   a new upgrade is allowed after restoring the previous image\n'

setup_case custom-layout
target_layout=wrong
if upgrade_main; then
  printf 'FAIL custom layout unexpectedly succeeded\n' >&2
  exit 1
fi
if grep -Eq '^compose (pull|stop|run|up|down|start)|^compose .* (pull|run|up) ' "$DOCKER_LOG"; then
  printf 'FAIL custom layout changed Docker state\n' >&2
  exit 1
fi
printf 'OK   custom layout is rejected before Docker changes\n'

assert_preflight_rejects() {
  local output
  if output=$(upgrade_main 2>&1); then
    printf 'FAIL unsafe layout unexpectedly upgraded\n' >&2
    exit 1
  fi
  if [[ "$output" == *"sensitive-fixture-value"* ]] ||
     grep -Eq '^compose (pull|stop|run|up|down|start)|^compose .* (pull|run|up) |^compose .* (pull|run|up) ' "$DOCKER_LOG"; then
    printf 'FAIL preflight printed a secret or changed Docker state\n' >&2
    exit 1
  fi
}

setup_case nested-container-mount
existing_mount=/etc/awg-forge/tunnels
assert_preflight_rejects

setup_case nested-compose-mount
target_mount=/etc/awg-forge/tls
assert_preflight_rejects

setup_case mounted-host-data
host_mount="$(pwd -P)/data"
assert_preflight_rejects

setup_case mounted-child-path
host_mount="$(pwd -P)/data/tls path"
assert_preflight_rejects

setup_case linked-data
ln -s ../.env "$DATA_DIR/linked"
assert_preflight_rejects

setup_case external-existing-config
existing_config=/external/config
assert_preflight_rejects

setup_case external-target-database
set_env_value PASSWORD sensitive-fixture-value
target_db=/external/awg-forge.db
assert_preflight_rejects
printf 'OK   upgrade refuses unsafe mounts, links and effective environment without disclosing secrets\n'

setup_case late-failure
confirm_answer=y
runtime_result=late
if upgrade_main; then
  printf 'FAIL late startup exit unexpectedly succeeded\n' >&2
  exit 1
fi
assert_log_contains 'probe http://127.0.0.1:51821/api/state'
assert_contains "$OLD_IMAGE" .fixture-image
assert_contains 'original' "$DATA_DIR/sentinel"
assert_contains 'DATABASE_MODE=off' "$ENV_FILE"
assert_contains 'PASSWORD=password' "$ENV_FILE"
[[ ! -e .awg-forge-upgrade-pending ]]
runtime_result=ok
compose_override=upgrade
upgrade_main
assert_contains "$NEW_IMAGE" .fixture-image
printf 'OK   upgrade rolls back a late exit and can retry after recovery\n'

setup_case readiness-timeout
runtime_result='timeout'
if upgrade_main; then
  printf 'FAIL unavailable HTTP service unexpectedly upgraded\n' >&2
  exit 1
fi
assert_contains "$OLD_IMAGE" .fixture-image
assert_contains 'original' "$DATA_DIR/sentinel"
printf 'OK   upgrade rolls back when HTTP readiness times out\n'

for failure in warp-start-failed warp-link-down; do
  setup_case "$failure"
  printf '{"tunnels":[{"enabled":true,"egress_mode":"warp"}]}\n' >"$DATA_DIR/state.json"
  runtime_result="$failure"
  if upgrade_main; then
    printf 'FAIL unavailable WARP unexpectedly passed readiness (%s)\n' "$failure" >&2
    exit 1
  fi
  assert_log_contains 'probe http://127.0.0.1:51821/api/state'
  assert_log_contains 'exec fixture-container ip -j link show'
  assert_contains "$OLD_IMAGE" .fixture-image
  assert_contains 'original' "$DATA_DIR/sentinel"
  [[ ! -e .awg-forge-upgrade-pending ]]
done
printf 'OK   upgrade rolls back failed WARP startup after HTTP readiness\n'

setup_case warp-degraded-before-upgrade
set_env_value DATABASE_MODE sqlite
touch "$DATA_DIR/awg-forge.db"
printf '{"tunnels":[{"enabled":true,"egress_mode":"warp"}],"warp":{"last_apply_error":"preexisting failure"}}\n' >"$DATA_DIR/state.json"
migration_result=fail
if upgrade_main; then
  printf 'FAIL SQLite migration failure unexpectedly upgraded\n' >&2
  exit 1
fi
assert_log_contains 'compose start awg-forge'
assert_contains "$OLD_IMAGE" .fixture-image
assert_contains 'original' "$DATA_DIR/sentinel"
[[ ! -e .awg-forge-upgrade-pending ]]
jq -e '.warp.last_apply_error == "preexisting failure"' "$DATA_DIR/state.json" >/dev/null
printf '{"tunnels":[{"enabled":true,"egress_mode":"warp"}]}\n' >"$DATA_DIR/state.json"
migration_result=ok
upgrade_main
assert_contains "$NEW_IMAGE" .fixture-image
printf 'OK   upgrade clears the rollback marker for a preexisting WARP outage\n'

setup_case warp-healthy-before-upgrade
set_env_value DATABASE_MODE sqlite
touch "$DATA_DIR/awg-forge.db"
printf '{"tunnels":[{"enabled":true,"egress_mode":"warp"}]}\n' >"$DATA_DIR/state.json"
migration_result=fail
runtime_result=warp-rollback-link-down
if upgrade_main; then
  printf 'FAIL SQLite migration failure unexpectedly upgraded\n' >&2
  exit 1
fi
assert_contains "$OLD_IMAGE" .fixture-image
[[ -e .awg-forge-upgrade-pending ]]
printf 'OK   rollback detects new WARP failure against a healthy baseline\n'

setup_case warp-baseline-timeout
set_env_value DATABASE_MODE sqlite
touch "$DATA_DIR/awg-forge.db"
printf '{"tunnels":[{"enabled":true,"egress_mode":"warp"}]}\n' >"$DATA_DIR/state.json"
migration_result=fail
runtime_result=warp-rollback-link-down
warp_baseline_unknown=true
if upgrade_main; then
  printf 'FAIL SQLite migration failure unexpectedly upgraded\n' >&2
  exit 1
fi
assert_contains "$OLD_IMAGE" .fixture-image
[[ -e .awg-forge-upgrade-pending ]]
printf 'OK   an unknown baseline does not waive WARP readiness on rollback\n'

for scenario in warp-preflight-failed warp-retained-foreign warp-retained-apply-disabled; do
  setup_case "$scenario"
  printf '%s\n' '{"tunnels":[{"enabled":true,"egress_mode":"warp"}],"warp":{"private_key":"fix\tture-key # comment"}}' >"$DATA_DIR/state.json"
  mkdir retained-bin
  cat >retained-bin/ip <<'SH'
#!/bin/sh
case "$*" in
  '-o link show type amneziawg') printf '7: warp0: <UP> mtu 1280\n' ;;
  'link delete dev warp0') touch .fixture-kernel-retired ;;
  *) exit 1 ;;
esac
SH
  cat >retained-bin/awg <<'SH'
#!/bin/sh
case "$*" in
  pubkey) read -r key && [ "$key" = fixture-key ] && printf 'fixture-public\n' ;;
  'show warp0 public-key') printf '%s\n' "$RETAINED_WARP_KEY" ;;
  *) exit 1 ;;
esac
SH
  chmod 700 retained-bin/ip retained-bin/awg
  runtime_result="$scenario"
  retained_warp_key=fixture-public
  if [[ "$scenario" == warp-retained-foreign ]]; then
    retained_warp_key=foreign-public
  elif [[ "$scenario" == warp-retained-apply-disabled ]]; then
    fixture_apply=false
  fi
  if upgrade_main; then
    printf 'FAIL WARP startup failure unexpectedly upgraded\n' >&2
    exit 1
  fi
  assert_contains "$OLD_IMAGE" .fixture-image
  assert_contains 'original' "$DATA_DIR/sentinel"
  if [[ "$scenario" == warp-retained-foreign ]]; then
    [[ ! -e .fixture-kernel-retired && -e .awg-forge-upgrade-pending ]]
  elif [[ "$scenario" == warp-retained-apply-disabled ]]; then
    [[ ! -e .fixture-kernel-retired && ! -e .awg-forge-upgrade-pending ]]
  else
    [[ -e .fixture-kernel-retired && ! -e .awg-forge-upgrade-pending ]]
  fi
done
printf 'OK   forced rollback retires the retained WARP kernel link before starting the previous image\n'

for scenario in warp-postup-http-failed warp-postup-cleanup-failed warp-postup-disabled warp-postup-disabled-without-baseline \
                warp-postup-disabled-image-default warp-postup-disabled-unset warp-postup-disabled-inspect-timeout \
                warp-postup-disabled-config-changed warp-postup-live-apply-disabled warp-postup-enabled-replacement; do
  setup_case "$scenario"
  printf '{"tunnels":[{"enabled":true,"egress_mode":"warp"}]}\n' >"$DATA_DIR/state.json"
  runtime_result="$scenario"
  if [[ "$scenario" == warp-postup-disabled* ]]; then
    fixture_replacement_apply=false
    printf '{}\n' >"$DATA_DIR/state.json"
  elif [[ "$scenario" == warp-postup-enabled-replacement ]]; then
    fixture_apply=false
    fixture_replacement_apply=true
  fi
  if [[ "$scenario" == warp-postup-disabled-without-baseline ]]; then
    warp_policy_baseline_unknown=true
  elif [[ "$scenario" == warp-postup-disabled-image-default ]]; then
    fixture_target_apply_model=inherit
    fixture_image_apply=false
  elif [[ "$scenario" == warp-postup-disabled-unset ]]; then
    fixture_target_apply_model="unset"
    fixture_image_apply=true
  elif [[ "$scenario" == warp-postup-live-apply-disabled ]]; then
    fixture_target_apply_model=inherit
    fixture_image_apply=true
    fixture_replacement_apply=false
  elif [[ "$scenario" == warp-postup-enabled-replacement ]]; then
    fixture_target_apply_model=inherit
    fixture_image_apply=true
  fi
  if [[ "$scenario" == warp-postup-disabled-inspect-timeout || "$scenario" == warp-postup-disabled-config-changed ]]; then
    fixture_replacement_env_unknown=true
  fi
  if upgrade_main; then
    printf 'FAIL HTTP readiness failure unexpectedly upgraded\n' >&2
    exit 1
  fi
  assert_contains "$OLD_IMAGE" .fixture-image
  assert_contains 'original' "$DATA_DIR/sentinel"
  if [[ "$scenario" == warp-postup-disabled* ]]; then
    if [[ "$scenario" == warp-postup-disabled-config-changed ]]; then
      [[ -e .awg-forge-upgrade-pending ]]
    else
      [[ ! -e .awg-forge-upgrade-pending ]]
    fi
    [[ ! -e .fixture-warp-policy-removed ]]
    if grep -Fq -e 'rule show table 51821' -e '--entrypoint ip awg-forge' "$DOCKER_LOG"; then
      printf 'FAIL upgrade inspected WARP policy for a replacement with runtime apply disabled\n' >&2
      exit 1
    fi
    continue
  elif [[ "$scenario" == warp-postup-live-apply-disabled ]]; then
    [[ ! -e .awg-forge-upgrade-pending && ! -e .fixture-warp-policy-removed ]]
    assert_log_contains 'rule show table 51821'
    if grep -Fq -- '--entrypoint ip awg-forge' "$DOCKER_LOG"; then
      printf 'FAIL rollback ignored the live replacement container mode\n' >&2
      exit 1
    fi
    continue
  elif [[ "$scenario" == warp-postup-cleanup-failed ]]; then
    [[ -e .awg-forge-upgrade-pending ]]
  else
    [[ ! -e .awg-forge-upgrade-pending ]]
  fi
  assert_contains 'rule del priority 32759 from 10.8.0.0/24 lookup 51821 protocol 242' .fixture-warp-policy-removed
  assert_contains 'route del 10.8.0.0/24 dev awg0 table 51821 proto 242' .fixture-warp-policy-removed
  [[ $(wc -l <.fixture-warp-policy-removed) -eq 2 ]]
done
printf 'OK   rollback removes replacement WARP policy and preserves the baseline\n'
printf 'OK   rollback skips policy cleanup for a replacement with runtime apply disabled\n'

setup_case warp-apply-disabled
printf '{"tunnels":[{"enabled":true,"egress_mode":"warp"}]}\n' >"$DATA_DIR/state.json"
fixture_apply=false
runtime_result=warp-start-failed
upgrade_main
assert_contains "$NEW_IMAGE" .fixture-image
printf 'OK   upgrade respects disabled runtime apply\n'

setup_case tls-readiness
mkdir "$DATA_DIR/tls"
printf '{"mode":"manual"}\n' >"$DATA_DIR/tls/config.json"
upgrade_main
assert_log_contains 'probe https://127.0.0.1:51821/api/state'
printf 'OK   upgrade probes HTTPS for a TLS installation\n'

setup_case acme-domain-readiness
mkdir "$DATA_DIR/tls"
printf '{"mode":"acme-domain","acme_domain":"panel.example.test"}\n' >"$DATA_DIR/tls/config.json"
upgrade_main
assert_log_contains 'probe https://panel.example.test:51821/api/state'
assert_log_contains '--connect-to panel.example.test:51821:127.0.0.1:51821'
if grep -E '^probe-options .*--insecure' "$DOCKER_LOG"; then
  printf 'FAIL public ACME certificate verification was disabled\n' >&2
  exit 1
fi
printf 'OK   upgrade preserves domain SNI and certificate verification in ACME readiness\n'

setup_case acme-ip-readiness
mkdir "$DATA_DIR/tls"
printf '{"mode":"acme-ip","acme_ip":"203.0.113.10"}\n' >"$DATA_DIR/tls/config.json"
upgrade_main
assert_log_contains 'probe https://203.0.113.10:51821/api/state'
assert_log_contains '--connect-to 203.0.113.10:51821:127.0.0.1:51821'
printf 'OK   upgrade preserves the ACME IP certificate identity in readiness\n'

setup_case reverse-proxy-readiness
mkdir "$DATA_DIR/tls"
printf '{"mode":"reverse-proxy"}\n' >"$DATA_DIR/tls/config.json"
upgrade_main
assert_log_contains 'probe http://127.0.0.1:51821/api/state'
printf 'OK   upgrade probes the local HTTP listener behind a TLS proxy\n'

setup_case sqlite-schema-mismatch
set_env_value DATABASE_MODE sqlite
touch "$DATA_DIR/awg-forge.db"
fixture_schema=3
if upgrade_main; then
  printf 'FAIL stale schema unexpectedly passed readiness\n' >&2
  exit 1
fi
assert_contains "$OLD_IMAGE" .fixture-image
printf 'OK   upgrade rolls back when the SQLite schema differs from the migrated schema\n'

setup_case rollback-failed
runtime_result=late
rollback_stop_failure=true
if upgrade_main; then
  printf 'FAIL upgrade with a failed rollback returned success\n' >&2
  exit 1
fi
backup_dir=$(<.awg-forge-upgrade-pending)
[[ "$(<"$backup_dir/previous-image-id")" == "$OLD_IMAGE" ]]
assert_contains 'original' "$backup_dir/data/sentinel"
assert_contains 'replacement wrote data' "$DATA_DIR/sentinel"
if upgrade_main; then
  printf 'FAIL automatic retry after failed rollback returned success\n' >&2
  exit 1
fi
[[ "$(grep -c '^pulled-image ' "$DOCKER_LOG")" == 1 ]]
printf 'OK   upgrade retains backup and blocks retry after failed rollback\n'

setup_case parallel-upgrade
wait_in_pull=true
upgrade_main >first-upgrade.log 2>&1 &
first_pid=$!
for _ in {1..250}; do
  [[ ! -e .fixture-pulling ]] || break
  command sleep 0.02
done
[[ -e .fixture-pulling ]]
if upgrade_main >second-upgrade.log 2>&1; then
  printf 'FAIL overlapping upgrade unexpectedly succeeded\n' >&2
  exit 1
fi
grep -Fq 'could not lock this installation' second-upgrade.log
touch .fixture-continue
wait "$first_pid"
[[ "$(grep -c '^pulled-image ' "$DOCKER_LOG")" == 1 ]]
assert_contains "$NEW_IMAGE" .fixture-image
printf 'OK   upgrade regressions passed\n'
