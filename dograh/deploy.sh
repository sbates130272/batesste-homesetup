#!/usr/bin/env bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Deploy the version-controlled Dograh voice-agent stack on snoc-beelink,
# the bridge that lets a web call ask Hermes, and the hermes-talk Phone
# mode wiring.
#
# Same philosophy as ../hermes/deploy.sh: this does not manage the Docker
# install or the Hermes install. It re-asserts the decisions that live in
# this repo on top of whatever is already there:
#
#   1. the compose stack -- the vendor docker-compose.yaml plus
#      docker-compose.override.yaml, which keeps postgres/redis internal and
#      every published port on 127.0.0.1 (MinIO on 19000/19001 because
#      lemond holds 9000 on this box);
#   2. the three tailscale serve entries of the stack's own Tailscale
#      service, svc:dograh (dograh.fold-leaffish.ts.net :3010 ui, :8000
#      api, :19000 minio), that carry those loopback ports into the
#      tailnet over HTTPS
#      -- the addresses the override tells the browser to use;
#   3. the Phone-mode endpoint settings the hermes-talk plugin reads
#      (hermes config set only -- config.yaml is never hand-edited and the
#      gateway is never restarted);
#   4. two user-level systemd units: the Phone bridge (the plugin hardcodes
#      a loopback bind) and a socat forward exposing it to the dograh-api
#      container on docker0's address (172.17.0.1; verified reachable
#      from containers on 2026-12-21, and the unit's own comment says what
#      else can reach it).
#
#   5. the voice bridge (hermes-voice-bridge.py): a user-level systemd
#      unit and the script it runs, copied to ~/.local/lib/batesste-dograh.
#      A web call's agent asks it, and it asks Hermes. Installed once the
#      bridge has its token and Hermes has an API key; the Dograh side
#      (credential, tools, workflow) is ./hermes-voice-provision.py, run
#      by hand, because it needs a Dograh API key;
#   6. the short address of the voice line: a unit that hands out the
#      page that script writes, and a fourth serve entry, :443, so that
#      https://dograh.fold-leaffish.ts.net/ opens the voice line;
#   7. the call page that address leads to (voice-line/call.html, one
#      button that places the call): copied beside the line.json that
#      script writes, and handed out on the UI's own port at
#      /hermes-line, because only a page on the UI's address can use the
#      Dograh login.
#
# Part of 1: a relay (coturn, the `turn` service) on 127.0.0.1:3478 for a
# browser that reaches this box only through SSH forwards, which cannot
# carry a call's audio any other way. Its secret is made here, once, as
# TURN_SECRET in .env.
#
# 1 and 2 are the web endpoint: a browser on the tailnet talks to a Dograh
# agent, and nothing below is needed for that -- no Dograh API key, no
# carrier. 5 is what makes that agent a line to Hermes. 3 and 4 are Phone
# mode, where Hermes places a call through
# Dograh. The units in 4 are installed only once `hermes talk phone setup`
# has switched Phone mode on: until then the bridge exits at once ("Phone
# mode is off"), and a unit installed early would restart every five
# seconds for as long as it took to find a phone number.
#
# Before any of it: sync-secrets.sh. The stack's five secrets (.env) and
# the voice bridge's two are kept in the dotfiles. What only the dotfiles
# have is written to this box, so a rebuilt box starts on the values the
# old one had, and a value that differs from the dotfiles' stops the
# deploy before anything is started on it. What neither has is generated
# here, once, and is on this box only until
# `./sync-secrets.sh --to-dotfiles` has been run.
#
# Everything is idempotent. Safe to re-run after `hermes update`, a vendor
# compose refresh, or a key rotation. The Phone-mode secrets are never
# written here: Hermes' own DOGRAH_API_KEY and DOGRAH_BRIDGE_TOKEN are
# entered once with `hermes plugins config hermes-talk`.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HERMES_HOME="${HERMES_HOME:-$HOME/.hermes}"
HERMES_BIN="${HERMES_HOME}/hermes-agent/.hermes/bin/hermes"
[[ -x "${HERMES_BIN}" ]] || HERMES_BIN="$(command -v hermes || true)"
UNIT_DIR="${HOME}/.config/systemd/user"
UNITS=(batesste-dograh-phone-bridge.service batesste-dograh-phone-forward.service)
VOICE_UNIT=batesste-dograh-hermes-voice.service
VOICE_STUB_UNIT=batesste-dograh-hermes-voice-stub.service
VOICE_LIB="${HOME}/.local/lib/batesste-dograh"
VOICE_SCRIPT=hermes-voice-bridge.py
# The short address: one page, written by hermes-voice-provision.py, handed
# out on loopback by its own unit and carried into the tailnet on :443.
LINE_UNIT=batesste-dograh-voice-line.service
LINE_PAGE="${HOME}/.local/share/batesste-dograh/voice-line/index.html"
LINE_PORT=3011
# The call page that one leads to, in a directory of its own below it.
# The same unit hands it out, and tailscale serve carries that directory,
# and nothing above it, onto the UI's port at CALL_MOUNT: whatever is
# served under that path runs as the Dograh UI, with the login of whoever
# opens it.
CALL_PAGE=voice-line/call.html
CALL_DIR="${HOME}/.local/share/batesste-dograh/voice-line/call"
CALL_MOUNT=/hermes-line
CALL_URL="https://dograh.fold-leaffish.ts.net:3010${CALL_MOUNT}/"
# Compose defaults to the placeholder registry "dograhai"; the real images
# live under ghcr.io/dograh-hq.
export REGISTRY="${REGISTRY:-ghcr.io/dograh-hq}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--pull] [--skip-hermes] [--skip-secrets] [-h]

Deploy the Dograh stack from this repo, assert its tailscale serve
entries, install the bridge that lets a web call ask Hermes, and wire
hermes-talk Phone mode to the stack. Idempotent; run it after a hermes
update or a vendor compose refresh.

Options:
  --dry-run      Show what would change without writing anything.
  --pull         docker compose pull first (updates :latest images). Off by
                 default so a deploy never swaps a working stack unexpectedly.
  --skip-hermes  Deploy the stack only; skip all hermes-touching phases,
                 the voice bridge included.
  --skip-secrets Do not compare the stack's secrets with the dotfiles
                 (sync-secrets.sh), for a box that has no dotfiles. Run
                 on what this box has, or generates.
  -h, --help     Show this help message.
EOF
    exit "${1:-0}"
}

DRY_RUN=false
PULL=false
SKIP_HERMES=false
SKIP_SECRETS=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)      DRY_RUN=true;      shift ;;
        --pull)         PULL=true;         shift ;;
        --skip-hermes)  SKIP_HERMES=true;  shift ;;
        --skip-secrets) SKIP_SECRETS=true; shift ;;
        -h|--help)      usage ;;
        *) echo "Error: unknown option '$1'" >&2; usage 2 >&2 ;;
    esac
done

run() {
    if $DRY_RUN; then echo "[dry-run] $*"; else "$@"; fi
}

# `hermes plugins list --json` parsed with python: a `grep -q` pipe under
# pipefail dies on SIGPIPE once hermes has printed its 1300-line table,
# which reads as "plugin missing" when it is plainly enabled.
hermes_plugin_state() {
    "${HERMES_BIN}" plugins list --json 2>/dev/null | python3 -c '
import json, sys
try:
    for p in json.load(sys.stdin):
        if p.get("name") == "hermes-talk":
            print(p.get("status", ""))
            break
except Exception:
    pass
'
}

cd "${SCRIPT_DIR}"

# ---------------------------------------------------------------- secrets
# Before the .env step, so that a rebuilt box starts on the values the
# old one had: those are what a restored database volume opens with, and
# a freshly generated password is not. sync-secrets.sh writes what only
# the dotfiles have and stops where a value on this box differs from
# theirs; its header says why the dotfiles do not simply win.
ENV_WAS_THERE=false
[[ -f .env ]] && ENV_WAS_THERE=true
SECRETS_OK=true
if $SKIP_SECRETS; then
    echo "==> Dograh secrets: not compared with the dotfiles (--skip-secrets)"
else
    echo "==> Dograh secrets (the dotfiles and this box)"
    if $DRY_RUN; then
        # Not a reason to stop a dry run: the point of one is to see
        # everything that is wrong.
        "${SCRIPT_DIR}/sync-secrets.sh" --dry-run 2>&1 | sed 's/^/    /' || SECRETS_OK=false
    elif ! "${SCRIPT_DIR}/sync-secrets.sh" 2>&1 | sed 's/^/    /'; then
        echo "Error: nothing was started. Put the secrets right first (see above)," >&2
        echo "       or run on what this box has: --skip-secrets." >&2
        exit 1
    fi
fi

# ------------------------------------------------------------------- .env
# Next: the compose file will not be read at all, not even to list the
# stack's ports for the preflight below, while a secret it requires is
# missing.
echo "==> Dograh .env"
gen_secret() {
    openssl rand -hex 32 2>/dev/null || head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'
}
STACK_SECRETS=(OSS_JWT_SECRET POSTGRES_PASSWORD REDIS_PASSWORD MINIO_ROOT_PASSWORD TURN_SECRET)
MADE=()
# fill_env <file> <true if the file was there before this run>
# A generated value for each secret FILE should have and has none for;
# MADE says which. A file from before this run is only ever given
# TURN_SECRET, the one secret the first .env did not have: a new
# POSTGRES_PASSWORD beside a database that was started on another would
# lock the api out, so nothing else that is missing there is made up. A
# file this run made from the dotfiles, or has yet to make, gets all
# five, and the two settings that are not secrets. Nothing that is there
# is read back or changed.
fill_env() {
    local file="$1" was_there="$2" name wanted=(TURN_SECRET) settings=()
    MADE=()
    $was_there || wanted=("${STACK_SECRETS[@]}")
    for name in "${wanted[@]}"; do
        grep -qs "^${name}=." "${file}" || MADE+=("${name}")
    done
    if ! $was_there; then
        grep -qs '^MINIO_ROOT_USER=' "${file}" || settings+=(MINIO_ROOT_USER=dograh)
        grep -qs '^ENABLE_SIGNUP=' "${file}" || settings+=(ENABLE_SIGNUP=true)
    fi
    if $DRY_RUN || [[ $(( ${#MADE[@]} + ${#settings[@]} )) -eq 0 ]]; then return 0; fi
    (
        umask 077
        if [[ ! -f "${file}" ]]; then
            echo "# Generated by dograh/deploy.sh -- secrets, never commit (gitignored)." > "${file}"
        elif [[ -n "$(tail -c 1 "${file}")" ]]; then
            echo >> "${file}"
        fi
        for name in "${MADE[@]}"; do echo "${name}=$(gen_secret)" >> "${file}"; done
        for name in "${settings[@]}"; do echo "${name}" >> "${file}"; done
    )
    chmod 600 "${file}"
}
if $ENV_WAS_THERE; then
    echo "    .env exists -- left untouched (secrets are never rewritten)"
elif [[ -f .env ]]; then
    echo "    .env was made just now, from the dotfiles (see above)"
else
    echo "    no .env yet"
fi
fill_env .env "${ENV_WAS_THERE}"
if [[ ${#MADE[@]} -gt 0 ]]; then
    if ! $DRY_RUN; then
        echo "    generated: ${MADE[*]}"
        echo "    On this box only, until they are in the dotfiles:"
        echo "        ${SCRIPT_DIR}/sync-secrets.sh --to-dotfiles"
    elif [[ -f .env ]]; then
        echo "[dry-run] append to .env, generated: ${MADE[*]}"
    else
        echo "[dry-run] write .env (mode 0600): the dotfiles' value for each secret they"
        echo "          have (see above), a generated one for the rest"
    fi
    if $DRY_RUN; then
        # So that the rest of the dry run can read the compose files: these
        # are the two they cannot be read without.
        for name in "${MADE[@]}"; do
            case "${name}" in
                OSS_JWT_SECRET|TURN_SECRET) export "${name}=not-written-in-a-dry-run" ;;
            esac
        done
    fi
fi

# Two things the compose file takes from here and not from .env, both for
# the relay (see the override):
#   TURN_PEERS       the addresses it may relay to: the stack's own
#                    network without its gateway, as the network is now;
#   TURN_CONFIG_REV  a digest of the relay's config, that range and its
#                    secret, so that a change in any of them replaces the
#                    relay's container. The secret goes into the digest
#                    and nowhere else.
TURN_PEERS="$(docker network inspect dograh_app-network \
        --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}' 2>/dev/null \
    | python3 -c '
import ipaddress, sys
nets = [ipaddress.ip_network(n) for n in sys.stdin.read().split() if ":" not in n]
if len(nets) == 1 and nets[0].num_addresses >= 8:
    print(f"{nets[0].network_address + 2}-{nets[0].broadcast_address - 1}")
' 2>/dev/null || true)"
if [[ -n "${TURN_PEERS}" ]]; then
    export TURN_PEERS
    echo "    relay may reach ${TURN_PEERS} (the stack's network)"
else
    echo "    relay may reach all of Docker's ranges this once: the stack's network"
    echo "    does not exist yet. The next run narrows it."
fi
TURN_CONFIG_REV="$( { sed -n '/^configs:/,$p' docker-compose.override.yaml
                      echo "${TURN_PEERS:-}"
                      grep '^TURN_SECRET=' .env 2>/dev/null || true
                    } | sha256sum | cut -c1-16)"
export TURN_CONFIG_REV

# ---------------------------------------------------------------- preflight
echo "==> Preflight"
command -v docker >/dev/null || { echo "Error: docker not found." >&2; exit 1; }
docker compose version >/dev/null 2>&1 || { echo "Error: docker compose v2 not found." >&2; exit 1; }
echo "    docker $(docker version --format '{{.Server.Version}}' 2>/dev/null || echo '?'), compose ok"

TS_IP="$(tailscale ip -4 2>/dev/null || true)"
OVERRIDE_IP="$(grep -oE 'SERVER_IP: "[0-9.]+"' docker-compose.override.yaml | grep -oE '[0-9.]+' | head -1 || true)"
if [[ -n "${TS_IP}" && -n "${OVERRIDE_IP}" && "${TS_IP}" != "${OVERRIDE_IP}" ]]; then
    echo "    WARNING: tailscale is ${TS_IP} but the override advertises ${OVERRIDE_IP}."
    echo "             Update SERVER_IP/PUBLIC_HOST in docker-compose.override.yaml."
else
    echo "    tailnet address ${TS_IP:-unknown} matches the override (${OVERRIDE_IP:-unset})"
fi

# A busy port is fine when a container of this stack is the one publishing
# it -- including a stack that is only partly up, which is exactly when a
# re-run is wanted.
if ! STACK_PORTS="$(docker compose ps --format '{{.Ports}}' 2>&1)"; then
    # Without this a compose file that cannot be read looked like "the
    # stack publishes nothing", and every busy port like a stranger's.
    echo "    Error: docker compose cannot read this stack's files:" >&2
    sed 's/^/        /' <<<"${STACK_PORTS}" >&2
    exit 1
fi
for p in 3010 8000 19000 19001 3478 "${LINE_PORT}"; do
    # Only a listener that a bind to 127.0.0.1 would collide with counts.
    # tailscaled listens on these same ports on the tailnet address for
    # its serve entries whether or not the stack is up, and that is not
    # in the way.
    if ss -Htln "sport = :${p}" 2>/dev/null | awk '{print $4}' \
            | grep -qE '^(127\.0\.0\.1|0\.0\.0\.0|\*):'; then
        if grep -q "127.0.0.1:${p}->" <<<"${STACK_PORTS}"; then
            echo "    port ${p}: held by this stack"
        elif [[ "${p}" == "${LINE_PORT}" ]] && systemctl --user is-active --quiet "${LINE_UNIT}" 2>/dev/null; then
            echo "    port ${p}: held by ${LINE_UNIT}"
        else
            echo "    Error: port ${p} is busy and no container of this stack publishes it:" >&2
            ss -tlnp "sport = :${p}" 2>/dev/null | sed 's/^/        /' >&2 || true
            exit 1
        fi
    else
        echo "    port ${p}: free"
    fi
done

# ------------------------------------------------------------------- stack
echo "==> Dograh stack (registry ${REGISTRY})"
if $PULL; then
    run docker compose pull
else
    echo "    using locally cached images (pass --pull to update)"
fi
run docker compose up -d --wait

# --------------------------------------------------------- tailscale serve
# The override advertises three origins to the browser
# (BACKEND_API_ENDPOINT, MINIO_PUBLIC_ENDPOINT, UI_APP_URL), all on the
# stack's own Tailscale service, svc:dograh (dograh.fold-leaffish.ts.net).
# Without the serve entries behind them the UI loads from nowhere, and
# they are host state a rebuild would not recreate. The same ports served
# under the node's own name are left exactly as found: not created, not
# removed.
echo "==> Tailscale serve entries (svc:dograh)"
SERVE_OK=true
svc_dograh="$(tailscale serve get-config --service=svc:dograh 2>/dev/null || true)"
for p in 3010 8000 19000; do
    if grep -q "\"tcp:${p}\": \"http://127.0.0.1:${p}\"" <<<"${svc_dograh}"; then
        echo "    :${p} (present)"
        continue
    fi
    echo "    :${p}: creating"
    # --bg is the default when --service is set.
    if ! run tailscale serve --service=svc:dograh --https="${p}" "http://127.0.0.1:${p}"; then
        echo "    :${p}: FAILED -- the service resource may not exist in this"
        echo "    tailnet, or this node is not approved to host it. Create a"
        echo "    service named 'dograh' in the Tailscale admin console"
        echo "    (Services), approve this node, then re-run this deploy."
        SERVE_OK=false
    fi
done

# ------------------------------------------------------- hermes phone wiring
PHONE_STATE="skipped"
if $SKIP_HERMES; then
    echo "==> Hermes Phone wiring: skipped (--skip-hermes)"
elif [[ -z "${HERMES_BIN}" ]]; then
    echo "==> Hermes Phone wiring: skipped (no hermes binary found)"
elif [[ "$(hermes_plugin_state)" != "enabled" ]]; then
    echo "==> Hermes Phone wiring: skipped (hermes-talk plugin not enabled;"
    echo "    install it with: hermes plugins install TheSmokeDev/hermes-talk --enable)"
else
    echo "==> Hermes Phone wiring"
    # Non-secret endpoint settings. The plugin reads these; secrets stay in
    # the Hermes secret store and are never touched by this script.
    # Written only when different: every `config set` rewrites
    # ~/.hermes/config.yaml, and a deploy that changes nothing should
    # leave that file alone.
    set_phone_setting() {  # set_phone_setting <key> <value> <what it is>
        local key="plugins.entries.hermes-talk.settings.$1" current
        current="$("${HERMES_BIN}" config get "${key}" 2>/dev/null || true)"
        if [[ "${current}" == "$2" ]]; then
            echo "    $1=$2 (unchanged; $3)"
        else
            run "${HERMES_BIN}" config set "${key}" "$2"
            echo "    $1=$2 ($3)"
        fi
    }
    set_phone_setting phone_base_url "http://127.0.0.1:8000" \
        "hermes gateway -> dograh api, same host"
    set_phone_setting phone_bridge_public_url "http://172.17.0.1:8787" \
        "dograh-api container -> bridge via docker0"

    phone_setting() {
        "${HERMES_BIN}" config get "plugins.entries.hermes-talk.settings.$1" 2>/dev/null || true
    }
    if ! grep -qE '^DOGRAH_API_KEY=.+' "${HERMES_HOME}/.env" 2>/dev/null \
       || ! grep -qE '^DOGRAH_BRIDGE_TOKEN=.+' "${HERMES_HOME}/.env" 2>/dev/null; then
        PHONE_STATE="no secrets"
        echo "    Phone units not installed: DOGRAH_API_KEY / DOGRAH_BRIDGE_TOKEN not entered."
    elif [[ "$(phone_setting phone_enabled)" != "true" \
            || "$(phone_setting phone_bridge_enabled)" != "true" ]]; then
        # Both are written by a completed `hermes talk phone setup`, and
        # the bridge will not start without them.
        PHONE_STATE="not set up"
        echo "    Phone units not installed: Phone mode has not been set up"
        echo "    (hermes talk phone setup); the bridge would exit at once."
    else
        PHONE_STATE="ready"
        CHANGED_UNITS=()
        run mkdir -p "${UNIT_DIR}"
        for u in "${UNITS[@]}"; do
            if [[ -f "${UNIT_DIR}/${u}" ]] && cmp -s "systemd/${u}" "${UNIT_DIR}/${u}"; then
                echo "    ${u} (unchanged)"
                continue
            fi
            echo "    ${u}"
            CHANGED_UNITS+=("${u}")
            run install -m 0644 "systemd/${u}" "${UNIT_DIR}/${u}"
        done
        if [[ ${#CHANGED_UNITS[@]} -gt 0 ]]; then
            run systemctl --user daemon-reload
        fi
        run systemctl --user enable --now "${UNITS[@]}"
        # enable --now leaves a unit that is already running on its old
        # definition; only a restart picks up a changed file.
        if [[ ${#CHANGED_UNITS[@]} -gt 0 ]]; then
            run systemctl --user restart "${CHANGED_UNITS[@]}"
        fi
        echo "    units enabled (linger is already on)"
    fi
fi

# ------------------------------------------------------- hermes voice bridge
# Outside the Phone-mode branch: a web call needs no carrier and no
# hermes-talk. The bridge decides for itself whether it could start
# (--check-config prints the reason and nothing secret), so this script
# never looks inside a secrets file.
VOICE_STATE="skipped"
LINE_STATE="skipped"
if $SKIP_HERMES; then
    echo "==> Hermes voice bridge: skipped (--skip-hermes)"
elif why="$(python3 -B "${VOICE_SCRIPT}" --check-config --live 2>&1)"; then
    echo "==> Hermes voice bridge"
    VOICE_STATE="ready"
    VOICE_CHANGED=false
    run mkdir -p "${VOICE_LIB}" "${UNIT_DIR}"
    # A restart an earlier run held back: the files were installed then, so
    # nothing below would see a change now.
    if [[ -e "${VOICE_LIB}/.restart-pending" ]]; then
        echo "    a restart is still owed from an earlier run"
        VOICE_CHANGED=true
    fi
    if [[ -f "${VOICE_LIB}/${VOICE_SCRIPT}" ]] && cmp -s "${VOICE_SCRIPT}" "${VOICE_LIB}/${VOICE_SCRIPT}"; then
        echo "    ${VOICE_SCRIPT} (unchanged)"
    else
        echo "    ${VOICE_SCRIPT} -> ${VOICE_LIB}"
        run install -m 0755 "${VOICE_SCRIPT}" "${VOICE_LIB}/${VOICE_SCRIPT}"
        VOICE_CHANGED=true
    fi
    if [[ -f "${UNIT_DIR}/${VOICE_UNIT}" ]] && cmp -s "systemd/${VOICE_UNIT}" "${UNIT_DIR}/${VOICE_UNIT}"; then
        echo "    ${VOICE_UNIT} (unchanged)"
    else
        echo "    ${VOICE_UNIT}"
        run install -m 0644 "systemd/${VOICE_UNIT}" "${UNIT_DIR}/${VOICE_UNIT}"
        run systemctl --user daemon-reload
        VOICE_CHANGED=true
    fi
    # A stub left running from a trial holds the bridge's port.
    if systemctl --user is-active --quiet "${VOICE_STUB_UNIT}" 2>/dev/null; then
        echo "    stopping the stub bridge left from a trial"
        run systemctl --user stop "${VOICE_STUB_UNIT}"
    fi
    # A restart is only for a change, and only if it was running: enable
    # --now starts one that was not. And not while a question is with
    # Hermes: the bridge's memory of it would go, the caller would ask
    # again, and Hermes would do it a second time.
    if $VOICE_CHANGED && systemctl --user is-active --quiet "${VOICE_UNIT}" 2>/dev/null; then
        in_flight="$(curl -s --noproxy '*' -m 5 http://172.17.0.1:8790/healthz 2>/dev/null \
            | python3 -c 'import json, sys; print(json.load(sys.stdin).get("in_flight", 0))' 2>/dev/null || echo 0)"
        if [[ "${in_flight}" != "0" ]]; then
            echo "    NOT restarted: ${in_flight} question(s) with Hermes right now."
            echo "    The bridge that is running is the previous one; run this again"
            echo "    when the call is over."
            run touch "${VOICE_LIB}/.restart-pending"
            VOICE_STATE="restart pending"
        else
            run systemctl --user restart "${VOICE_UNIT}"
            run rm -f "${VOICE_LIB}/.restart-pending"
        fi
    else
        # Not running, so what starts below is the new one.
        run rm -f "${VOICE_LIB}/.restart-pending"
    fi
    run systemctl --user enable --now "${VOICE_UNIT}"
    # The short address and the call page it leads to. Only once the
    # short address's page exists: the provisioning script writes it, and
    # with it the line.json that tells the call page which agent to call.
    if [[ -f "${LINE_PAGE}" ]]; then
        if [[ -f "${UNIT_DIR}/${LINE_UNIT}" ]] && cmp -s "systemd/${LINE_UNIT}" "${UNIT_DIR}/${LINE_UNIT}"; then
            echo "    ${LINE_UNIT} (unchanged)"
        else
            echo "    ${LINE_UNIT}"
            run install -m 0644 "systemd/${LINE_UNIT}" "${UNIT_DIR}/${LINE_UNIT}"
            run systemctl --user daemon-reload
            if systemctl --user is-active --quiet "${LINE_UNIT}" 2>/dev/null; then
                run systemctl --user restart "${LINE_UNIT}"
            fi
        fi
        run systemctl --user enable --now "${LINE_UNIT}"
        if grep -q "\"tcp:443\": \"http://127.0.0.1:${LINE_PORT}\"" <<<"${svc_dograh}"; then
            echo "    :443 (present)"
        else
            echo "    :443: creating"
            if ! run tailscale serve --service=svc:dograh --https=443 "http://127.0.0.1:${LINE_PORT}"; then
                echo "    :443: FAILED (see the serve entries above for why)"
                SERVE_OK=false
            fi
        fi
        if [[ -f "${CALL_DIR}/index.html" ]] && cmp -s "${CALL_PAGE}" "${CALL_DIR}/index.html"; then
            echo "    ${CALL_PAGE} (unchanged)"
        else
            echo "    ${CALL_PAGE} -> ${CALL_DIR}/index.html"
            run mkdir -p "${CALL_DIR}"
            run install -m 0644 "${CALL_PAGE}" "${CALL_DIR}/index.html"
        fi
        # A second handler on the UI's port, beside "/". get-config shows
        # only each port's "/", so this one is read from the serve status.
        # Its target is the call page's directory and never the one above.
        call_target="http://127.0.0.1:${LINE_PORT}/call/"
        call_handler="$(tailscale serve status --json 2>/dev/null | python3 -c '
import json, sys
try:
    web = json.load(sys.stdin)["Services"]["svc:dograh"]["Web"]
    print(web["dograh.fold-leaffish.ts.net:3010"]["Handlers"][sys.argv[1]]["Proxy"])
except Exception:
    pass
' "${CALL_MOUNT}" || true)"
        if [[ "${call_handler}" == "${call_target}" ]]; then
            echo "    :3010${CALL_MOUNT} (present)"
        else
            echo "    :3010${CALL_MOUNT}: ${call_handler:+led to ${call_handler}; }creating"
            if ! run tailscale serve --service=svc:dograh --https=3010 --set-path="${CALL_MOUNT}" "${call_target}"; then
                echo "    :3010${CALL_MOUNT}: FAILED (see the serve entries above for why)"
                SERVE_OK=false
            fi
        fi
        LINE_STATE="ready"
    else
        echo "    short address: not set up yet; ./hermes-voice-provision.py writes its page"
    fi
else
    VOICE_STATE="not ready"
    if [[ -f "${UNIT_DIR}/${VOICE_UNIT}" ]]; then
        echo "==> Hermes voice bridge: installed, but it cannot start"
    else
        echo "==> Hermes voice bridge: not installed"
    fi
    echo "    ${why}"
fi

# ------------------------------------------------------------------ verify
if $DRY_RUN; then
    echo "==> Dry run complete. Nothing was written."
    if ! $SECRETS_OK; then
        echo "    A real run stops at the secrets (see the top of this output)."
        exit 1
    fi
    exit 0
fi

echo "==> Verifying"
STATUS=0
docker compose ps --format '{{.Name}} {{.State}} {{.Status}}' | sed 's/^/    /'

for url in "http://127.0.0.1:8000/api/v1/health" "http://127.0.0.1:3010" "http://127.0.0.1:19000/minio/health/live"; do
    code="$(curl -s --noproxy '*' -m 5 -o /dev/null -w '%{http_code}' "${url}" 2>/dev/null)" || true
    echo "    ${url}: HTTP ${code:-000}"
    [[ "${code}" == "200" ]] || { [[ "${url}" == *"3010"* && "${code}" == "307" ]] || STATUS=1; }
done

# The relay for a browser behind SSH forwards, when the override has it
# on. Each line is one way it has been seen or could be broken: published
# wider than loopback; not answering; the api without the secret (it then
# hands out no credential, and from a browser that looks like a dead
# forward); relay-only switched on, which ends every call; and the relay
# and the api holding different secrets, or the relay refusing the api's
# own address, either of which leaves every call from behind a forward
# silent while the rest of these pass.
if grep -q 'ENABLE_COTURN: "true"' docker-compose.override.yaml; then
    relay_ports="$(docker port dograh-turn-1 2>/dev/null | tr '\n' ' ')"
    relay_listeners="$(ss -Htln 'sport = :3478' 2>/dev/null | awk '{print $4}' | sort -u | tr '\n' ' ')"
    if [[ "${relay_ports}" == "3478/tcp -> 127.0.0.1:3478 " && "${relay_listeners}" == "127.0.0.1:3478 " ]]; then
        echo "    relay: published on 127.0.0.1:3478/tcp and nowhere else"
    else
        echo "    relay: expected 127.0.0.1:3478/tcp only; published: ${relay_ports:-nothing}; listening: ${relay_listeners:-nothing}"
        STATUS=1
    fi
    if python3 - <<'PY'
import os, socket, sys
# A STUN binding request over TCP: the smallest thing a TURN server answers.
request = b"\x00\x01\x00\x00\x21\x12\xa4\x42" + os.urandom(12)
try:
    with socket.create_connection(("127.0.0.1", 3478), timeout=5) as s:
        s.sendall(request)
        reply = s.recv(20)
except OSError:
    sys.exit(1)
sys.exit(0 if reply[:2] == b"\x01\x01" and reply[8:20] == request[8:20] else 1)
PY
    then
        echo "    relay: answers on that port"
    else
        echo "    relay: does not answer a STUN request on 127.0.0.1:3478"
        STATUS=1
    fi
    if docker compose exec -T api sh -c '[ -n "${TURN_SECRET}" ]' 2>/dev/null; then
        echo "    relay: the api has the relay's secret"
    else
        echo "    relay: the api has no TURN_SECRET, so it will hand out no credential"
        STATUS=1
    fi
    relay_health="$(curl -s --noproxy '*' -m 5 http://127.0.0.1:8000/api/v1/health 2>/dev/null || true)"
    if grep -q '"turn_enabled": *true' <<<"${relay_health}" && grep -q '"force_turn_relay": *false' <<<"${relay_health}"; then
        echo "    relay: the api offers it, and does not force every call through it"
    else
        echo "    relay: /api/v1/health does not say turn_enabled true and force_turn_relay false"
        STATUS=1
    fi
    # What a call from behind a forward does, from inside the api
    # container: a credential made the way the api makes one, a relay
    # asked for with it, and a packet each way between that relay and the
    # api's own address. The caller is held to its relayed address: left
    # its own as well, the two ends pair up directly inside the container
    # and the relay carries nothing, and the check passes against a relay
    # that refuses every peer. The secret is used there and never printed.
    if docker compose exec -T api python - <<'PY' >/dev/null 2>&1
import asyncio, base64, hashlib, hmac, os, time
import aioice

user = f"{int(time.time()) + 300}:deploy-check"
password = base64.b64encode(hmac.new(os.environ["TURN_SECRET"].encode(), user.encode(),
                                     hashlib.sha1).digest()).decode()

async def main():
    caller = aioice.Connection(ice_controlling=True, turn_server=("turn", 3478),
                               turn_username=user, turn_password=password, turn_transport="tcp",
                               transport_policy=aioice.TransportPolicy.RELAY)
    api = aioice.Connection(ice_controlling=False)
    await caller.gather_candidates()
    await api.gather_candidates()
    relays = [c for c in caller.local_candidates if c.type == "relay"]
    if not relays:
        raise SystemExit(1)
    for candidate in relays:
        await api.add_remote_candidate(candidate)
    await api.add_remote_candidate(None)
    for candidate in api.local_candidates:
        if candidate.type == "host":
            await caller.add_remote_candidate(candidate)
    await caller.add_remote_candidate(None)
    caller.remote_username, caller.remote_password = api.local_username, api.local_password
    api.remote_username, api.remote_password = caller.local_username, caller.local_password
    await asyncio.wait_for(asyncio.gather(caller.connect(), api.connect()), 15)
    await caller.sendto(b"to the api", 1)
    await asyncio.wait_for(api.recvfrom(), 5)
    await api.sendto(b"to the caller", 1)
    await asyncio.wait_for(caller.recvfrom(), 5)

asyncio.run(main())
PY
    then
        echo "    relay: takes the api's credential and carries packets both ways"
    else
        echo "    relay: a relayed path to the api could not be made (its secret or its"
        echo "    allowed range may not match the api's): docker compose logs turn --tail 30"
        STATUS=1
    fi
fi

if ! $SKIP_HERMES && [[ -n "${HERMES_BIN}" ]]; then
    echo "    hermes phone settings (read back):"
    "${HERMES_BIN}" config get plugins.entries.hermes-talk.settings 2>/dev/null | sed 's/^/        /' || true
fi

for u in "${UNITS[@]}"; do
    [[ -f "${UNIT_DIR}/${u}" ]] || continue
    state="$(systemctl --user is-active "${u}" 2>/dev/null || true)"
    echo "    ${u}: ${state}"
    [[ "${state}" == "active" ]] || STATUS=1
done

# Whenever the unit is installed, whether or not this run touched it: a
# bridge that lost its token or its key since is a dead voice line.
if [[ -f "${UNIT_DIR}/${VOICE_UNIT}" ]]; then
    sleep 2
    state="$(systemctl --user is-active "${VOICE_UNIT}" 2>/dev/null || true)"
    echo "    ${VOICE_UNIT}: ${state}"
    [[ "${state}" == "active" ]] || STATUS=1
fi
if [[ "${VOICE_STATE}" == "restart pending" ]]; then
    echo "    ${VOICE_UNIT}: still the previous bridge (see above)"
    STATUS=1
fi
if [[ "${VOICE_STATE}" == "ready" ]]; then
    # In live mode, reachable from the container, and Hermes takes its
    # key. No question is put to Hermes here.
    if ! BRIDGE_SCRIPT="${VOICE_LIB}/${VOICE_SCRIPT}" "${SCRIPT_DIR}/hermes-voice-smoke.sh" | sed 's/^/    /'; then
        STATUS=1
    fi
    if ! curl -s --noproxy '*' -m 5 http://172.17.0.1:8790/healthz | grep -q '"mode": "live"'; then
        echo "    the bridge on 172.17.0.1:8790 is not the live one"
        STATUS=1
    fi
fi

if [[ "${LINE_STATE}" == "ready" ]]; then
    # The short address, the way a browser asks for it: it has to hand
    # out the page that leads to the call page.
    if curl -s -m 10 "https://dograh.fold-leaffish.ts.net/" | grep -qF "url=${CALL_URL}\""; then
        echo "    https://dograh.fold-leaffish.ts.net/: leads to the call page"
    else
        echo "    https://dograh.fold-leaffish.ts.net/: does not lead to ${CALL_URL};"
        echo "    ./hermes-voice-provision.py writes the page that does"
        STATUS=1
    fi
    # The call page, on the UI's own address: this repo's page, beside it
    # the line.json the provisioning script wrote for its workflow, and
    # the UI still behind the rest of that port. Whether Dograh still has
    # a workflow of that number is not asked: this script holds no Dograh
    # key, and the page says so itself when a call finds none.
    if curl -s -m 10 "${CALL_URL}" | cmp -s - "${CALL_PAGE}"; then
        echo "    ${CALL_URL}: hands out ${CALL_PAGE}"
    else
        echo "    ${CALL_URL}: does not hand out ${CALL_PAGE}"
        STATUS=1
    fi
    line_workflow="$(curl -s -m 10 "${CALL_URL}line.json" | python3 -c '
import json, sys
try:
    line = json.load(sys.stdin)
    if type(line["workflow_id"]) is int and line["workflow_id"] > 0 and line["name"] == sys.argv[1]:
        print(line["workflow_id"])
except Exception:
    pass
' "$(sed -n 's/^WORKFLOW_NAME = "\(.*\)"$/\1/p' hermes-voice-provision.py)" || true)"
    if [[ -n "${line_workflow}" ]]; then
        echo "    ${CALL_URL}line.json: workflow ${line_workflow}, under the provisioning script's name"
    else
        echo "    ${CALL_URL}line.json: missing, or not what ./hermes-voice-provision.py writes"
        STATUS=1
    fi
    ui_root="$(curl -s -m 10 -L -o /dev/null -w '%{http_code} %{url_effective}' "https://dograh.fold-leaffish.ts.net:3010/" 2>/dev/null || true)"
    if [[ "${ui_root}" == "200 https://dograh.fold-leaffish.ts.net:3010/auth/login" ]]; then
        echo "    https://dograh.fold-leaffish.ts.net:3010/: still the Dograh UI"
    else
        echo "    https://dograh.fold-leaffish.ts.net:3010/: expected the UI's login, got ${ui_root:-nothing}"
        STATUS=1
    fi
fi

# The secrets the stack is now running on, against the dotfiles. One that
# this run generated, or that was never copied, is on this box only: a
# rebuild would make another, and a restored database would not open.
if ! $SKIP_SECRETS; then
    if ! "${SCRIPT_DIR}/sync-secrets.sh" --check 2>&1 | sed 's/^/    /'; then
        STATUS=1
    fi
fi

# The loopback checks above pass with the tailnet path broken. This is
# the path a browser actually takes, WebSocket upgrade included.
if ! $SERVE_OK; then
    echo "    tailscale serve: not fully asserted (see above)"
    STATUS=1
fi
if ! "${SCRIPT_DIR}/verify-tailscale-access.sh" | sed 's/^/    /'; then
    STATUS=1
fi

echo ""
if [[ ${STATUS} -ne 0 ]]; then
    echo "==> Deploy finished with failures. Check:"
    echo "    docker compose logs api --tail 50"
    echo "    journalctl --user -u batesste-dograh-phone-bridge -n 50"
    echo "    journalctl --user -u batesste-dograh-hermes-voice -n 50"
    echo "    docker compose logs turn --tail 50"
    echo "    ./sync-secrets.sh --check"
    exit 1
fi

echo "==> Done. Web voice: https://dograh.fold-leaffish.ts.net:3010 (tailnet only)"
case "${VOICE_STATE}" in
    ready)
        echo "    Voice line to Hermes: the bridge is running. Its Dograh side (credential,"
        echo "    tools, workflow) is ./hermes-voice-provision.py, when that changes."
        if [[ "${LINE_STATE}" == "ready" ]]; then
            echo "    Call it at https://dograh.fold-leaffish.ts.net/"
        fi
        ;;
    "not ready")
        echo "    Voice line to Hermes: the bridge cannot start (see above). Then"
        echo "    re-run this script, and ./hermes-voice-provision.py for the Dograh side."
        ;;
esac
case "${PHONE_STATE}" in
    ready)
        echo "    Phone mode: bridge and forward units running."
        ;;
    skipped)
        ;;
    *)
        echo "    Phone mode is not set up. None of it is needed for web voice. In order,"
        echo "    all by hand (it dials real numbers and costs money):"
        echo "      1. Dograh UI: a carrier with an owned phone number. Setup stops without"
        echo "         one, and the carrier has to reach Dograh from the internet, which"
        echo "         nothing here provides yet."
        if [[ "${PHONE_STATE}" == "no secrets" ]]; then
            echo "      2. hermes plugins config hermes-talk   # Dograh API key + bridge secret"
            echo "         (python3 -c 'import secrets; print(secrets.token_urlsafe(48))')"
        else
            echo "      2. (done) the two Phone secrets are entered"
        fi
        echo "      3. hermes talk phone setup             # interactive; switches Phone mode on"
        echo "      4. re-run this script                  # installs the bridge and forward units"
        echo "      5. hermes config set plugins.entries.hermes-talk.allow_gateway_injection true"
        echo "         (owner grant -- your call), then: hermes talk phone doctor"
        ;;
esac
