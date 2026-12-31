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
# the model routing, the MCP servers, the gateway's listeners, that old
# sessions are not deleted, the plugins each agent needs, the skills each
# agent needs, what each agent is for and is called, the credential sync,
# the health scripts, and the dashboard's tailscale serve entry.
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
                        [--profile NAME | --profile-all]

Re-assert this repo's Hermes configuration on the local machine:
model routing from models.yaml, the MCP servers from mcp.yaml, the
computer-use, approval, voice, gateway and sessions overlays, the plugins
each agent needs from plugins.yaml, the skills each agent needs from
skills/, the agents' descriptions and names from agents.yaml, the
credential sync, the health scripts, and the dashboard's tailscale serve
entry.

Options:
  --dry-run     Show what would change without writing anything.
  --skip-key    Do not read or write ~/.hermes/.env: no credential sync
                and no environment check. Use when the dotfiles git-crypt
                is locked and the existing key still works.
  --no-restart  Leave the units running the old config.
  --profile NAME
                Provision one bot-fleet profile -- \`hermes profile create\`
                for the skeleton, then this repo's routing on top. NAME must
                be declared in models.yaml profile_overrides.
  --profile-all
                The same for every profile profile_overrides declares.
  -h, --help    Show this help message.
EOF
    exit "${1:-0}"
}

DRY_RUN=false
SKIP_KEY=false
RESTART=true
PROFILE_NAME=""
PROFILE_ALL=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)    DRY_RUN=true;  shift ;;
        --skip-key)   SKIP_KEY=true;  shift ;;
        --no-restart) RESTART=false;  shift ;;
        --profile)
            [[ $# -ge 2 ]] || { echo "Error: --profile needs a name" >&2; exit 1; }
            PROFILE_NAME="$2"; shift 2 ;;
        --profile-all) PROFILE_ALL=true; shift ;;
        -h|--help)    usage ;;
        *) echo "Error: unknown option '$1'" >&2; usage 2 >&2 ;;
    esac
done

run() {
    if $DRY_RUN; then echo "[dry-run] $*"; else "$@"; fi
}

# Every file this script replaces is kept first, the way the config and
# .env writers already do. The agent edits its workspace scripts and
# plugins in place; without this a deploy would overwrite such an edit
# with the repo copy and leave nothing to compare against.
BACKUP_ROOT="${HERMES_HOME}/backups/deploy/$(date +%Y%m%d-%H%M%S)"
install_file() {  # install_file <mode> <src> <dst>
    local mode="$1" src="$2" dst="$3" name kept
    name="$(basename "$dst")"
    if cmp -s "$src" "$dst"; then
        echo "    ${name} (unchanged)"
        return 0
    fi
    if [[ -e "$dst" ]]; then
        kept="${BACKUP_ROOT}/${dst#"${HERMES_HOME}"/}"
        echo "    ${name} (replaced; previous copy: ${kept})"
        run mkdir -p "$(dirname "$kept")"
        run cp -p "$dst" "$kept"
    else
        echo "    ${name}"
    fi
    run install -m "$mode" "$src" "$dst"
}

# Copy one skill tree (SKILL.md, scripts/, references/) from the repo into
# an agent's tree, keeping the modes the repo declares: anything under
# scripts/ is executable, everything else is not. Used for the default
# agent and for every profile, which each load skills only from their own.
mirror_skill_tree() {  # mirror_skill_tree <src-dir> <dst-dir>
    local src="$1" dst="$2" f rel mode
    while IFS= read -r f; do
        rel="${f#"${src}"/}"
        case "${rel}" in
            scripts/*) mode=0755 ;;
            *)         mode=0644 ;;
        esac
        run mkdir -p "$(dirname "${dst}/${rel}")"
        install_file "${mode}" "${f}" "${dst}/${rel}"
    done < <(find "${src}" -type f -not -path '*__pycache__*' | sort)
}

# The agents the plugin check covers: the default one, then every profile
# models.yaml declares that is provisioned here. check-plugins.py owns
# that definition, so the listings collected below are for the same agents
# it checks.
agent_names() {
    "${SCRIPT_DIR}/check-plugins.py" --home "${HERMES_HOME}" --agents
}

# Every agent's plugins against plugins.yaml. Read-only. check-plugins.py
# works from files; what Hermes itself reports for each agent is added so
# that a plugin the config enables but Hermes does not list fails too.
# Returns non-zero if a needed plugin is missing or off.
check_plugins() {
    local name names file rc=0 args=()
    names="$(agent_names)" || { echo "    could not list the agents" >&2; return 1; }
    LISTINGS="$(mktemp -d)"
    while IFS= read -r name; do
        [[ -n "${name}" ]] || continue
        file="${LISTINGS}/${name}.json"
        # Always by name, the default agent too: a bare `hermes` follows
        # whatever `hermes profile use` last set.
        "${HERMES_BIN}" -p "${name}" plugins list --json > "${file}" 2>/dev/null < /dev/null || true
        args+=(--list-json "${name}=${file}")
    done <<<"${names}"
    "${SCRIPT_DIR}/check-plugins.py" --home "${HERMES_HOME}" "${args[@]}" | sed 's/^/    /' || rc=1
    rm -rf "${LISTINGS}"
    LISTINGS=""
    return "${rc}"
}
# An interrupted deploy must not leave the listings behind.
LISTINGS=""
trap '[[ -z "${LISTINGS}" ]] || rm -rf "${LISTINGS}"' EXIT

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

# Bot fleet: the profiles models.yaml profile_overrides declares.
# `hermes profile create` provisions the skeleton (SOUL.md, skills,
# identity, a wrapper script); apply-model-config.py below asserts this
# repo's routing onto it. A plain deploy touches only profiles that
# already exist -- provisioning is opt-in, and an undeclared name is
# refused: an unrouted profile is how a second resident model appears.
fleet_names() {
    python3 - "${SCRIPT_DIR}/models.yaml" <<'PY'
import sys, yaml
with open(sys.argv[1]) as f:
    doc = yaml.safe_load(f) or {}
for name in doc.get("profile_overrides") or {}:
    if name != "default":  # reserved: the main agent, routed by the model block
        print(name)
PY
}

profile_declared() {
    python3 - "${SCRIPT_DIR}/models.yaml" "$1" <<'PY'
import sys, yaml
with open(sys.argv[1]) as f:
    doc = yaml.safe_load(f) or {}
sys.exit(0 if sys.argv[2] in (doc.get("profile_overrides") or {}) else 1)
PY
}

if [[ -n "$PROFILE_NAME" || "$PROFILE_ALL" == true ]]; then
    if $PROFILE_ALL; then
        mapfile -t fleet < <(fleet_names)
    else
        profile_declared "$PROFILE_NAME" || {
            echo "Error: '$PROFILE_NAME' is not declared in models.yaml profile_overrides." >&2
            echo "       Declare it there first -- routing is not optional." >&2
            exit 1
        }
        fleet=("$PROFILE_NAME")
    fi
    echo "==> Ensuring the fleet profiles exist: ${fleet[*]}"
    for name in ${fleet[@]+"${fleet[@]}"}; do
        if [[ -f "${HERMES_HOME}/profiles/${name}/config.yaml" ]]; then
            echo "    ${name} (already provisioned)"
            continue
        fi
        echo "    ${name}: hermes profile create"
        run "${HERMES_BIN}" profile create "$name"
    done
fi

echo "==> Applying the config overlays..."
# The same home the plugin copy and the plugin check use below.
APPLY_ARGS=(--config "${HERMES_HOME}/config.yaml" --profiles "${HERMES_HOME}/profiles")
[[ -z "$PROFILE_NAME" ]] || APPLY_ARGS+=(--profile "$PROFILE_NAME")
if $DRY_RUN; then
    "${SCRIPT_DIR}/apply-model-config.py" --dry-run ${APPLY_ARGS[@]+"${APPLY_ARGS[@]}"} | sed 's/^/    /'
else
    "${SCRIPT_DIR}/apply-model-config.py" ${APPLY_ARGS[@]+"${APPLY_ARGS[@]}"} | sed 's/^/    /'
fi

# What each agent is for and what it is called (agents.yaml), which
# models read to route work, and a first look for an agent that has none.
# `hermes profile create` writes none of it, so this comes after the
# profiles above exist. A look that was set in an app is left alone.
# Nothing here needs the restart: Hermes reads a profile.yaml again
# whenever the file changes.
echo "==> Applying the agents' descriptions, names and looks..."
if $DRY_RUN; then
    "${SCRIPT_DIR}/apply-agents.py" --home "${HERMES_HOME}" --dry-run | sed 's/^/    /'
else
    "${SCRIPT_DIR}/apply-agents.py" --home "${HERMES_HOME}" | sed 's/^/    /'
fi

# The agent calls these by absolute path from cron jobs and from chat, so
# they have to exist under the workspace regardless of where this repo is
# checked out.
echo "==> Installing workspace health scripts..."
run mkdir -p "${WORKSPACE_SCRIPTS}"
for f in "${SCRIPT_DIR}"/scripts/*.sh; do
    [[ -f "$f" ]] || continue
    install_file 0755 "$f" "${WORKSPACE_SCRIPTS}/$(basename "$f")"
done

# The plugins whose source is in plugins/ here (plugins.yaml, source:
# local), copied into the plugins/ directory of every agent that needs
# them -- each agent, the default one and every profile, loads plugins
# from its own. Hermes cannot restore these from a catalog. plugins.yaml
# keeps them in each agent's plugins.enabled; this keeps their files.
# (~/.hermes/skills/session-title-clamp is an abandoned first draft of
# one of them that nothing loads.)
echo "==> Installing the plugins this repo carries..."
local_targets="$("${SCRIPT_DIR}/check-plugins.py" --home "${HERMES_HOME}" --local-targets)"
while IFS=$'\t' read -r key src dst; do
    [[ -n "${key}" ]] || continue
    echo "    ${key} -> ${dst}"
    run mkdir -p "${dst}"
    for f in "${src}"/*; do
        [[ -f "$f" ]] || continue
        install_file 0644 "$f" "${dst}/$(basename "$f")"
    done
done <<<"${local_targets}"

# The skills this repo carries (skills/<category>/<skill>/), installed
# into the default agent's tree and mirrored into every profile's. A
# profile agent loads skills only from its own tree
# (~/.hermes/profiles/<name>/skills/, category-first) and never sees
# ~/.hermes/skills/, so a skill only the default agent has is invisible
# to the fleet: the rocm-bake review runs on the coder and homelab
# agents, and a profile that cannot see the skill cannot do the job.
# The repo copy is the source of truth; a hand-copied profile skill
# drifts and silently goes missing on a profile rebuild.
echo "==> Installing the skills this repo carries..."
for skill_src in "${SCRIPT_DIR}"/skills/*/*/; do
    [[ -d "${skill_src}" ]] || continue
    skill_rel="${skill_src#"${SCRIPT_DIR}"/skills/}"
    skill_rel="${skill_rel%/}"
    echo "    ${skill_rel} -> default agent"
    mirror_skill_tree "${skill_src%/}" "${HERMES_HOME}/skills/${skill_rel}"
    prof_base="${HERMES_HOME}/profiles"
    if [[ -d "${prof_base}" ]]; then
        shopt -s nullglob
        for profile_home in "${prof_base}"/*/; do
            profile="$(basename "${profile_home}")"
            [[ -d "${profile_home}skills" ]] || continue
            echo "    ${skill_rel} -> ${profile}"
            mirror_skill_tree "${skill_src%/}" "${profile_home}skills/${skill_rel}"
        done
        shopt -u nullglob
    fi
done

# The skills from ~/.batesste-dotfiles that Hermes should also see:
# - vendor/amd-skills/skills/ (37 AMD skills, git submodule)
# - claude/.claude/skills/ (make-powerpoint + converted Claude commands)
# These are external_dirs in config.yaml, not mirrored into ~/.hermes/skills/.
DOTFILES_SKILLS=(
    "${HOME}/.batesste-dotfiles/vendor/amd-skills/skills"
    "${HOME}/.batesste-dotfiles/claude/.claude/skills"
)
echo "==> Checking external skill directories..."
for ext_dir in "${DOTFILES_SKILLS[@]}"; do
    if [[ -d "${ext_dir}" ]]; then
        echo "    ${ext_dir} (present)"
    else
        echo "    ${ext_dir} (missing, will be skipped by Hermes)"
    fi
done

# The rooms and devices the agent is told about, generated from
# ../house/inventory.yaml. Installed into the skill that already holds
# the service map; the skill itself lives only on this box.
HOUSE_MD="${SCRIPT_DIR}/../house/generated/house.md"
SKILL_REFS="${HERMES_HOME}/skills/custom/homesetup-reference/references"
if [[ -f "${HOUSE_MD}" && -d "${SKILL_REFS}" ]]; then
    echo "==> Installing the house reference..."
    install_file 0644 "${HOUSE_MD}" "${SKILL_REFS}/house.md"
fi

# The dashboard's way into the tailnet: svc:hermes, a Tailscale service
# with its own virtual IP and the name hermes.fold-leaffish.ts.net,
# pointed straight at the gateway on 127.0.0.1:9119. webapp.public_url
# in gateway.yaml is that same name, and it has to be: the Host guard
# (GHSA-ppp5-vxwm-4cf7) accepts loopback and the public_url hostname and
# nothing else, so no other tailnet name reaches the dashboard and no
# proxy is needed to rewrite one. The service resource itself is defined
# in the tailnet (admin console), which this cannot create.
echo "==> Asserting the tailscale serve entry..."
svc_hermes="$(tailscale serve get-config --service=svc:hermes 2>/dev/null || true)"
if grep -q "127.0.0.1:9119" <<<"${svc_hermes}"; then
    echo "    svc:hermes (present)"
else
    echo "    svc:hermes: pointing at the gateway"
    # The CLI form, not `set-config`: set-config infers the serve scheme
    # from the target and refuses an http target on 443 ("already
    # serving https"). --bg is the default when --service is set.
    if ! run tailscale serve --service=svc:hermes --https=443 http://127.0.0.1:9119; then
        echo "    svc:hermes: FAILED -- the service resource may not exist in"
        echo "    this tailnet. Create a service named 'hermes' in the Tailscale"
        echo "    admin console (Services), then re-run this deploy."
        SERVE_OK=false
    fi
fi

# The homelan machines the agent can SSH to: snoc-strix (primary inference),
# snoc-shannon (macOS), snoc-thinkstation (ROCm/QEMU). Registered in Hermes'
# machine registry so the agent can reach them via device="<label>" in tools.
# Idempotent: checks if each machine exists before adding.
echo "==> Registering homelan machines..."
if $DRY_RUN; then
    "${SCRIPT_DIR}/scripts/register_machines.sh" --dry-run | sed 's/^/    /'
else
    "${SCRIPT_DIR}/scripts/register_machines.sh" | sed 's/^/    /'
fi

# Wire argcomplete into hermes for shell completion. Idempotent: safe to run
# multiple times. Requires activate-global-python-argcomplete in the shell.
echo "==> Setting up argcomplete for hermes..."
if $DRY_RUN; then
    echo "[dry-run] ${SCRIPT_DIR}/scripts/setup_argcomplete.sh"
else
    "${SCRIPT_DIR}/scripts/setup_argcomplete.sh" | sed 's/^/    /'
fi

if $DRY_RUN; then
    # As things stand now, before anything a real deploy would change: a
    # name missing from plugins.enabled, or a missing plugin this repo
    # carries, is one the deploy is about to restore. A missing catalog
    # plugin is not: it has to be installed by hand with the command shown.
    echo "==> Plugins, as they are now..."
    check_plugins || true
    # The same for the kanban dispatcher: the gateway that is up now,
    # against the config before the apply above. Read-only.
    echo "==> Kanban dispatcher, as it is now..."
    "${SCRIPT_DIR}/scripts/kanban_dispatcher_check.sh" | sed 's/^/    /' || true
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

# SSH fleet coverage: the desktop app's SSH connections bind every
# single-use ticket to one agent, and the gateway refuses agents it
# does not serve (profile_not_served). One gateway serving the whole
# fleet is what keeps every profile reachable over SSH, so assert it
# where a deploy can still fail: an unserved profile is a silent
# regression for SSH clients. Read-only; never mints a ticket.
echo "    gateway serves the fleet:"
mapfile -t served_check < <(fleet_names)
if "${SCRIPT_DIR}/scripts/gateway_fleet_check.sh" default ${served_check[@]+"${served_check[@]}"} | sed 's/^/      /'; then
    :
else
    STATUS=1
fi

code=$(curl -s --noproxy '*' -m 5 -o /dev/null -w '%{http_code}' \
    http://127.0.0.1:9119/api/status 2>/dev/null) || true
echo "    dashboard on 127.0.0.1:9119: HTTP ${code:-000}"
[[ "${code}" == "200" ]] || STATUS=1

if ! ${ENV_OK:-true}; then
    echo "    environment: required variables are missing (see above)"
    STATUS=1
fi

if ! ${SERVE_OK:-true}; then
    echo "    tailscale serve: not fully asserted (see above)"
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

# The delegation routes are a decision this repo owns too (models.yaml,
# delegation.backends), and the rewrite that dropped fallback_providers
# once can drop them the same way. Assert they are in the live config,
# not merely written by the apply above.
if ! python3 - "${HERMES_HOME}/config.yaml" <<'PY'
import sys, yaml
c = yaml.safe_load(open(sys.argv[1])) or {}
d = c.get("delegation") or {}
routes = {o.get("name")
          for o in ((d.get("backends") or {}).get("model_map") or {}).get("options") or []}
sys.exit(0 if d.get("backend") == "model_map" and {"fast", "code"} <= routes else 1)
PY
then
    echo "    delegation routes: backend or fast/code missing from the live config"
    STATUS=1
fi

# The plugins are the other thing a rewrite drops without a word: for a
# plugin installed from the catalog or from this folder, plugins.enabled
# in the agent's config.yaml is all that makes it load. Every agent is
# checked against plugins.yaml, from its files and from what Hermes
# itself reports.
if ! check_plugins; then
    STATUS=1
fi

# The descriptions are prompt text, and one click on the Kanban panel's
# "Auto" button replaces one with a generated text. A description or a
# display name that is not agents.yaml's fails here; a look changed in an
# app is only noted.
if ! "${SCRIPT_DIR}/apply-agents.py" --home "${HERMES_HOME}" --check | sed 's/^/    /'; then
    STATUS=1
fi

# The kanban dispatcher runs inside the gateway (models.yaml, kanban),
# and a gateway with it switched off is active and serves the dashboard
# like any other, while every task waits in `ready`. Nothing is started
# for this: `hermes kanban daemon` is the deprecated standalone form, and
# one found running beside the gateway fails the deploy, because the two
# race for claims and only its owner can say whether to stop it. The
# wait is for a gateway restarted above, which answers on 9119 before it
# starts the dispatcher.
dispatcher_wait=()
if $RESTART; then dispatcher_wait=(--wait 90); fi
if ! "${SCRIPT_DIR}/scripts/kanban_dispatcher_check.sh" ${dispatcher_wait[@]+"${dispatcher_wait[@]}"} \
        | sed 's/^/    /'; then
    STATUS=1
fi

if [[ ${STATUS} -ne 0 ]]; then
    echo "==> Deploy finished with failures. Check:"
    echo "    journalctl --user -u hermes-gateway -n 50"
    exit 1
fi

echo "==> Done. Verify a real turn with:"
echo "    hermes -z 'Reply with exactly: ROUTING OK'"
