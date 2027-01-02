# Development

Use the Go version in `go.mod` and the Node.js and npm versions pinned in
`package.json`. CI tool versions are defined in the workflows and the Makefile.

## Build and test

```bash
npm ci
npx --no-install playwright install chromium
npm run ui:build
make ci
git diff --check
```

On Linux, add `--with-deps` when installing Chromium if its system libraries are
missing. `make ci` includes Go, shell, and browser tests, linting, and the OpenAPI
contract check. Run `make test-shell` to check the installer, upgrade, and
uninstall scripts separately.

GitHub CI runs `npm audit --audit-level=high` before installing frontend
dependencies. High and Critical findings fail the job. Run the same command
locally to check the lockfile.

Edit the frontend in `web/` and regenerate the assets embedded in the Go binary
with `npm run ui:build`.

Use the shared controls in `web/src/ui.tsx`: `SelectField` provides themed menus
anchored to their fields; `ChoiceGroup` exposes small sets of preference options.
Menus inside a dialog are portalled to that dialog's root, outside its scrolling
body. Preserve form field names, keyboard selection, focus return, and Escape
dismissal of one layer at a time. Keep the existing CSP unchanged.

## Run the UI locally

```bash
config_dir="$(mktemp -d "${TMPDIR:-/tmp}/awg-forge-dev.XXXXXX")" &&
CONFIG_DIR="$config_dir" \
WEBUI_HOST=127.0.0.1 \
WEBUI_PORT=51821 \
WEBUI_USERNAME=admin \
PASSWORD=test \
APPLY_CONFIG=false \
go run ./cmd/awg-forge serve
```

Open <http://127.0.0.1:51821> and sign in with `admin` / `test`. The temporary
directory isolates local test data and `APPLY_CONFIG=false` prevents changes
to the host's tunnels.

For live frontend changes, run `npm run ui:dev` and open
<http://127.0.0.1:51923/static/>. The dev server uses the local backend at
`127.0.0.1:51821` by default. Set `AWG_UI_BACKEND` if the backend uses another
address. If browser test ports are occupied, set `UI_TEST_PORT`.

## Release checks

```bash
make security
make docker-build
make docker-smoke IMAGE=awg-forge:local
make docker-runtime-smoke IMAGE=awg-forge:local
make docker-relay-smoke IMAGE=awg-forge:local
```

`make security-fast` runs a smaller set of scans for local iteration. The runtime
smoke test needs a Linux Docker engine with `/dev/net/tun`. It checks encrypted
IPv4 traffic for all supported profiles in an isolated Docker network. Verify
upgrades, rollbacks, and native VPN clients separately on a test deployment.

Prepare a reviewed candidate on a release branch and submit a PR to `master`.
Finalize the dated changelog section and OpenAPI version after deployment
validation. Create the signed version tag after the release commit is on `master`.

Tag CI checks ancestry and release notes. It builds the `linux/amd64` image on
Ubuntu 26.04, runs the Docker smoke tests and Trivy, and checks UDP relay
forwarding with the same image on Ubuntu 24.04. GitHub Release publication
depends on successful image publication.

### Recover a missing release manifest

If an existing GitHub Release lacks `relay-manager-linux-amd64.json`, a rerun
stops before pushing any image tags. If the attachment disappears after the
image check, the release job stops before editing the release.

1. Verify the signed tag and find the original successful image publication
   for that commit. Compare its recorded registry digest with the GHCR version
   tag (without the leading `v`) and verify the `linux/amd64` image ID against
   the tested image. Stop if the evidence is missing or any value differs.
2. Restore the original attachment from a trusted copy. If needed, reconstruct
   it from the verified digest using the same format as `release.yml`. Set
   `TAG` to the signed tag and `DIGEST` to the verified `sha256:…` value.

   ```bash
   asset=relay-manager-linux-amd64.json
   jq -cn --arg version "$TAG" --arg image "ghcr.io/astronaut808/awg-forge@$DIGEST" \
     '{schema:1,version:$version,image:$image}' > "$asset"
   gh release upload "$TAG" --repo astronaut808/AWG-Forge "$asset"
   ```

3. Rerun the release workflow for the same tag. It verifies the manifest,
   the built image and the remote version tag before updating the release notes.
