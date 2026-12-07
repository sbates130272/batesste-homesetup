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
# the model routing, the dashboard bind address, the credential sync, and
# the health scripts.
#
# Everything it does is idempotent. Run it after `hermes update`, after a
# Lemonade key rotation, and after editing models.yaml.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HERMES_HOME="${HERMES_HOME:-$HOME/.hermes}"
UNIT_DIR="${UNIT_DIR:-$HOME/.config/systemd/user}"
WORKSPACE_SCRIPTS="${WORKSPACE_SCRIPTS:-$HERMES_HOME/workspace/scripts}"
# Only the gateway. `hermes gateway migrate --backends` (2026-12-06) moved
# port 9119 into the gateway process and left hermes-dashboard.service
# disabled behind a hermes-migrated.conf drop-in; started now it exits 78,
# so restarting it from here turned every deploy into a reported failure.
# Its loopback drop-in under systemd/user/ is still installed, and matters
# again only after `hermes gateway migrate --backends --restore`.
# hermes-webui was retired in the same week in favour of that dashboard.
UNITS=(hermes-gateway)

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--skip-key] [--no-restart]

Re-assert this repo's Hermes configuration on the local machine:
model routing from models.yaml, the MCP servers from mcp.yaml, the
computer-use and Bot Screen settings, the credential sync, and the
health scripts.

Options:
  --dry-run     Show what would change without writing anything.
  --skip-key    Do not touch ~/.hermes/.env. Use when the dotfiles
                git-crypt is locked and the existing key still works.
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
"${HERMES_HOME}/hermes-agent/venv/bin/python" -m hermes_cli.main --version 2>/dev/null \
    | sed 's/^/    /' || echo "    (could not read version)"

# What lives under systemd/user/ is drop-ins over units the Hermes
# installer generates, which survive it regenerating them. A whole
# *.service file would be installed and enabled too; there are none since
# hermes-webui was retired.
echo "==> Installing systemd units and drop-ins..."
UNIT_CHANGED=false
while IFS= read -r -d '' src; do
    rel="${src#"${SCRIPT_DIR}"/systemd/user/}"
    dst="${UNIT_DIR}/${rel}"
    if cmp -s "$src" "$dst"; then
        echo "    ${rel} (unchanged)"
        continue
    fi
    echo "    ${rel}"
    run mkdir -p "$(dirname "$dst")"
    run cp "$src" "$dst"
    UNIT_CHANGED=true
done < <(find "${SCRIPT_DIR}/systemd/user" -type f \( -name '*.conf' -o -name '*.service' \) -print0)

if $UNIT_CHANGED; then
    run systemctl --user daemon-reload
fi

# A unit copied in is not a unit that starts at boot. Idempotent, and quiet
# on the units that are already enabled.
for unit in "${UNITS[@]}"; do
    [[ -f "${SCRIPT_DIR}/systemd/user/${unit}.service" ]] || continue
    if [[ "$(systemctl --user is-enabled "${unit}" 2>/dev/null)" == "enabled" ]]; then
        echo "    ${unit} (already enabled)"
    else
        run systemctl --user enable "${unit}"
    fi
done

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
fi

echo "==> Applying model routing from models.yaml..."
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

if $DRY_RUN; then
    echo "==> Dry run complete. Nothing was written."
    exit 0
fi

if $RESTART; then
    echo "==> Restarting units..."
    run systemctl --user restart "${UNITS[@]}"
    sleep 5
fi

echo "==> Verifying..."
STATUS=0
for unit in "${UNITS[@]}"; do
    state=$(systemctl --user is-active "${unit}" || true)
    echo "    ${unit}: ${state}"
    [[ "${state}" == "active" ]] || STATUS=1
done

# The health check is the real verification: a unit can be active while
# every model call it makes comes back 401.
if ! "${SCRIPT_DIR}/scripts/lemonade_health.sh" | sed 's/^/    /'; then
    STATUS=1
fi

if [[ ${STATUS} -ne 0 ]]; then
    echo "==> Deploy finished with failures. Check:"
    echo "    journalctl --user -u hermes-gateway -n 50"
    exit 1
fi

echo "==> Done. Verify a real turn with:"
echo "    hermes -z 'Reply with exactly: ROUTING OK'"
