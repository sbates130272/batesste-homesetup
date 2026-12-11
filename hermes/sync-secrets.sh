#!/bin/bash
# Project the credentials Hermes needs from the stow-managed dotfiles into
# ~/.hermes/.env.
#
# ~/.secrets.env is the source of truth for these across the fleet. Hermes
# cannot read it directly: providers.<name>.key_env and the MCP config's
# ${VAR} references only name environment variables, and pointing the units
# at ~/.secrets.env wholesale would hand ANTHROPIC_API_KEY, the AWS pair,
# the other GitHub tokens and HF_TOKEN to an agent that has a local shell
# tool. So this copies exactly the variables Hermes needs and nothing else:
#
#   LEMONADE_API_KEY          -> inference, plus the two STT vars
#   GH_TOKEN_SBATES130272     -> GITHUB_PERSONAL_ACCESS_TOKEN, for the
#                                github MCP server
#   HOMEASSISTANT_TOKEN       -> same name, when the dotfiles have it
#   FIREFLY_API_TOKEN         -> same name, when the dotfiles have it
#
# It also pins API_SERVER_HOST to loopback and writes the tailnet proxy
# exemption; neither is a secret, both live in the same file.
#
# Only the personal token is projected. GH_TOKEN_STEBATES_AMDENG is AMD's
# and stays out of the agent's reach; sbates130272 is the account Hermes
# should ever act as.
#
# The copy is what rotted in September 2026: the key was rotated on
# snoc-strix and in the dotfiles, ~/.hermes/.env kept the old value, and
# every model call 401'd for twelve days. Run this from deploy.sh after
# any rotation, and let lemonade_health.sh catch it if someone forgets.
#
# The key is never printed. Only a sha256 prefix is, which is enough to
# compare both ends without disclosing anything.

set -euo pipefail

SECRETS="${SECRETS_ENV:-$HOME/.secrets.env}"
HERMES_ENV="${HERMES_ENV:-$HOME/.hermes/.env}"
LEMONADE_URL="${LEMONADE_URL:-https://snoc-strix.fold-leaffish.ts.net:13305}"
GITHUB_API="${GITHUB_API:-https://api.github.com}"

DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

die() { echo "error: $*" >&2; exit 1; }

[ -r "$SECRETS" ] || die "$SECRETS not readable -- is the dotfiles git-crypt unlocked?"
[ -w "$HERMES_ENV" ] || die "$HERMES_ENV not writable -- is Hermes installed?"

# grep for the assignment rather than sourcing: ~/.secrets.env holds
# credentials this script has no business having in its environment.
read_var() {
  local name="$1" line
  line=$(grep -m1 "^${name}=" "$SECRETS" || true)
  [ -n "$line" ] || die "$name not found in $SECRETS"
  printf '%s' "${line#*=}" | tr -d '"'"'"'\r\n'
}

fingerprint() { printf '%s' "$1" | sha256sum | cut -c1-8; }

KEY=$(read_var LEMONADE_API_KEY)
[ ${#KEY} -ge 16 ] || die "LEMONADE_API_KEY in $SECRETS looks too short (${#KEY} chars)"

echo "dotfiles LEMONADE_API_KEY: ${#KEY} chars, sha256:$(fingerprint "$KEY")"

# Confirm the key the dotfiles hold is the key the server accepts before
# writing it anywhere. A sync that faithfully copies a dead key is worse
# than no sync -- it looks like it worked.
if code=$(curl -sS -m 15 --noproxy '*' -o /dev/null -w '%{http_code}' \
            -H "Authorization: Bearer $KEY" "$LEMONADE_URL/api/v1/health" 2>/dev/null); then
  case "$code" in
    200) echo "lemonade $LEMONADE_URL: accepted (HTTP 200)" ;;
    401|403) die "lemonade rejected this key (HTTP $code) -- rotate the dotfiles copy first" ;;
    *) echo "warning: lemonade returned HTTP $code -- syncing anyway" >&2 ;;
  esac
else
  echo "warning: could not reach $LEMONADE_URL -- syncing without verification" >&2
fi

# `hermes model` and the dashboard's endpoint form each mint their own
# variable for a custom endpoint's key (HERMES_CUSTOM_<host>_<hash>_API_KEY,
# HERMES_PROVIDER_<name>_<hash>_API_KEY) and point config.yaml at it. That
# is a copy of the Lemonade key this script does not rotate. models.yaml
# names LEMONADE_API_KEY and apply-model-config.py re-asserts it, so such
# a variable is unreferenced after a deploy -- but say so, because one that
# is still referenced is the September outage with a longer name.
if grep -qE '^HERMES_(CUSTOM|PROVIDER)_[A-Z0-9_]+_API_KEY=' "$HERMES_ENV"; then
  echo "note: $HERMES_ENV holds a Hermes-generated endpoint key variable:"
  grep -oE '^HERMES_(CUSTOM|PROVIDER)_[A-Z0-9_]+_API_KEY' "$HERMES_ENV" | sed 's/^/        /'
  echo "      it is not rotated here. Run apply-model-config.py so nothing reads it."
fi

# The github MCP server reads this via a ${GITHUB_PERSONAL_ACCESS_TOKEN}
# reference in mcp.yaml. The copy that used to sit in ~/.hermes/.env was a
# hand-placed classic PAT that had since been revoked, so the server
# authenticated against nothing -- the same drift that killed the Lemonade
# key, and invisible for the same reason. Projecting it from the dotfiles
# is what stops it happening a third time.
GH_TOKEN=$(read_var GH_TOKEN_SBATES130272)
[ ${#GH_TOKEN} -ge 16 ] || die "GH_TOKEN_SBATES130272 looks too short (${#GH_TOKEN} chars)"

echo "dotfiles GH_TOKEN_SBATES130272: ${#GH_TOKEN} chars, sha256:$(fingerprint "$GH_TOKEN")"

if code=$(curl -sS -m 15 --noproxy '*' -o /dev/null -w '%{http_code}' \
            -H "Authorization: Bearer $GH_TOKEN" "$GITHUB_API/user" 2>/dev/null); then
  case "$code" in
    200) echo "github $GITHUB_API/user: accepted (HTTP 200)" ;;
    401|403) die "github rejected this token (HTTP $code) -- rotate the dotfiles copy first" ;;
    *) echo "warning: github returned HTTP $code -- syncing anyway" >&2 ;;
  esac
else
  echo "warning: could not reach $GITHUB_API -- syncing without verification" >&2
fi

# Everything below edits a private copy and compares it with the live
# file at the end. Until December 2026 this wrote a backup on every run,
# changed or not, and a dozen had piled up beside the live file, each
# holding a full set of keys.
WORK=$(mktemp); chmod 600 "$WORK"
trap 'rm -f "$WORK" "$WORK.new"' EXIT
cat "$HERMES_ENV" > "$WORK"

set_var() {
  local name="$1" value="$2"
  if grep -q "^${name}=" "$WORK"; then
    # Written via awk, not sed, so characters special to sed's
    # replacement text cannot corrupt a key.
    awk -v n="$name" -v v="$value" \
      'index($0, n "=") == 1 { print n "=" v; next } { print }' "$WORK" > "$WORK.new"
    cat "$WORK.new" > "$WORK"
  else
    printf '%s=%s\n' "$name" "$value" >> "$WORK"
  fi
}

# Credentials Hermes needs that this script cannot verify and that may
# not be in the dotfiles yet. Projected under the same name when they
# are; left exactly as they are when they are not, with a line saying so,
# because a hand-placed copy is the one that rots.
project_optional() {
  local name="$1" line value
  line=$(grep -m1 "^${name}=" "$SECRETS" || true)
  if [ -z "$line" ]; then
    echo "note: $name is not in $SECRETS -- the copy Hermes reads is hand-placed"
    return 0
  fi
  value=$(printf '%s' "${line#*=}" | tr -d '"'"'"'\r\n')
  set_var "$name" "$value"
  echo "dotfiles $name: ${#value} chars, sha256:$(fingerprint "$value")"
}

# A proxy exemption for the tailnet. snoc-beelink has no proxy, so this
# is inert here; it stays because it costs nothing and a machine that
# does have one answers tailnet requests with a tinyproxy 500.
NOPROXY='snoc-strix.fold-leaffish.ts.net,.ts.net,localhost,127.0.0.1'

# Speech-to-text is routed to Lemonade's Whisper (see voice.yaml), and
# Hermes reads those two from the environment rather than from config.
set_var LEMONADE_API_KEY "$KEY"
set_var VOICE_TOOLS_OPENAI_KEY "$KEY"
set_var STT_OPENAI_BASE_URL "$LEMONADE_URL/api/v1"
set_var NO_PROXY "$NOPROXY"
set_var no_proxy "$NOPROXY"
set_var GITHUB_PERSONAL_ACCESS_TOKEN "$GH_TOKEN"

# Not a secret, but it lives in the same file and nothing else writes it.
# The API server on 8642 used to listen on every interface, with only a
# bearer key in front of an agent that has a local shell. Everything
# known to call it is on this host. To serve the LAN again, change it
# here: a value edited in place is put back by the next deploy.
set_var API_SERVER_HOST 127.0.0.1

project_optional HOMEASSISTANT_TOKEN
project_optional FIREFLY_API_TOKEN

# Names only: which variables differ from the live file.
changed=$(awk -F= '
  NR == FNR { if ($0 ~ /^[A-Za-z_][A-Za-z0-9_]*=/) live[$1] = $0; next }
  $0 ~ /^[A-Za-z_][A-Za-z0-9_]*=/ && live[$1] != $0 { printf "%s ", $1 }
' "$HERMES_ENV" "$WORK")

if [ -z "$changed" ]; then
  echo "$HERMES_ENV already matches -- nothing to do"
  exit 0
fi

if [ "$DRY_RUN" = 1 ]; then
  echo "--dry-run: would update: $changed"
  echo "--dry-run: $HERMES_ENV not modified"
  exit 0
fi

# Beside Hermes' own config backups, and only five: each one holds live
# keys, so fewer copies is the point.
BACKUP_DIR="$(dirname "$HERMES_ENV")/backups/config"
mkdir -p "$BACKUP_DIR"
cp -p "$HERMES_ENV" "$BACKUP_DIR/env.deploy.$(date +%Y%m%d-%H%M%S)"
find "$BACKUP_DIR" -maxdepth 1 -name 'env.deploy.*' -printf '%f\n' | sort | head -n -5 \
  | while IFS= read -r old; do rm -f "$BACKUP_DIR/$old"; done

cat "$WORK" > "$HERMES_ENV"
chmod 600 "$HERMES_ENV"

echo "updated in $HERMES_ENV: $changed"
echo "restart to pick it up: systemctl --user restart hermes-gateway"
