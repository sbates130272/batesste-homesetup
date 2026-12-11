#!/usr/bin/env bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Offline tests for the deploy scripts, run by CI and by hand. Everything
# happens in a scratch directory against the fixtures beside this file;
# nothing here reads ~/.hermes or the dotfiles, and no credential is real.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HERMES="$(dirname "$HERE")"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
FAILED=0

ok()   { echo "ok    $*"; }
fail() { echo "FAIL  $*"; FAILED=1; }
expect() {  # expect <description> <pattern> <file>
    if grep -qE -- "$2" "$3"; then ok "$1"; else fail "$1"; sed 's/^/        /' "$3"; fi
}

echo "== apply-model-config.py"
cp "$HERE/config.fixture.yaml" "$T/config.yaml"
apply() { "$HERMES/apply-model-config.py" --config "$T/config.yaml" --profiles "$T/profiles" "$@"; }

apply --dry-run > "$T/dry.out"
expect "dry run shows a diff"                '^\+\+\+ config.yaml \(merged\)' "$T/dry.out"
cmp -s "$HERE/config.fixture.yaml" "$T/config.yaml" \
    && ok "dry run wrote nothing" || fail "dry run wrote nothing"
if grep -q 'fixture-secret-do-not-print' "$T/dry.out"; then
    fail "diff redacts inline credentials"
else
    ok "diff redacts inline credentials"
fi

apply > "$T/apply.out"
apply > "$T/again.out"
expect "second apply is a no-op"             'already matches the overlays' "$T/again.out"

python3 - "$T/config.yaml" <<'PY' > "$T/assert.out" 2>&1 || true
import sys, yaml
c = yaml.safe_load(open(sys.argv[1]))
checks = {
    "model routed to the named provider": c["model"].get("provider") == "snoc-strix"
        and "base_url" not in c["model"] and "api_key" not in c["model"],
    "fallback chain restored": len(c.get("fallback_providers") or []) == 2,
    "stale mcp server removed": "stale-npx" not in c["mcp_servers"] and "github" in c["mcp_servers"],
    "legacy custom_providers removed": "custom_providers" not in c,
    "dead keys removed": "hooks[0]" not in c["skills"] and "whatsapp" not in c["display"]
        and "request_timeout_seconds" not in c["providers"]["snoc-strix"],
    "installer keys untouched": c["display"]["skin"] == "daylight" and c["timezone"] == "America/Edmonton",
    "plugins appended, defaults kept": c["plugins"]["enabled"][:2] == ["google", "qqbot"]
        and "hermes-talk" in c["plugins"]["enabled"],
    "webapp asserted": c["webapp"]["port"] == 9119 and c["webapp"]["host"] == "127.0.0.1",
    "bridge port asserted": c["platforms"]["whatsapp"]["extra"]["bridge_port"] == 3020,
    "dashboard credentials untouched": c["dashboard"]["basic_auth"]["password_hash"] == "fixture-secret-do-not-print",
}
for name, passed in checks.items():
    print(("ok    " if passed else "FAIL  ") + name)
PY
cat "$T/assert.out"
grep -q '^FAIL\|Traceback' "$T/assert.out" && FAILED=1
[ -s "$T/assert.out" ] || fail "config assertions ran"

backups=$(find "$T/backups/config" -name 'config.yaml.deploy.*' | wc -l)
[ "$backups" -eq 1 ] && ok "one backup for one change" || fail "one backup for one change (found $backups)"
[ -z "$(find "$T" -maxdepth 1 -name 'config.yaml.bak*')" ] \
    && ok "no backup beside the config" || fail "no backup beside the config"

echo "== sync-secrets.sh"
cp "$HERE/dotfiles.fixture" "$T/dotfiles"
cp "$HERE/agent-env.fixture" "$T/agent"
# Both verification endpoints point at a closed port, so the script takes
# its documented "could not reach, syncing without verification" path.
sync() {
    SECRETS_ENV="$T/dotfiles" HERMES_ENV="$T/agent" \
    LEMONADE_URL=http://127.0.0.1:9 GITHUB_API=http://127.0.0.1:9 \
        "$HERMES/sync-secrets.sh" "$@" 2>&1
}

sync --dry-run > "$T/sdry.out"
expect "dry run names what would change"     'would update: .*LEMONADE_API_KEY' "$T/sdry.out"
cmp -s "$HERE/agent-env.fixture" "$T/agent" \
    && ok "dry run wrote nothing" || fail "dry run wrote nothing"
if grep -qE 'fixture-(lemonade|github|ha)-value' "$T/sdry.out"; then
    fail "output never contains a value"
else
    ok "output never contains a value"
fi

sync > "$T/sapply.out"
sync > "$T/sagain.out"
expect "second sync is a no-op"              'already matches' "$T/sagain.out"
expect "values projected"                    '^LEMONADE_API_KEY=fixture-lemonade-value$' "$T/agent"
expect "derived key written"                 '^VOICE_TOOLS_OPENAI_KEY=fixture-lemonade-value$' "$T/agent"
expect "github token renamed"                '^GITHUB_PERSONAL_ACCESS_TOKEN=fixture-github-value$' "$T/agent"
expect "optional token projected"            '^HOMEASSISTANT_TOKEN=fixture-ha-value$' "$T/agent"
expect "absent optional token reported"      'FIREFLY_API_TOKEN is not in' "$T/sapply.out"
expect "API server pinned to loopback"       '^API_SERVER_HOST=127.0.0.1$' "$T/agent"
expect "unrelated lines survive"             '^KEEP_ME=1$' "$T/agent"
expect "commented lines survive"             '^# TELEGRAM_BOT_TOKEN=' "$T/agent"
if grep -q 'ANTHROPIC_API_KEY' "$T/agent"; then
    fail "nothing else is copied from the dotfiles"
else
    ok "nothing else is copied from the dotfiles"
fi
sbackups=$(find "$T/backups/config" -name 'env.deploy.*' | wc -l)
[ "$sbackups" -eq 1 ] && ok "one backup for one change" || fail "one backup for one change (found $sbackups)"

echo "== check-env.sh"
if HERMES_ENV="$T/agent" "$HERMES/check-env.sh" > "$T/env.out" 2>&1; then
    fail "missing required variable fails the check"
else
    ok "missing required variable fails the check"
fi
expect "the missing name is reported"        'MISSING +FIREFLY_API_TOKEN' "$T/env.out"
expect "a generated key variable is flagged" 'HERMES_CUSTOM_EXAMPLE_API_KEY' "$T/env.out"
if grep -qE 'fixture-[a-z]+-value' "$T/env.out"; then
    fail "check prints names only"
else
    ok "check prints names only"
fi
printf 'FIREFLY_API_TOKEN=x\nAPI_SERVER_KEY=x\nWHATSAPP_HOME_CHANNEL=x\n' >> "$T/agent"
sed -i '/^HERMES_CUSTOM_/d' "$T/agent"
HERMES_ENV="$T/agent" "$HERMES/check-env.sh" > "$T/env2.out" 2>&1 \
    && ok "complete file passes" || { fail "complete file passes"; sed 's/^/        /' "$T/env2.out"; }

echo
if [ "$FAILED" -ne 0 ]; then echo "tests: FAILED"; exit 1; fi
echo "tests: OK"
