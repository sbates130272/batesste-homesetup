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
# ~/.hermes/.env is not the only copy on the box. Each profile agent has
# a file of its own under profiles/<name>/, and a few scripts and the
# agents read the Firefly token from secrets/firefly-api-token.txt. Both
# follow the dotfiles too: a profile's file gets the new value of every
# variable above that it already carries, and the token file is rewritten
# when it is there and holds another token.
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
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
hermes_home=$(dirname "$HERMES_ENV")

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

# Everything below edits private copies and compares them with the live
# files at the end. Until December 2026 this wrote a backup on every run,
# changed or not, and a dozen had piled up beside the live file, each
# holding a full set of keys.
WORK=$(mktemp); chmod 600 "$WORK"
SCRATCH=("$WORK" "$WORK.new")
trap 'rm -f "${SCRATCH[@]}"' EXIT
cat "$HERMES_ENV" > "$WORK"

put_var() {  # put_var <file> <name> <value>
  local file="$1" name="$2" value="$3"
  if grep -q "^${name}=" "$file"; then
    # Written via awk, not sed, so characters special to sed's
    # replacement text cannot corrupt a key.
    awk -v n="$name" -v v="$value" \
      'index($0, n "=") == 1 { print n "=" v; next } { print }' "$file" > "$WORK.new"
    cat "$WORK.new" > "$file"
  else
    # A file with no final newline would get the name glued to its last line.
    [ -z "$(tail -c1 "$file")" ] || echo >> "$file"
    printf '%s=%s\n' "$name" "$value" >> "$file"
  fi
}

# What this run projects, by name. The profiles' copies and the Firefly
# token file are brought into line with the same values further down.
OWNED=()
declare -A OWNED_VALUE=()
set_var() {
  OWNED+=("$1")
  OWNED_VALUE[$1]="$2"
  put_var "$WORK" "$1" "$2"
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

# Whether a name is still read by a config: the live main and profile
# configs, or any overlay in this repo (the source of truth the next
# apply re-asserts). Whole-word match, so one name that is a prefix of
# another does not vouch for it.
referenced() {  # referenced <name>
  local name="$1" f
  for f in "$hermes_home"/config.yaml "$hermes_home"/profiles/*/config.yaml \
          "$HERE"/*.yaml "$HERE"/profiles/*/overlay.yaml; do
    if [ -f "$f" ] && grep -qw -- "$name" "$f"; then
      return 0
    fi
  done
  return 1
}

# `hermes model` and the dashboard's endpoint form each mint their own
# variable for a custom endpoint's key (HERMES_CUSTOM_<host>_<hash>_API_KEY,
# HERMES_PROVIDER_<name>_<hash>_API_KEY) and point config.yaml at it. That
# is a copy of the Lemonade key this script does not rotate; models.yaml
# names LEMONADE_API_KEY and apply-model-config.py re-asserts it, so an
# unreferenced one is pruned from every env file this script touches --
# the main one and the profiles' copies alike. A referenced one stays,
# and says so: that is the September outage with a longer name, and
# pruning it is what would cause it.
prune_strays() {  # prune_strays <file>: echoes the names it pruned
  local file="$1" name out=() strays
  strays=$(grep -oE '^HERMES_(CUSTOM|PROVIDER)_[A-Z0-9_]+_API_KEY' "$file" | sort -u || true)
  [ -n "$strays" ] || return 0
  while IFS= read -r name; do
    if referenced "$name"; then
      echo "warning: $name is still referenced by a config -- leaving it in place" >&2
      continue
    fi
    # Removed with awk, as put_var writes: the name is a literal, never
    # a pattern, and the "=" anchor keeps a shorter name from taking a
    # longer one's line with it.
    awk -v n="$name" 'index($0, n "=") != 1' "$file" > "$WORK.new"
    cat "$WORK.new" > "$file"
    out+=("$name")
  done <<<"$strays"
  if [ ${#out[@]} -gt 0 ]; then
    printf '%s ' "${out[@]}"
  fi
  return 0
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

# differs <live file> <edited copy>: names only, the variables whose
# lines are not the same in the two.
differs() {
  awk -F= '
    NR == FNR { if ($0 ~ /^[A-Za-z_][A-Za-z0-9_]*=/) live[$1] = $0; next }
    $0 ~ /^[A-Za-z_][A-Za-z0-9_]*=/ && live[$1] != $0 { printf "%s ", $1 }
  ' "$1" "$2"
}

# Every file this run would change: the live path, its edited copy, the
# names that differ and the names pruned from it.
TARGETS=() COPIES=() NAMES=() DROPPED=()
dropped=$(prune_strays "$WORK")
changed=$(differs "$HERMES_ENV" "$WORK")
if [ -n "$changed" ] || [ -n "$dropped" ]; then
  TARGETS+=("$HERMES_ENV"); COPIES+=("$WORK"); NAMES+=("$changed"); DROPPED+=("$dropped")
else
  echo "$HERMES_ENV already matches -- nothing to do"
fi

# A profile agent reads the file in its own directory and no other.
# `hermes profile create` copies this one into it, and from then on the
# copy was nobody's: a key rotated in the dotfiles reached the default
# agent and left the profiles on the old one. Each copy gets the new
# value of every variable it already carries. It is given no variable it
# does not have: what a profile holds is decided where the profile is
# made, not here.
HOME_DIR=$(dirname "$HERMES_ENV")
for profile_env in "$HOME_DIR"/profiles/*/"$(basename "$HERMES_ENV")"; do
  [ -f "$profile_env" ] || continue
  copy=$(mktemp); chmod 600 "$copy"; SCRATCH+=("$copy")
  cat "$profile_env" > "$copy"
  for name in "${OWNED[@]}"; do
    if grep -q "^${name}=" "$copy"; then
      put_var "$copy" "$name" "${OWNED_VALUE[$name]}"
    fi
  done
  dropped=$(prune_strays "$copy")
  changed=$(differs "$profile_env" "$copy")
  if [ -n "$changed" ] || [ -n "$dropped" ]; then
    TARGETS+=("$profile_env"); COPIES+=("$copy"); NAMES+=("$changed"); DROPPED+=("$dropped")
  else
    echo "$profile_env already matches -- nothing to do"
  fi
done

# The reports and the SimpleFIN scripts in the agent's workspace, and the
# agents themselves, read the Firefly token from a file of its own. It is
# one more copy, so it follows the dotfiles as well: but only where the
# file is already there, since whether a box has one is not decided here.
TOKEN_FILE="${FIREFLY_TOKEN_FILE:-$HOME_DIR/secrets/firefly-api-token.txt}"
TOKEN_STALE=0
if [ -n "${OWNED_VALUE[FIREFLY_API_TOKEN]:-}" ] && [ -f "$TOKEN_FILE" ]; then
  if [ "$(tr -d ' \r\n' < "$TOKEN_FILE")" = "${OWNED_VALUE[FIREFLY_API_TOKEN]}" ]; then
    echo "$TOKEN_FILE already matches -- nothing to do"
  else
    TOKEN_STALE=1
  fi
fi

if [ ${#TARGETS[@]} -eq 0 ] && [ "$TOKEN_STALE" = 0 ]; then
  exit 0
fi

if [ "$DRY_RUN" = 1 ]; then
  for i in "${!TARGETS[@]}"; do
    if [ -n "${NAMES[$i]}" ]; then
      if [ "${TARGETS[$i]}" = "$HERMES_ENV" ]; then
        echo "--dry-run: would update: ${NAMES[$i]}"
      else
        echo "--dry-run: would update in ${TARGETS[$i]}: ${NAMES[$i]}"
      fi
    fi
    if [ -n "${DROPPED[$i]}" ]; then
      echo "--dry-run: would prune from ${TARGETS[$i]}: ${DROPPED[$i]}"
    fi
  done
  [ "$TOKEN_STALE" = 0 ] || echo "--dry-run: would update: $TOKEN_FILE"
  echo "--dry-run: nothing modified"
  exit 0
fi

# Beside each agent's own config backups, and only five: each one holds
# live keys, so fewer copies is the point.
write_env() {  # write_env <live file> <edited copy>
  local live="$1" copy="$2" backups
  backups="$(dirname "$live")/backups/config"
  mkdir -p "$backups"
  cp -p "$live" "$backups/env.deploy.$(date +%Y%m%d-%H%M%S)"
  find "$backups" -maxdepth 1 -name 'env.deploy.*' -printf '%f\n' | sort | head -n -5 \
    | while IFS= read -r old; do rm -f "$backups/$old"; done
  cat "$copy" > "$live"
  chmod 600 "$live"
}

for i in "${!TARGETS[@]}"; do
  write_env "${TARGETS[$i]}" "${COPIES[$i]}"
  if [ -n "${NAMES[$i]}" ]; then
    echo "updated in ${TARGETS[$i]}: ${NAMES[$i]}"
  fi
  if [ -n "${DROPPED[$i]}" ]; then
    echo "pruned from ${TARGETS[$i]}: ${DROPPED[$i]}"
  fi
done
if [ "$TOKEN_STALE" = 1 ]; then
  # No backup: the dotfiles hold this value, and the one it replaces is
  # the token that was rotated out.
  printf '%s\n' "${OWNED_VALUE[FIREFLY_API_TOKEN]}" > "$TOKEN_FILE"
  chmod 600 "$TOKEN_FILE"
  echo "updated: $TOKEN_FILE"
fi
NEEDS_RESTART=0
for i in "${!TARGETS[@]}"; do
  if [ -n "${NAMES[$i]}" ]; then NEEDS_RESTART=1; fi
done
# A prune alone needs no restart: nothing read the variable, and the
# running agent keeps a copy of one it never uses until the next start.
if [ "$NEEDS_RESTART" = 1 ] || [ "$TOKEN_STALE" = 1 ]; then
  echo "restart to pick it up: systemctl --user restart hermes-gateway"
fi
