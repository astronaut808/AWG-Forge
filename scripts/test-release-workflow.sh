#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
tag=$(awk '/^## v[0-9]+\.[0-9]+\.[0-9]+ - / { print $2; exit }' "$root/CHANGELOG.md")

if [[ -z "$tag" ]]; then
  echo "FAIL release workflow: no released version found in CHANGELOG.md" >&2
  exit 1
fi

notes=$(bash "$root/scripts/release-notes.sh" "$tag")

if [[ -z "${notes//[[:space:]]/}" ]] || grep -q '^## ' <<<"$notes"; then
  echo "FAIL release workflow: $tag has no release notes" >&2
  exit 1
fi
if bash "$root/scripts/release-notes.sh" 'v999999.0.0' >/dev/null; then
  echo "FAIL release workflow: missing changelog section was accepted" >&2
  exit 1
fi

job_block() {
  awk -v name="$2" '
    $0 == "  " name ":" { found = 1; print; next }
    found && /^  [[:alnum:]_-]+:/ { exit }
    found { print }
  ' "$1"
}

require_line() {
  if ! grep -Eq "$1" <<<"$2"; then
    printf 'FAIL release workflow gate: %s\n' "$3" >&2
    exit 1
  fi
}

docker_workflow="$root/.github/workflows/docker.yml"
release_workflow="$root/.github/workflows/release.yml"
validate=$(job_block "$docker_workflow" validate)
relay_compatibility=$(job_block "$docker_workflow" relay-compatibility)
publish=$(job_block "$docker_workflow" publish)
image=$(job_block "$release_workflow" image)
release=$(job_block "$release_workflow" publish)
tag_check=$(job_block "$release_workflow" validate-tag)

require_line '^    needs: \[validate, relay-compatibility\]$' "$publish" 'image publication requires validation on both Ubuntu versions'
require_line "^    if: github.event_name == 'push'$" "$publish" 'PR and manual dispatch cannot publish'
require_line '^      - name: Smoke test image$' "$validate" 'API smoke must run'
require_line '^    runs-on: ubuntu-26\.04$' "$validate" 'run primary image validation on Ubuntu 26.04'
require_line '^          sudo make docker-relay-smoke IMAGE=awg-forge:ci$' "$validate" 'UDP relay smoke must run against the publishable image with a root-owned bind mount'
require_line '^    needs: validate$' "$relay_compatibility" 'Ubuntu 24.04 smoke uses the validated image'
require_line '^    runs-on: ubuntu-24\.04$' "$relay_compatibility" 'run relay compatibility on Ubuntu 24.04'
require_line 'artifact-ids: \$\{\{ needs\.validate\.outputs\.artifact-id \}\}$' "$relay_compatibility" 'Ubuntu 24.04 downloads the artifact produced by validation'
require_line 'ARCHIVE_SHA256: \$\{\{ needs\.validate\.outputs\.archive-sha256 \}\}$' "$relay_compatibility" 'Ubuntu 24.04 expects the checksum from primary validation'
require_line 'sha256sum verified-image.tar ' "$validate" 'record the checksum of the tested image archive'
require_line 'verified/verified-image.tar.*"\$ARCHIVE_SHA256".*sha256sum --check --strict$' "$relay_compatibility" 'verify the downloaded archive checksum on Ubuntu 24.04'
require_line 'docker image load --input verified/verified-image.tar$' "$relay_compatibility" 'load the validated image for Ubuntu 24.04 smoke'
require_line '^          sudo make docker-relay-smoke IMAGE=awg-forge:ci$' "$relay_compatibility" 'UDP relay smoke runs on Ubuntu 24.04'
require_line '^      - name: Test encrypted traffic and restart for all profiles$' "$validate" 'runtime smoke must run'
require_line 'trivy image .*--pkg-types os,library .*--exit-code 1 awg-forge:ci$' "$validate" 'OS and library scan must block'
require_line '^          platforms: linux/amd64$' "$validate" 'supported architecture must be built'
require_line 'docker image save --output verified-image.tar awg-forge:ci$' "$validate" 'transfer the tested image'
require_line 'docker image load --input verified/verified-image.tar$' "$publish" 'load the tested image'
require_line 'ARCHIVE_SHA256: \$\{\{ needs\.validate\.outputs\.archive-sha256 \}\}$' "$publish" 'publication expects the checksum from primary validation'
require_line 'verified/verified-image.tar.*"\$ARCHIVE_SHA256".*sha256sum --check --strict$' "$publish" 'verify the tested archive before publishing'
require_line 'IMAGE_ID: \$\{\{ steps\.loaded\.outputs\.id \}\}$' "$publish" 'publish the locally loaded image by ID'
require_line '^    needs: validate-tag$' "$image" 'image publication requires tag checks'
require_line '^    uses: \./\.github/workflows/docker\.yml([[:space:]]+#.*)?$' "$image" 'release uses the image validation workflow'
require_line 'git merge-base --is-ancestor HEAD refs/remotes/origin/master$' "$tag_check" 'tag must belong to master'
require_line '^    needs: image$' "$release" 'GitHub Release follows the image'
require_line '^  group: docker-' "$(cat "$docker_workflow")" 'reusable workflow has separate concurrency'
if grep -Eq '^    if:|packages: write|contents: write' <<<"$validate"$'\n'"$relay_compatibility" ||
   grep -Eq 'build-push-action|docker (build([[:space:]]|$)|buildx[[:space:]]+build([[:space:]]|$))' <<<"$relay_compatibility"$'\n'"$publish"; then
  echo 'FAIL release workflow: validation is conditional or privileged, or publication rebuilds the image' >&2
  exit 1
fi

require_line 'docker buildx imagetools inspect --format .*"\$version_ref"' "$publish" 'recheck the exact remote version tag digest'
require_line '\$remote_digest.*\$existing_ref' "$publish" 'refuse a remote version digest that differs from the release manifest'
digest_check_line=$(grep -nF 'docker buildx imagetools inspect --format' <<<"$publish" | cut -d: -f1)
push_line=$(grep -nF 'docker image push' <<<"$publish" | head -n1 | cut -d: -f1)
if [[ -z "$digest_check_line" || -z "$push_line" || "$digest_check_line" -ge "$push_line" ]]; then
  echo 'FAIL release workflow: remote digest must be checked before any image tag push' >&2
  exit 1
fi

echo "OK   release workflow extracts notes for $tag"
echo 'OK   release workflow gates passed'

require_line '^      release_digest: \$\{\{ steps.push.outputs.release_digest \}\}$' "$publish" 'publish passes the exact registry digest'
require_line '^        value: \$\{\{ jobs.publish.outputs.release_digest \}\}$' "$(cat "$docker_workflow")" 'reusable workflow exports digest'
require_line 'docker image inspect .*"\$reference".*"\$IMAGE_ID"' "$publish" 'verify pushed digest against tested image ID'
require_line '^          DIGEST: \$\{\{ needs.image.outputs.release_digest \}\}$' "$release" 'release takes the verified digest'
require_line 'asset=relay-manager-linux-amd64.json' "$release" 'publish the manager manifest'

# Run both publication steps with a file-backed GitHub and registry fixture.
# The image step must stop a rerun before any tag push or release mutation.
(
  fixture="$(mktemp -d)"
  trap 'rm -rf -- "$fixture"' EXIT
  cd "$fixture"
  export TMPDIR="$fixture"
  extract_step() {
    awk -v name="$2" '
      $0 == "      - name: " name {found=1}
      found && /^        run: \|/ {run=1; next}
      run && /^          / {print substr($0,11); next}
      run {exit}' "$1" > "$3"
    [[ -s "$3" ]]
  }
  extract_step "$docker_workflow" 'Push the verified image' image.sh
  extract_step "$release_workflow" 'Create or update release' publish.sh
  # macOS ships Bash 3.2. The fixture's image name is already lowercase.
  if (( BASH_VERSINFO[0] < 4 )); then
    sed 's/${IMAGE_NAME,,}/${IMAGE_NAME}/g' image.sh > portable.sh
    mv -- portable.sh image.sh
  fi
  export TAG=v0.22.0 GITHUB_REPOSITORY=astronaut808/awg-forge
  export GITHUB_REF_NAME="$TAG" GITHUB_REF="refs/tags/$TAG" GITHUB_API_URL=https://api.github.test
  IMAGE_ID="sha256:$(printf '%064d' 3)"
  DIGEST="sha256:$(printf '%064d' 1)"
  export GITHUB_OUTPUT="$fixture/output" GH_TOKEN=fixture IMAGE_ID DIGEST
  export IMAGE_NAME="ghcr.io/$GITHUB_REPOSITORY"
  export TAGS="$IMAGE_NAME:${TAG#v}"$'\n'"$IMAGE_NAME:latest"
  export asset=relay-manager-linux-amd64.json
  curl() {
    [[ "$1" == --silent && "$3" == --output ]] || return 1
    if [[ ! -f created ]]; then
      printf 404
    else
      if [[ -f published ]]; then
        jq -cn --arg name "$asset" '{assets:[{name:$name}]}' > "$4"
      else
        printf '%s\n' '{"assets":[]}' > "$4"
      fi
      printf 200
    fi
  }
  docker() {
    case "$1 $2" in
      'image tag'|'pull --platform') : ;;
      'image push')
        printf 'push %s\n' "$3" >>operations
        printf '%s: digest: %s size: 1\n' "${3##*:}" "$DIGEST"
        ;;
      'image inspect') printf '%s\n' "$IMAGE_ID" ;;
      'buildx imagetools') printf '%s\n' "$DIGEST" ;;
      *) return 1 ;;
    esac
  }
  gh() {
    [[ "$1" == release ]] || return 1
    case "$2" in
      view)
        [[ -f created ]] || return 1
        if [[ "$*" == *--json* && -f published ]]; then printf '%s\n' "$asset"; fi
        ;;
      create|upload)
        [[ ! -e published ]] || return 1
        touch created
        cp -- "${!#}" published
        printf '%s\n' "$2" >> operations
        ;;
      download) cp -- published "${!#}" ;;
      edit) printf '%s\n' "$2" >>operations ;;
      *) return 1 ;;
    esac
  }
  export -f curl docker gh
  publish_release() {
    : > "$GITHUB_OUTPUT"
    bash image.sh || return 1
    grep -Fxq "release_digest=$DIGEST" "$GITHUB_OUTPUT" || return 1
    bash publish.sh
  }
  publish_release
  jq -e --arg image "ghcr.io/$GITHUB_REPOSITORY@$DIGEST" \
    '.schema == 1 and .version == "v0.22.0" and .image == $image' published >/dev/null
  publish_release
  expected="push $IMAGE_NAME:${TAG#v}"$'\n'"push $IMAGE_NAME:latest"$'\ncreate\nedit'
  [[ "$(cat operations)" == "$expected" ]]
  if DIGEST="sha256:$(printf '%064d' 2)" bash publish.sh 2>failure; then exit 1; fi
  grep -Fq 'Refusing to replace release manifest' failure
  [[ "$(cat operations)" == "$expected" ]]
  mv -- published saved-manifest
  if publish_release 2>failure; then exit 1; fi
  grep -Fq 'Existing release has no relay manager manifest' failure
  [[ ! -s "$GITHUB_OUTPUT" && ! -e published && "$(cat operations)" == "$expected" ]]
  # The attachment may also disappear between the image and release jobs.
  if bash publish.sh 2>failure; then exit 1; fi
  grep -Fq 'manual recovery required' failure
  [[ ! -e published && "$(cat operations)" == "$expected" ]]
  cp -- saved-manifest published
  publish_release
  [[ "$(cat operations)" == "$expected"$'\nedit' ]]
)
printf '%s\n' 'OK   release manifest idempotency, digest drift and recovery gates passed'
