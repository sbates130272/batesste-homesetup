#!/usr/bin/env bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Deploy the version-controlled parts of the Hermes setup on snoc-beelink.
#
# Hermes owns its own install: ~/.hermes is created by the installer, and
# `hermes update` rewrites config.yaml and regenerates the systemd units.
# So this does not manage the installation, it re-asserts the handful of
# decisions that live in this repo on top of whatever the installer left:
# the model routing, the MCP servers, the gateway's listeners and plugins,
# the credential sync, and the health scripts.
#
# Everything it does is idempotent. Run it after `hermes update`, after a
# Lemonade key rotation, and after editing models.yaml.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HERMES_HOME="${HERMES_HOME:-$HOME/.hermes}"
WORKSPACE_SCRIPTS="${WORKSPACE_SCRIPTS:-$HERMES_HOME/workspace/scripts}"
# Only the gateway. It has served the dashboard on 9119 itself since
# `hermes gateway migrate --backends` (2026-12-06); the separate
# hermes-dashboard unit and its drop-in were removed on 2026-12-10, and
# hermes-webui was retired the same month.
UNITS=(hermes-gateway)

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--skip-key] [--no-restart]

Re-assert this repo's Hermes configuration on the local machine:
model routing from models.yaml, the MCP servers from mcp.yaml, the
computer-use, approval, voice and gateway overlays, the credential sync,
and the health scripts.

Options:
  --dry-run     Show what would change without writing anything.
  --skip-key    Do not read or write ~/.hermes/.env: no credential sync
                and no environment check. Use when the dotfiles git-crypt
                is locked and the existing key still works.
  --no-restart  Leave the units running the old config.
  -h, --help    Show this help message.
EOF
    exit 0
}

DRY_RUN=false
SKIP_KEY=false
RESTART=true

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)    DRY_RUN=true;  shift ;;
        --skip-key)   SKIP_KEY=true; shift ;;
        --no-restart) RESTART=false; shift ;;
        -h|--help)    usage ;;
        *) echo "Error: unknown option '$1'" >&2; usage ;;
    esac
done

run() {
    if $DRY_RUN; then echo "[dry-run] $*"; else "$@"; fi
}

if [[ ! -d "${HERMES_HOME}" ]]; then
    echo "Error: ${HERMES_HOME} does not exist -- Hermes is not installed here." >&2
    echo "Install it first (see README.md), then re-run this script." >&2
    exit 1
fi

echo "==> Hermes version"
# The launcher the unit starts, not the checkout's venv: that venv is a
# stale interpreter Hermes no longer runs on.
HERMES_BIN="${HERMES_HOME}/hermes-agent/.hermes/bin/hermes"
"${HERMES_BIN}" --version 2>/dev/null | sed 's/^/    /' || echo "    (could not read version)"

# ~/.hermes/.env is the third copy of the Lemonade key, after snoc-strix and
# ~/.secrets.env, and the second copy of the GitHub PAT after the dotfiles.
# Re-syncing on every deploy is what keeps them from drifting apart the way
# the Lemonade key did in September 2026 and the PAT did silently before that.
if $SKIP_KEY; then
    echo "==> Skipping credential sync (--skip-key)"
else
    echo "==> Syncing credentials from the dotfiles..."
    if $DRY_RUN; then
        "${SCRIPT_DIR}/sync-secrets.sh" --dry-run | sed 's/^/    /'
    else
        "${SCRIPT_DIR}/sync-secrets.sh" | sed 's/^/    /'
    fi

    # Names only. Not a reason to stop a dry run: the point of one is to
    # see everything that is wrong, and this is one more line of it.
    echo "==> Checking the environment Hermes reads..."
    ENV_OK=true
    "${SCRIPT_DIR}/check-env.sh" | sed 's/^/    /' || ENV_OK=false
fi

echo "==> Applying the config overlays..."
if $DRY_RUN; then
    "${SCRIPT_DIR}/apply-model-config.py" --dry-run | sed 's/^/    /'
else
    "${SCRIPT_DIR}/apply-model-config.py" | sed 's/^/    /'
fi

# The agent calls these by absolute path from cron jobs and from chat, so
# they have to exist under the workspace regardless of where this repo is
# checked out.
echo "==> Installing workspace health scripts..."
run mkdir -p "${WORKSPACE_SCRIPTS}"
for f in "${SCRIPT_DIR}"/scripts/*.sh; do
    [[ -f "$f" ]] || continue
    name="$(basename "$f")"
    if cmp -s "$f" "${WORKSPACE_SCRIPTS}/${name}"; then
        echo "    ${name} (unchanged)"
        continue
    fi
    echo "    ${name}"
    run install -m 0755 "$f" "${WORKSPACE_SCRIPTS}/${name}"
done

# The rooms and devices the agent is told about, generated from
# ../house/inventory.yaml. Installed into the skill that already holds
# the service map; the skill itself lives only on this box.
HOUSE_MD="${SCRIPT_DIR}/../house/generated/house.md"
SKILL_REFS="${HERMES_HOME}/skills/custom/homesetup-reference/references"
if [[ -f "${HOUSE_MD}" && -d "${SKILL_REFS}" ]]; then
    echo "==> Installing the house reference..."
    if cmp -s "${HOUSE_MD}" "${SKILL_REFS}/house.md"; then
        echo "    house.md (unchanged)"
    else
        echo "    house.md"
        run install -m 0644 "${HOUSE_MD}" "${SKILL_REFS}/house.md"
    fi
fi

if $DRY_RUN; then
    echo "==> Dry run complete. Nothing was written."
    exit 0
fi

if $RESTART; then
    echo "==> Restarting units..."
    run systemctl --user restart "${UNITS[@]}"
    # The unit is active well before it listens. Half a minute is normal;
    # a fixed short sleep here used to read as a failure.
    echo -n "    waiting for the dashboard on 127.0.0.1:9119"
    for _ in $(seq 1 45); do
        code=$(curl -s --noproxy '*' -m 3 -o /dev/null -w '%{http_code}' \
            http://127.0.0.1:9119/api/status 2>/dev/null) || true
        [[ "${code}" == "200" ]] && break
        echo -n "."; sleep 2
    done
    echo " HTTP ${code:-000}"
fi

echo "==> Verifying..."
STATUS=0
for unit in "${UNITS[@]}"; do
    state=$(systemctl --user is-active "${unit}" || true)
    echo "    ${unit}: ${state}"
    [[ "${state}" == "active" ]] || STATUS=1
done

code=$(curl -s --noproxy '*' -m 5 -o /dev/null -w '%{http_code}' \
    http://127.0.0.1:9119/api/status 2>/dev/null) || true
echo "    dashboard on 127.0.0.1:9119: HTTP ${code:-000}"
[[ "${code}" == "200" ]] || STATUS=1

# The service URL is the documented ingress: gateway.yaml's webapp.public_url
# (https://hermes.fold-leaffish.ts.net), which svc:hermes proxies to
# 127.0.0.1:9119. The listener answers only the hostname public_url declares
# and tailscale serve forwards the Host header unchanged, so a public_url
# that drifts away from the serve entry 400s here while the loopback check
# above stays green. Override with HERMES_WEBAPP_SERVICE_URL.
SERVICE_URL="${HERMES_WEBAPP_SERVICE_URL:-https://hermes.fold-leaffish.ts.net}"
code=$(curl -s --noproxy '*' -m 8 -o /dev/null -w '%{http_code}' \
    "${SERVICE_URL}/api/status" 2>/dev/null) || true
echo "    service URL ${SERVICE_URL}/api/status: HTTP ${code:-000}"
if [[ "${code}" != "200" ]]; then
    echo "    (check that 'tailscale serve status' svc:hermes and webapp.public_url name the same host)"
    STATUS=1
fi

if ! ${ENV_OK:-true}; then
    echo "    environment: required variables are missing (see above)"
    STATUS=1
fi

# The health check is the real verification: a unit can be active while
# every model call it makes comes back 401.
if ! "${SCRIPT_DIR}/scripts/lemonade_health.sh" | sed 's/^/    /'; then
    STATUS=1
fi

# The fallback chain is a decision this repo owns (models.yaml), and a
# config rewrite can drop it -- `hermes fallback check` alone exits 0 on an
# empty chain, so fallback_check.sh asserts it is present AND ready.
if ! "${SCRIPT_DIR}/scripts/fallback_check.sh" | sed 's/^/    /'; then
    STATUS=1
fi

if [[ ${STATUS} -ne 0 ]]; then
    echo "==> Deploy finished with failures. Check:"
    echo "    journalctl --user -u hermes-gateway -n 50"
    exit 1
fi

echo "==> Done. Verify a real turn with:"
echo "    hermes -z 'Reply with exactly: ROUTING OK'"
