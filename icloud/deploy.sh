#!/usr/bin/env bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Deploy the iCloud access stack on this box: a dedicated Python venv
# (pyicloud + caldav, pinned), the icloudctl CLI, the apple-icloud
# Hermes skill (default profile AND every agent profile), and a
# user-level systemd timer that keeps both auth layers warm. Idempotent;
# safe to re-run after `hermes update`.
#
# This stack creates NO secrets of its own. It consumes two credential
# files under ~/.hermes/secrets/ (owned by hand / the dotfiles repo):
#   icloud-apple-id.txt             Apple ID email (both auth layers)
#   icloud-caldav-app-password.txt  CalDAV app-specific password
# and one session directory that `icloudctl.py auth` creates
# interactively (Stephen, Apple ID password + 2FA, ~2-month lifetime):
#   icloud-session/                 pyicloud web-session cookies (700)
#
# Auth layers (see icloud/README.md):
#   web session (pyicloud):  photos (on-demand), notes, contacts
#   CalDAV app password:     reminders (VTODO); calendar via the
#                            apple-calendar skill
#
# Keep-alive: batesste-icloud-keepalive.{service,timer} (systemd/)
# probes both layers every 6 h -- the web probe exercises the session
# so pyicloud re-saves refreshed cookies and re-asserts browser trust
# -- and records the result in ~/.hermes/cache/icloud-keepalive.json,
# which the heartbeat's service_health.sh reads. The session itself can
# only be (re-)created interactively by Stephen; the timer keeps it
# warm and reports its death instead of letting an agent trip over it.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HERMES_HOME="${HERMES_HOME:-$HOME/.hermes}"
VENV="${HERMES_HOME}/venvs/icloud"
SKILL_ICLOUD="${HERMES_HOME}/skills/custom/apple-icloud"
SKILL_CAL="${HERMES_HOME}/skills/custom/apple-calendar"
SECRETS="${HERMES_HOME}/secrets"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [-h]

Deploy the iCloud access stack (venv + icloudctl + apple-icloud skill)
from this repo. Idempotent; never creates or rewrites secrets.

Options:
  --dry-run  Show what would change without writing anything.
  -h, --help Show this help message.
EOF
    exit 0
}

DRY_RUN=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=true; shift ;;
        -h|--help) usage ;;
        *) echo "Error: unknown option '$1'" >&2; usage ;;
    esac
done

run() {
    if $DRY_RUN; then echo "[dry-run] $*"; else "$@"; fi
}

install_file() {
    local mode="$1" src="$2" dst="$3"
    if [[ -f "$dst" ]] && cmp -s "$src" "$dst"; then
        echo "    $(basename "$dst") unchanged"
    else
        echo "    $(basename "$dst") -> installed"
        run install -m "$mode" "$src" "$dst"
    fi
}

cd "${SCRIPT_DIR}"

# ---------------------------------------------------------- 1. preflight
echo "==> Preflight"
command -v python3 >/dev/null || { echo "Error: python3 not found." >&2; exit 1; }

# ------------------------------------------------------------- 2. venv
echo "==> Python venv (${VENV})"
if [[ -x "${VENV}/bin/python" ]]; then
    echo "    venv exists"
else
    echo "    creating venv"
    run python3 -m venv "${VENV}"
fi
run "${VENV}/bin/pip" install --quiet -r requirements.txt

# ------------------------------------------------------ 3. skill files
# Each skill mirrors repo layout skills/<name>/ ->
# ~/.hermes/skills/custom/<name>/. Edit the repo copy; deploy re-asserts.
echo "==> Hermes skills"
for skill in apple-icloud apple-calendar; do
    src="${SCRIPT_DIR}/skills/${skill}"
    dst="${HERMES_HOME}/skills/custom/${skill}"
    echo "    ${skill} -> ${dst}"
    while IFS= read -r f; do
        rel="${f#${src}/}"
        case "${rel}" in
            scripts/*) mode=0755 ;;
            *)         mode=0644 ;;
        esac
        run mkdir -p "$(dirname "${dst}/${rel}")"
        install_file "${mode}" "${f}" "${dst}/${rel}"
    done < <(find "${src}" -type f -not -path '*__pycache__*' | sort)
done

# ------------------------------------------------ 3b. profile skills
# A profile agent loads skills from its OWN tree
# (~/.hermes/profiles/<name>/skills/, category-first:
# skills/apple/<skill>/) and never sees ~/.hermes/skills. Mirror both
# skills into every profile that has a skills/ directory. Only the
# skill files need copying: profiles share $HOME, so the secrets and
# the icloud venv are already shared -- one authenticated session
# serves every agent on the box.
echo "==> Profile skill sync"
PROFILES_DIR="${HERMES_HOME}/profiles"
PROFILES_SYNCED=0
if [[ -d "${PROFILES_DIR}" ]]; then
    shopt -s nullglob
    for profile_home in "${PROFILES_DIR}"/*/; do
        profile="$(basename "${profile_home}")"
        prof_skills="${profile_home}skills"
        if [[ ! -d "${prof_skills}" ]]; then
            echo "    ${profile}: no skills/ dir, skipped"
            continue
        fi
        for skill in apple-icloud apple-calendar; do
            src="${SCRIPT_DIR}/skills/${skill}"
            dst="${prof_skills}/apple/${skill}"
            echo "    ${profile} -> skills/apple/${skill}"
            while IFS= read -r f; do
                rel="${f#${src}/}"
                case "${rel}" in
                    scripts/*) mode=0755 ;;
                    *)         mode=0644 ;;
                esac
                run mkdir -p "$(dirname "${dst}/${rel}")"
                install_file "${mode}" "${f}" "${dst}/${rel}"
            done < <(find "${src}" -type f -not -path '*__pycache__*' | sort)
        done
        PROFILES_SYNCED=$((PROFILES_SYNCED + 1))
    done
    shopt -u nullglob
else
    echo "    no ${PROFILES_DIR} -- nothing to sync"
fi
[[ ${PROFILES_SYNCED} -gt 0 ]] || echo "    (0 profiles synced)"

# ----------------------------------------------------- 4. credentials
# Never created or rewritten here. Presence + mode check only; missing
# files are reported with the exact fix and the deploy still succeeds.
echo "==> iCloud credentials (${SECRETS})"
for f in icloud-apple-id.txt icloud-caldav-app-password.txt; do
    if [[ -f "${SECRETS}/${f}" ]]; then
        mode="$(stat -c %a "${SECRETS}/${f}")"
        if [[ "${mode}" != "600" ]]; then
            echo "    ${f}: mode ${mode} -> 600"
            run chmod 600 "${SECRETS}/${f}"
        else
            echo "    ${f}: present, mode 600"
        fi
    else
        echo "    ${f}: MISSING -- create it by hand (icloud/README.md, 'One-time setup')"
    fi
done
if [[ -d "${SECRETS}/icloud-session" ]]; then
    echo "    icloud-session/: present"
else
    echo "    icloud-session/: absent -- 'icloudctl.py auth' creates it (interactive, Stephen)"
fi

# ------------------------------------------------- 4b. keepalive timer
# User-level systemd units (linger is already on for this box, like the
# dograh units). The timer fires the keepalive 5 min after boot and
# every 6 h; the probe exercises the web session so pyicloud re-saves
# refreshed cookies, re-asserts browser trust, and records the result
# for the heartbeat health check. Gated on the credential files: with
# no secrets there is nothing to keep warm, and per repo convention a
# secret-dependent phase reports what is missing instead of failing.
echo "==> iCloud keepalive timer (systemd user units)"
UNIT_DIR="${HOME}/.config/systemd/user"
KEEPALIVE_UNITS=(batesste-icloud-keepalive.service batesste-icloud-keepalive.timer)
if [[ ! -f "${SECRETS}/icloud-apple-id.txt" || ! -f "${SECRETS}/icloud-caldav-app-password.txt" ]]; then
    echo "    SKIPPED -- credential files missing under ${SECRETS};"
    echo "    create them (see icloud/README.md 'One-time setup'), then re-run deploy.sh"
else
    CHANGED_UNITS=()
    for u in "${KEEPALIVE_UNITS[@]}"; do
        if [[ -f "${UNIT_DIR}/${u}" ]] && cmp -s "systemd/${u}" "${UNIT_DIR}/${u}"; then
            echo "    ${u} unchanged"
        else
            echo "    ${u} -> installed"
            CHANGED_UNITS+=("${u}")
            run mkdir -p "${UNIT_DIR}"
            run install -m 0644 "systemd/${u}" "${UNIT_DIR}/${u}"
        fi
    done
    if [[ ${#CHANGED_UNITS[@]} -gt 0 ]]; then
        run systemctl --user daemon-reload
    fi
    # Only the timer carries an [Install] section -- the service is
    # timer-triggered, and enabling it directly would fail.
    run systemctl --user enable --now batesste-icloud-keepalive.timer
    # enable --now leaves an already-running timer on its old
    # definition; only a restart picks up a changed file.
    if [[ ${#CHANGED_UNITS[@]} -gt 0 ]]; then
        run systemctl --user restart batesste-icloud-keepalive.timer
    fi
    # Seed the state file with an immediate probe so the heartbeat has
    # something to read before the first scheduled elapse. Degraded is
    # expected until Stephen has run `icloudctl.py auth`, so a non-zero
    # exit here must never abort the deploy.
    if ! run systemctl --user start batesste-icloud-keepalive.service; then
        echo "    (first probe degraded -- expected until 'icloudctl.py auth';"
        echo "     details: ~/.hermes/cache/icloud-keepalive.json)"
    fi
    echo "    timer enabled (linger is already on)"
fi

# ---------------------------------------------------------- 5. verify
if $DRY_RUN; then
    echo "==> Dry run complete. Nothing was written."
    exit 0
fi
echo "==> Verifying"
STATUS=0
"${VENV}/bin/python" "${SKILL_ICLOUD}/scripts/icloudctl.py" --help >/dev/null \
    && echo "    icloudctl: CLI loads" \
    || { echo "    icloudctl: CLI BROKEN" >&2; STATUS=1; }
# Calendar scripts run on the Hermes venv (its caldav/icalendar/dateutil);
# compile-check them there so a bad deploy is caught before use.
HPY="${HERMES_HOME}/hermes-agent/venv/bin/python"
if [[ -x "${HPY}" ]]; then
    if "${HPY}" -m py_compile "${SKILL_CAL}"/scripts/*.py 2>/dev/null; then
        echo "    apple-calendar: scripts compile"
    else
        echo "    apple-calendar: scripts BROKEN" >&2
        STATUS=1
    fi
fi
# status is a report, never a gate: auth state is established by Stephen.
echo "    auth status:"
"${VENV}/bin/python" "${SKILL_ICLOUD}/scripts/icloudctl.py" status 2>&1 \
    | sed 's/^/      /' || true
[[ ${STATUS} -eq 0 ]] || { echo "==> Deploy finished with failures." >&2; exit 1; }

# ------------------------------------------- 6. remaining manual steps
echo "==> Done. Remaining manual steps (deliberately not automated):"
echo "  1. If the CalDAV app password is stale (status shows 403): regenerate at"
echo "     appleid.apple.com (Sign-In and Security -> App-Specific Passwords)"
echo "     and replace ${SECRETS}/icloud-caldav-app-password.txt (mode 600)."
echo "  2. One-time web session (needs a terminal; the agent must not do this):"
echo "     ${VENV}/bin/python ${SKILL_ICLOUD}/scripts/icloudctl.py auth"
echo "     Apple ID password + 2FA; cookies persist ~2 months, then re-run."
echo "     The keepalive timer reports expiry via the heartbeat -- no need to watch."