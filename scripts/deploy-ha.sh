#!/usr/bin/env bash
# Deploy the SurePet add-on to production Home Assistant, end to end.
#
#   scripts/deploy-ha.sh            # check, update, verify, refresh HA's update entity
#   scripts/deploy-ha.sh --check    # only run the pre-flight checks, change nothing
#
# Steps:
#   1. Pre-flight (local): clean tree, main pushed to origin, and the same
#      version in ha-addon/config.yaml, build.yaml and Dockerfile (APP_VERSION
#      busts the Docker cache of the GitHub source download; if it lags, the
#      add-on gets the new number but keeps the old code).
#   2. Supervisor: store reload, wait for the store to list the version, then
#      update. Skipped when that version is already installed.
#   3. Verify: installed version, add-on state "started", REST API answering.
#   4. Refresh HA's update entity. A CLI update does not tell HA core, so
#      Settings would keep offering the update you just installed, and
#      clicking it fails with Supervisor "No update available".
#
# Credentials come from the HA workspace .env (override with HA_ENV=path):
#   HA_PROD_URL, HA_PROD_TOKEN, HA_PROD_SSH_PASS
set -euo pipefail

SLUG="fe036eec_surepet-curfew"
UPDATE_ENTITY="update.surepet_per_cat_curfew_update"
HA_HOST="192.168.1.149"
HA_SSH_USER="hassio"
ADDON_API="http://${HA_HOST}:3000/api/status"
HA_ENV="${HA_ENV:-/Users/mackmood/HA/.env}"

REPO="$(cd "$(dirname "$0")/.." && pwd)"
CHECK_ONLY=false
[[ "${1:-}" == "--check" ]] && CHECK_ONLY=true

# git through the Command Line Tools: the Xcode shim fails on this Mac
git() { DEVELOPER_DIR=/Library/Developer/CommandLineTools command git -C "$REPO" "$@"; }

step() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
ok()   { printf '    \033[32mok\033[0m  %s\n' "$*"; }
die()  { printf '    \033[31mFAIL\033[0m %s\n' "$*" >&2; exit 1; }

# ── 1. Pre-flight ────────────────────────────────────────────────────────────
step "Pre-flight checks"

[[ -f "$HA_ENV" ]] || die "credentials file not found: $HA_ENV"
# Read just the three keys (no `source <(...)`: broken in macOS bash 3.2)
while IFS='=' read -r key value; do
  value="${value%$'\r'}"; value="${value#[\"\']}"; value="${value%[\"\']}"
  case "$key" in
    HA_PROD_URL|HA_PROD_TOKEN|HA_PROD_SSH_PASS) printf -v "$key" '%s' "$value" ;;
  esac
done < <(grep -E '^(HA_PROD_URL|HA_PROD_TOKEN|HA_PROD_SSH_PASS)=' "$HA_ENV")
for v in HA_PROD_URL HA_PROD_TOKEN HA_PROD_SSH_PASS; do
  [[ -n "${!v:-}" ]] || die "$v missing from $HA_ENV"
done
ok "credentials loaded from $HA_ENV"

for tool in sshpass curl python3; do
  command -v "$tool" >/dev/null || die "$tool not installed"
done

[[ -z "$(git status --porcelain -- src public ha-addon package.json package-lock.json)" ]] \
  || die "uncommitted changes in src/, public/, ha-addon/ or package files — commit them first"
ok "working tree clean"

[[ "$(git rev-parse --abbrev-ref HEAD)" == "main" ]] || die "not on main (the add-on builds from main)"
git fetch -q origin main
[[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] \
  || die "main is not identical to origin/main — push first (the Supervisor builds from GitHub)"
ok "main pushed to origin"

VERSION="$(sed -nE 's/^version: "([^"]+)".*/\1/p' "$REPO/ha-addon/config.yaml")"
BUILD_V="$(sed -nE 's/^ *APP_VERSION: "([^"]+)".*/\1/p' "$REPO/ha-addon/build.yaml")"
DOCKER_V="$(sed -nE 's/^ARG APP_VERSION=(.+)$/\1/p' "$REPO/ha-addon/Dockerfile")"
[[ -n "$VERSION" ]] || die "no version in ha-addon/config.yaml"
[[ "$BUILD_V" == "$VERSION" && "$DOCKER_V" == "$VERSION" ]] \
  || die "versions differ: config.yaml $VERSION, build.yaml $BUILD_V, Dockerfile $DOCKER_V"
ok "version $VERSION in config.yaml, build.yaml and Dockerfile"

# Run a command in the HA SSH add-on with Supervisor access
ha_ssh() {
  sshpass -p "$HA_PROD_SSH_PASS" ssh -o StrictHostKeyChecking=no -o ConnectTimeout=10 \
    "${HA_SSH_USER}@${HA_HOST}" \
    "export SUPERVISOR_TOKEN=\$(sudo cat /run/s6/container_environment/SUPERVISOR_TOKEN); $1"
}
addon_field() { # addon_field <info text> <field>
  printf '%s\n' "$1" | sed -nE "s/^$2: \"?([^\"]*)\"?\$/\1/p" | head -1
}

INFO="$(ha_ssh "ha apps info $SLUG")" || die "cannot reach the Supervisor over SSH"
INSTALLED="$(addon_field "$INFO" version)"
ok "Supervisor reachable, installed version $INSTALLED"

if $CHECK_ONLY; then
  step "Check only — nothing changed"
  echo "    would deploy $VERSION (installed: $INSTALLED)"
  exit 0
fi

# ── 2. Update via the Supervisor ─────────────────────────────────────────────
if [[ "$INSTALLED" == "$VERSION" ]]; then
  step "Version $VERSION already installed — skipping the update"
else
  step "Updating $INSTALLED → $VERSION"
  LATEST=""
  for _ in 1 2 3 4 5 6; do
    ha_ssh "ha store reload" >/dev/null
    LATEST="$(addon_field "$(ha_ssh "ha apps info $SLUG")" version_latest)"
    [[ "$LATEST" == "$VERSION" ]] && break
    sleep 5
  done
  [[ "$LATEST" == "$VERSION" ]] || die "store still lists $LATEST, not $VERSION (pushed to GitHub?)"
  ok "store lists $VERSION"
  ha_ssh "ha apps update $SLUG" >/dev/null || die "ha apps update failed — see: ha supervisor logs"
  ok "update finished"
fi

# ── 3. Verify ────────────────────────────────────────────────────────────────
step "Verifying"
INFO="$(ha_ssh "ha apps info $SLUG")"
[[ "$(addon_field "$INFO" version)" == "$VERSION" ]] || die "Supervisor reports $(addon_field "$INFO" version), expected $VERSION"
[[ "$(addon_field "$INFO" state)" == "started" ]] || die "add-on state is $(addon_field "$INFO" state), expected started"
ok "Supervisor: $VERSION, started"

API_OK=false
for _ in $(seq 1 12); do
  if curl -fsS -o /dev/null --max-time 5 "$ADDON_API"; then API_OK=true; break; fi
  sleep 5
done
$API_OK || die "add-on API $ADDON_API not answering after 60 s"
ok "add-on API answering"

# ── 4. Refresh HA's update entity ────────────────────────────────────────────
step "Refreshing $UPDATE_ENTITY"
curl -fsS -o /dev/null --max-time 15 -X POST \
  -H "Authorization: Bearer $HA_PROD_TOKEN" -H "Content-Type: application/json" \
  -d "{\"entity_id\": \"$UPDATE_ENTITY\"}" \
  "$HA_PROD_URL/api/services/homeassistant/update_entity" \
  || die "update_entity call failed"

STATE=""; SEEN=""
for _ in $(seq 1 24); do
  read -r STATE SEEN < <(curl -fsS --max-time 10 -H "Authorization: Bearer $HA_PROD_TOKEN" \
    "$HA_PROD_URL/api/states/$UPDATE_ENTITY" |
    python3 -c 'import json,sys; s=json.load(sys.stdin); print(s["state"], s["attributes"].get("installed_version"))')
  [[ "$STATE" == "off" && "$SEEN" == "$VERSION" ]] && break
  sleep 5
done
[[ "$STATE" == "off" && "$SEEN" == "$VERSION" ]] \
  || die "$UPDATE_ENTITY still reads state=$STATE installed=$SEEN after 2 min"
ok "HA Settings shows $VERSION installed, no update pending"

step "Deployed SurePet $VERSION"
