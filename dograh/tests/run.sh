#!/usr/bin/env bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Offline tests for the voice bridge and its provisioning, run by CI and by
# hand. Nothing here reaches Hermes, Dograh or the network, and HOME is a
# scratch directory, so no real secret is read.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOGRAH="$(dirname "$HERE")"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
FAILED=0

ok()   { echo "ok    $*"; }
fail() { echo "FAIL  $*"; FAILED=1; }

echo "== hermes-voice-bridge.py"
python3 -B "$HERE/test_bridge.py" "$DOGRAH/hermes-voice-bridge.py" || FAILED=1

echo "== how the bridge starts"
# A scratch HOME: no secrets file, then one with a token, then a key to Hermes.
bridge() { HOME="$T" python3 -B "$DOGRAH/hermes-voice-bridge.py" "$@"; }
rc=0; bridge --check-config > "$T/none.out" 2>&1 || rc=$?
[ "$rc" -eq 78 ] && ok "no secrets file is a configuration error (exit 78)" \
    || fail "no secrets file is a configuration error (exit 78), not $rc"
bridge --init-secrets > "$T/init.out" 2>&1 && bridge --check-config \
    && ok "after --init-secrets the bridge could start" || fail "after --init-secrets the bridge could start"
if grep -q "$(sed -n 's/^BRIDGE_TOKEN=//p' "$T/.config/batesste-dograh/hermes-voice.secrets")" "$T/init.out"; then
    fail "--init-secrets does not print the token"
else
    ok "--init-secrets does not print the token"
fi
rc=0; bridge --check-config --live > "$T/nokey.out" 2>&1 || rc=$?
[ "$rc" -eq 78 ] && grep -q 'API_SERVER_KEY' "$T/nokey.out" \
    && ok "live mode without a key to Hermes is a configuration error" \
    || fail "live mode without a key to Hermes is a configuration error"
mkdir -p "$T/.hermes"
printf 'OTHER=1\nexport API_SERVER_KEY="not-a-real-key-0123456789"\n' > "$T/.hermes/.env"
bridge --check-config --live > "$T/key.out" 2>&1 \
    && ok "with a key line the live bridge could start" || fail "with a key line the live bridge could start"
if grep -rq 'not-a-real-key' "$T"/*.out; then
    fail "the key is never printed"
else
    ok "the key is never printed"
fi
rc=0; bridge --check-config --allow not-a-range > /dev/null 2>&1 || rc=$?
[ "$rc" -eq 78 ] && ok "a bad --allow is a configuration error too" || fail "a bad --allow is a configuration error too (exit $rc)"
rc=0; bridge --live --stub > /dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] && ok "--live and --stub together are refused" || fail "--live and --stub together are refused"
rc=0; bridge > /dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] && ok "a mode has to be named" || fail "a mode has to be named"

echo "== hermes-voice-provision.py"
# The greeting is said by Dograh; the bridge has to know it to recognise it
# coming back through a microphone.
if [ "$(sed -n 's/^GREETING = //p' "$DOGRAH/hermes-voice-provision.py")" = \
     "$(sed -n 's/^GREETING = //p' "$DOGRAH/hermes-voice-bridge.py")" ]; then
    ok "the bridge and the agent have the same greeting"
else
    fail "the bridge and the agent have the same greeting"
fi
# What it would send, with no network and no secrets.
HOME="$T" python3 -B "$DOGRAH/hermes-voice-provision.py" --print-payloads > "$T/payloads.json"
python3 - "$T/payloads.json" <<'PY' > "$T/payloads.out" 2>&1 || true
import json, re, sys
d = json.load(open(sys.argv[1]))
tools = {t["name"]: t["definition"] for t in d["tools"]}
node = d["workflow_definition"]["nodes"][0]["data"]
events = {name: [m["event"] for m in t["messages"]] for name, t in tools.items()}
checks = {
    "the two tools have this script's own names":
        sorted(tools) == ["hermes_voice_ask", "hermes_voice_result"],
    "both tools carry the call id as a preset, not as something the model fills in":
        all([p["name"] for p in t["config"]["preset_parameters"]] == ["run_id"]
            and "run_id" not in [p["name"] for p in t["config"]["parameters"]]
            for t in tools.values()),
    "a tool call is given longer than the bridge's long poll and less than Dograh's limit":
        all(150000 < t["config"]["timeout_ms"] < 180000 for t in tools.values()),
    "asking speaks at once; waiting again does not, so an answer that is there is heard first":
        events["hermes_voice_ask"][0] == "start" and "start" not in events["hermes_voice_result"],
    "the caller is muted while an answer is read out":
        node["allow_interrupt"] is False,
    "the prompt names both tools and every state the bridge returns":
        all(word in node["prompt"] for word in
            ("hermes_voice_ask", "hermes_voice_result", "answered", "failed", "pending", "busy", "echo")),
    "it has the model collect the answer after pending and after busy, and not after an echo":
        bool(re.search(r"If state is pending,[^.]*hermes_voice_result", node["prompt"])
             and re.search(r"If state is busy,[^.]*if there is any[^.]*hermes_voice_result", node["prompt"])
             and not re.search(r"If state is echo,[^.]*hermes_voice_result", node["prompt"])),
    "the token is a placeholder":
        d["credential"]["credential_data"]["token"] == "<BRIDGE_TOKEN>",
}
for name, passed in checks.items():
    print(("ok    " if passed else "FAIL  ") + name)
PY
cat "$T/payloads.out"
grep -q '^FAIL\|Traceback' "$T/payloads.out" && FAILED=1
[ -s "$T/payloads.out" ] || fail "provisioning payload assertions ran"

echo
if [ "$FAILED" -eq 0 ]; then echo "tests: OK"; else echo "tests: FAILED"; exit 1; fi
