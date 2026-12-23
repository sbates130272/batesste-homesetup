#!/usr/bin/env bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Offline tests for the voice bridge, its provisioning and the call page,
# run by CI and by hand. Nothing here reaches Hermes, Dograh or the
# network, and HOME is a scratch directory, so no real secret is read.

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
# The bridge archives the Hermes session of a test, and knows a test by
# the call id the smoke test or --test-tools made up for it.
if HOME="$T" python3 -B - "$DOGRAH" <<'PY'
import importlib.util, pathlib, re, sys

dograh = pathlib.Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("bridge", dograh / "hermes-voice-bridge.py")
bridge = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bridge)
made_up = [re.search(r'^\s*(?:run|call_id) = "(.+)" % time\.time\(\)$', (dograh / name).read_text(), re.M)
           for name in ("hermes-voice-smoke.sh", "hermes-voice-provision.py")]
sys.exit(0 if all(found and bridge.TEST_RUN_RE.match(found.group(1) % 1) for found in made_up) else 1)
PY
then
    ok "the bridge knows the call ids the smoke test and --test-tools make up"
else
    fail "the bridge knows the call ids the smoke test and --test-tools make up"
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
    "a thank-you with a question in it goes to Hermes, a bare one gets a sentence, and silence is ruled out":
        "nothing but hello, thanks or goodbye" in node["prompt"]
        and "comes with a thank-you or a greeting still goes to the tool" in node["prompt"]
        and "Never stay silent after the caller has spoken" in node["prompt"]
        and "other than hello, thanks or goodbye" not in node["prompt"],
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

echo "== the call page (voice-line/call.html)"
# What can be said of the page without a browser or the stack: where it
# loads from, what it reads, and that what the provisioning script writes
# for it and what deploy.sh serves for it agree. The provisioning
# script's writer runs for real, into the scratch HOME.
HOME="$T" python3 -B - "$DOGRAH" "$T/page.js" <<'PY' > "$T/page.out" 2>&1 || true
import importlib.util, json, pathlib, re, sys
from html.parser import HTMLParser

dograh, script_out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
source = (dograh / "voice-line" / "call.html").read_text(encoding="utf-8")


class Page(HTMLParser):
    def __init__(self):
        super().__init__()
        self.elements, self.text, self.open = [], {"script": [], "style": []}, None

    def handle_starttag(self, tag, attrs):
        self.elements.append((tag, dict(attrs)))
        if tag in self.text:
            self.open = tag
            self.text[tag].append("")

    def handle_endtag(self, tag):
        if tag == self.open:
            self.open = None

    def handle_data(self, data):
        if self.open:
            self.text[self.open][-1] += data


page = Page()
page.feed(source)
by_id = {a["id"]: (tag, a) for tag, a in page.elements if "id" in a}
places = [value or "" for tag, a in page.elements for name, value in a.items()
          if name in ("src", "href", "action", "formaction", "poster", "srcset", "data", "manifest")]
script = "".join(page.text["script"])
style = "".join(page.text["style"])
script_out.write_text(script)

spec = importlib.util.spec_from_file_location("provision", dograh / "hermes-voice-provision.py")
provision = importlib.util.module_from_spec(spec)
spec.loader.exec_module(provision)
provision.write_line(7, "some-agent")
home = pathlib.Path.home() / ".local" / "share" / "batesste-dograh" / "voice-line"
line = json.loads((home / "call" / "line.json").read_text())
landing = (home / "index.html").read_text()

deploy = (dograh / "deploy.sh").read_text()
mount = re.search(r"^CALL_MOUNT=(\S+)$", deploy, re.M).group(1)
logged = [l for l in script.splitlines() if "log(" in l and re.search(r"token|password|credential", l, re.I)]

checks = {
    "every src and href in the page is a path on its own origin":
        bool(places) and all(p.startswith("/") and not p.startswith("//") for p in places),
    "its one script and one style are inline, and it loads no other":
        len(page.text["script"]) == 1 and len(page.text["style"]) == 1
        and not any(tag in ("link", "iframe", "img", "object", "embed") for tag, _ in page.elements)
        and not re.search(r"url\(|@import", style),
    "the only outside address in it is the STUN server the Dograh UI uses too":
        re.findall(r"""["'`](?:(?:https?|wss?|stun|turns?):|//)[^"'`]*""", source)
        == ['"stun:stun.l.google.com:19302'] and "//" not in "".join(places),
    "it fits a phone: a viewport, safe-area insets, light and dark":
        any(tag == "meta" and a.get("name") == "viewport" and "width=device-width" in a.get("content", "")
            and "viewport-fit=cover" in a.get("content", "") for tag, a in page.elements)
        and "safe-area-inset-bottom" in style and "prefers-color-scheme: dark" in style,
    "the far end plays in an autoplay, playsinline audio element":
        by_id.get("far", ("", {}))[0] == "audio" and {"autoplay", "playsinline"} <= set(by_id["far"][1]),
    "Call and Mute are real buttons, Sign in a link to the UI's login, the status line is aria-live":
        all(by_id.get(i, ("", {}))[0] == "button" and by_id[i][1].get("type") == "button" for i in ("call", "mute"))
        and by_id.get("signin", ("", {}))[1].get("href") == "/auth/login"
        and by_id.get("status", ("", {}))[1].get("aria-live") == "polite",
    "the page asks for line.json beside itself and reads the two things in it":
        '"line.json"' in script and ".workflow_id" in script and "data.name" in script,
    "the provisioning script writes line.json with those two, where deploy.sh puts the page":
        line == {"workflow_id": 7, "name": "some-agent"}
        and 'CALL_DIR="${HOME}/.local/share/batesste-dograh/voice-line/call"' in deploy,
    "the short address forwards to the call page and no longer to the editor":
        f'content="0; url={provision.CALL}"' in landing and "/workflow/" not in landing,
    "deploy.sh serves the call directory, and only it, at the path that page forwards to":
        provision.CALL == f"{provision.UI}{mount}/"
        and '--set-path="${CALL_MOUNT}" "${call_target}"' in deploy
        and 'call_target="http://127.0.0.1:${LINE_PORT}/call/"' in deploy,
    "no log line of the page takes the token or the relay's credential":
        "log(" in script and not logged,
    "the script writes no HTML, stores nothing, and never reads a socket's address back":
        not re.search(r"innerHTML|outerHTML|insertAdjacentHTML|document\.write|localStorage"
                      r"|sessionStorage|indexedDB|document\.cookie|console\.|\.url\b", script),
    "a tap that follows the one that started a call does not cancel it":
        "Date.now() - call.at < 700" in script and "at: Date.now()" in script,
    "it refuses to run inside another page":
        "window.top !== window" in script,
}
for name, passed in checks.items():
    print(("ok    " if passed else "FAIL  ") + name)
PY
cat "$T/page.out"
grep -q '^FAIL\|Traceback' "$T/page.out" && FAILED=1
[ -s "$T/page.out" ] || fail "call page assertions ran"
if ! command -v node > /dev/null; then
    echo "skip  the page's script parses (no node here to check it with)"
elif node --check "$T/page.js" 2> "$T/node.out"; then
    ok "the page's script parses (node --check)"
else
    fail "the page's script parses (node --check)"; sed 's/^/      /' "$T/node.out"
fi

echo "== sync-secrets.sh"
# Three made-up files under neutral names stand in for dograh/.env, the
# bridge's secrets file and the dotfiles. Every value is made up here and
# has a hyphen or an "=" in any six characters of it, so that a part of
# one in the script's output cannot be mistaken for anything else.
S="$T/sync"
SYNC_LOG="$T/sync-all.out"
: > "$SYNC_LOG"
JWT=fx-Jq7-Zk2-mW9-Lp4 PG=fx-Pg3-Hd8-vN1-Ys6 REDIS='fx-Rd5=Kc2=tB7==' MINIO=fx-Mn4-Qe6-uA2-Wd9
TURN=fx-Tr8-Xb1-oF5-Gz3 BRIDGE=fx-Br2-Vj7-iH4-Nc6 KEY=dgr_fx-Ky9-Sm3-eL1 OTHER=fx-Ot6-Uw4-aP8-Cx2
PG2=fx-Pn1-Dk5-rS8-Vq2 BRIDGE2=fx-Bw3-Yf6-hJ9-Mt1 TURN2=fx-Tv4-Lg7-cR2-Ne5 REDIS2=fx-Rk8-Zs1-pD6-Xa3
SPACED='fx-Sp1 Ce2 fx-Dl3'
FIXTURE_VALUES=("$JWT" "$PG" "$REDIS" "$MINIO" "$TURN" "$BRIDGE" "$KEY" "$OTHER"
                "$PG2" "$BRIDGE2" "$TURN2" "$REDIS2" "$SPACED")
# A git that says it was run, in front of the real one.
mkdir -p "$T/fakebin"
printf '#!/bin/sh\ntouch "%s"\n' "$T/git-was-run" > "$T/fakebin/git"
chmod +x "$T/fakebin/git"

sync() {  # sync <file for its output> [option...]; the status is the script's
    local out="$1" rc=0
    shift
    PATH="$T/fakebin:$PATH" SECRETS_ENV="$S/dotfiles.conf" STACK_ENV="$S/box-stack.conf" \
        VOICE_SECRETS="$S/voice/box-voice.conf" "$DOGRAH/sync-secrets.sh" "$@" > "$out" 2>&1 || rc=$?
    cat "$out" >> "$SYNC_LOG"
    return "$rc"
}
fp() { printf '%s' "$1" | sha256sum | cut -c1-8; }
# A box that has all seven, and dotfiles that have none of them.
unmigrated() {
    rm -rf "$S"
    mkdir -p "$S/voice"
    printf '%s\n' '# Generated by dograh/deploy.sh.' "OSS_JWT_SECRET=$JWT" "POSTGRES_PASSWORD=$PG" \
        "REDIS_PASSWORD=$REDIS" 'MINIO_ROOT_USER=dograh' "MINIO_ROOT_PASSWORD=$MINIO" \
        "TURN_SECRET=$TURN" 'ENABLE_SIGNUP=true' 'OWNER_ADDED = kept, as it is' > "$S/box-stack.conf"
    printf '%s\n' "BRIDGE_TOKEN=$BRIDGE" "DOGRAH_API_KEY=$KEY" > "$S/voice/box-voice.conf"
    printf '%s\n' '# Credentials that are none of this script'"'"'s business.' \
        "OTHER_SERVICE_KEY=$OTHER" > "$S/dotfiles.conf"
    chmod 600 "$S/box-stack.conf" "$S/voice/box-voice.conf"
    chmod 640 "$S/dotfiles.conf"
}
# The same box once the dotfiles hold all seven.
migrated() {
    unmigrated
    printf '%s\n' "DOGRAH_OSS_JWT_SECRET=$JWT" "DOGRAH_POSTGRES_PASSWORD=$PG" "DOGRAH_REDIS_PASSWORD=$REDIS" \
        "DOGRAH_MINIO_ROOT_PASSWORD=$MINIO" "DOGRAH_TURN_SECRET=$TURN" "DOGRAH_VOICE_BRIDGE_TOKEN=$BRIDGE" \
        "DOGRAH_API_KEY=$KEY" >> "$S/dotfiles.conf"
}
# Nothing written means: every file as it was, none added, none gone.
snapshot() { rm -rf "$S.was"; cp -a "$S" "$S.was"; }
untouched() { diff -r "$S" "$S.was" > /dev/null 2>&1; }
check() {  # check <what is being claimed> <command...>
    local claim="$1"
    shift
    if "$@"; then ok "$claim"; else fail "$claim"; fi
}
count() { [ "$(grep -c -- "$2" "$3")" -eq "$1" ]; }  # count <n> <pattern> <file>
has() { grep -q -- "$1" "$2"; }                         # has <pattern> <file>
line() { grep -qxF -- "$1" "$2"; }                      # line <whole line> <file>
exits() {  # exits <status> <file for the output> [option...]
    local want="$1" rc=0
    shift
    sync "$@" || rc=$?
    [ "$rc" -eq "$want" ]
}

unmigrated; snapshot
check "secrets that are only on the box: the run goes through" exits 0 "$T/s-only.out"
check "... with a line for each of the seven" count 7 '^box only ' "$T/s-only.out"
check "... and one note, with the command that copies them" \
    eval 'count 1 "nowhere else" "$T/s-only.out" && has "sync-secrets.sh --to-dotfiles$" "$T/s-only.out"'
check "... and nothing written" untouched
check "--check fails while the box's copy is the only one" exits 1 "$T/s-only-check.out" --check
check "... and writes nothing" untouched

check "the migration's dry run names seven to copy" \
    eval 'exits 0 "$T/s-mdry.out" --to-dotfiles --dry-run && count 7 "^would copy " "$T/s-mdry.out"'
check "... and writes nothing" untouched
check "the migration goes through" exits 0 "$T/s-mig.out" --to-dotfiles
check "... each of the seven is in the dotfiles under its DOGRAH_ name" \
    eval 'line "DOGRAH_OSS_JWT_SECRET=$JWT" "$S/dotfiles.conf" && line "DOGRAH_POSTGRES_PASSWORD=$PG" "$S/dotfiles.conf" \
          && line "DOGRAH_REDIS_PASSWORD=$REDIS" "$S/dotfiles.conf" && line "DOGRAH_MINIO_ROOT_PASSWORD=$MINIO" "$S/dotfiles.conf" \
          && line "DOGRAH_TURN_SECRET=$TURN" "$S/dotfiles.conf" && line "DOGRAH_VOICE_BRIDGE_TOKEN=$BRIDGE" "$S/dotfiles.conf" \
          && line "DOGRAH_API_KEY=$KEY" "$S/dotfiles.conf" && count 7 "^DOGRAH_" "$S/dotfiles.conf"'
check "... what the dotfiles held before is still there, byte for byte, in front of it" \
    eval 'head -c "$(stat -c %s "$S.was/dotfiles.conf")" "$S/dotfiles.conf" | cmp -s - "$S.was/dotfiles.conf"'
check "... the dotfiles' file keeps its mode" [ "$(stat -c %a "$S/dotfiles.conf")" = 640 ]
check "... the box's two files are as they were" \
    eval 'cmp -s "$S/box-stack.conf" "$S.was/box-stack.conf" && cmp -s "$S/voice/box-voice.conf" "$S.was/voice/box-voice.conf"'
check "... it ends with the git commands, signed and signed off" \
    eval 'has "check-attr filter -- dotfiles.conf" "$T/s-mig.out" && has "add -- dotfiles.conf" "$T/s-mig.out" \
          && has "commit -s -S " "$T/s-mig.out"'
snapshot
check "a second migration has nothing to copy and appends nothing" \
    eval 'exits 0 "$T/s-mig2.out" --to-dotfiles && has "nothing to copy" "$T/s-mig2.out" && untouched'
check "after it the run prints seven 'same' lines, each with a length and a sha256 prefix" \
    eval 'exits 0 "$T/s-same.out" && count 7 "^same  *[A-Z_]*: [0-9]* chars, sha256:[0-9a-f]\{8\}$" "$T/s-same.out" \
          && has "POSTGRES_PASSWORD: ${#PG} chars, sha256:$(fp "$PG")$" "$T/s-same.out"'
check "... and --check passes" exits 0 "$T/s-same-check.out" --check
check "... and neither wrote anything" untouched
echo "DOGRAH_BRIDGE_TOKEN=$OTHER" >> "$S/dotfiles.conf"
check "DOGRAH_BRIDGE_TOKEN in the dotfiles is the Phone plugin's secret, not the bridge's token" \
    eval 'exits 0 "$T/s-phone.out" --check && has "^same  *BRIDGE_TOKEN:" "$T/s-phone.out"'

unmigrated
printf 'LAST_LINE=%s' "$OTHER" >> "$S/dotfiles.conf"
check "dotfiles with no final newline: the migration starts on a line of its own" \
    eval 'exits 0 "$T/s-nonl.out" --to-dotfiles && line "LAST_LINE=$OTHER" "$S/dotfiles.conf" \
          && line "DOGRAH_API_KEY=$KEY" "$S/dotfiles.conf"'

unmigrated
echo "DOGRAH_TURN_SECRET=$TURN" >> "$S/dotfiles.conf"; snapshot
check "the migration leaves a line that is there as it is and adds only the six that are missing" \
    eval 'exits 0 "$T/s-part.out" --to-dotfiles && count 1 "^DOGRAH_TURN_SECRET=" "$S/dotfiles.conf" \
          && count 7 "^DOGRAH_" "$S/dotfiles.conf" && count 6 "^copied " "$T/s-part.out" \
          && head -c "$(stat -c %s "$S.was/dotfiles.conf")" "$S/dotfiles.conf" | cmp -s - "$S.was/dotfiles.conf"'

unmigrated
echo "DOGRAH_TURN_SECRET=$TURN2" >> "$S/dotfiles.conf"; snapshot
check "the migration refuses when a DOGRAH_ name is there with another value" \
    exits 1 "$T/s-mdiff.out" --to-dotfiles
check "... naming the secret and both fingerprints" \
    has "^DIFFERS  *TURN_SECRET: the box has ${#TURN} chars, sha256:$(fp "$TURN"), the dotfiles have ${#TURN2} chars, sha256:$(fp "$TURN2")$" "$T/s-mdiff.out"
check "... and appends nothing, not even the six it could" untouched

migrated
rm -rf "$S/box-stack.conf" "$S/voice"; snapshot
check "a rebuilt box: the dry run names seven to write" \
    eval 'exits 0 "$T/s-rdry.out" --dry-run && count 7 "^would write " "$T/s-rdry.out"'
check "... and makes no file" untouched
check "a rebuilt box: the run goes through" \
    eval 'exits 0 "$T/s-rebuild.out" && count 7 "^written " "$T/s-rebuild.out"'
check "... the two files it makes are 0600, the bridge's in a 0700 directory" \
    eval '[ "$(stat -c %a "$S/box-stack.conf")" = 600 ] && [ "$(stat -c %a "$S/voice/box-voice.conf")" = 600 ] \
          && [ "$(stat -c %a "$S/voice")" = 700 ]'
check "... each holds its own secrets under the box's names, whole, an '=' in a value included" \
    eval 'line "OSS_JWT_SECRET=$JWT" "$S/box-stack.conf" && line "POSTGRES_PASSWORD=$PG" "$S/box-stack.conf" \
          && line "REDIS_PASSWORD=$REDIS" "$S/box-stack.conf" && line "MINIO_ROOT_PASSWORD=$MINIO" "$S/box-stack.conf" \
          && line "TURN_SECRET=$TURN" "$S/box-stack.conf" && count 5 "" "$S/box-stack.conf" \
          && line "BRIDGE_TOKEN=$BRIDGE" "$S/voice/box-voice.conf" && line "DOGRAH_API_KEY=$KEY" "$S/voice/box-voice.conf" \
          && count 2 "" "$S/voice/box-voice.conf"'
check "... no temp file is left beside them, and the dotfiles are as they were" \
    eval '[ "$(find "$S" -type f | wc -l)" -eq 3 ] && cmp -s "$S/dotfiles.conf" "$S.was/dotfiles.conf"'
check "... and the next run finds seven the same" \
    eval 'exits 0 "$T/s-rebuilt-again.out" && count 7 "^same " "$T/s-rebuilt-again.out"'

migrated
chmod 640 "$S/box-stack.conf"
sed -i '/^TURN_SECRET=/d' "$S/box-stack.conf"
printf 'NO_NEWLINE_AFTER=this' >> "$S/box-stack.conf"; snapshot
check "one secret missing from a file that is there: it is added" \
    eval 'exits 0 "$T/s-one.out" && count 1 "^written  *TURN_SECRET" "$T/s-one.out" && line "TURN_SECRET=$TURN" "$S/box-stack.conf"'
check "... on a line of its own, and every other line is as it was" \
    eval 'grep -v "^TURN_SECRET=" "$S/box-stack.conf" | cmp -s - <(cat "$S.was/box-stack.conf"; echo)'
check "... and the file keeps its mode" [ "$(stat -c %a "$S/box-stack.conf")" = 640 ]

migrated
sed -i "s/^DOGRAH_POSTGRES_PASSWORD=.*/DOGRAH_POSTGRES_PASSWORD=$PG2/" "$S/dotfiles.conf"
sed -i '/^TURN_SECRET=/d' "$S/box-stack.conf"
rm "$S/voice/box-voice.conf"; snapshot
check "a value that differs stops the run" exits 1 "$T/s-diff.out"
check "... naming the secret and both fingerprints" \
    has "^DIFFERS  *POSTGRES_PASSWORD: the box has ${#PG} chars, sha256:$(fp "$PG"), the dotfiles have ${#PG2} chars, sha256:$(fp "$PG2")$" "$T/s-diff.out"
check "... says to believe the box for one bound to stored data, and how to go either way" \
    eval 'has "Bound to stored data" "$T/s-diff.out" && has "Believe the box" "$T/s-diff.out" \
          && has "delete its DOGRAH_ line" "$T/s-diff.out" && has "--take-from-dotfiles NAME" "$T/s-diff.out"'
check "... and writes nothing at all: not the three that only the dotfiles have" \
    eval 'untouched && count 3 "^not written " "$T/s-diff.out"'
check "... in a dry run and in --check as well" \
    eval 'exits 1 "$T/s-diff-dry.out" --dry-run && exits 1 "$T/s-diff-check.out" --check && untouched'
migrated
sed -i "s/^DOGRAH_REDIS_PASSWORD=.*/DOGRAH_REDIS_PASSWORD=$REDIS2/" "$S/dotfiles.conf"
check "one that is only read at start is told apart: either side would work" \
    eval 'exits 1 "$T/s-diff-start.out" && has "either would work" "$T/s-diff-start.out" \
          && ! has "Believe the box" "$T/s-diff-start.out"'

migrated
chmod 640 "$S/box-stack.conf"
sed -i "s/^DOGRAH_POSTGRES_PASSWORD=.*/DOGRAH_POSTGRES_PASSWORD=$PG2/; s/^DOGRAH_VOICE_BRIDGE_TOKEN=.*/DOGRAH_VOICE_BRIDGE_TOKEN=$BRIDGE2/" "$S/dotfiles.conf"
snapshot
check "a rotation's dry run says what has to follow and writes nothing" \
    eval 'exits 0 "$T/s-take-dry.out" --take-from-dotfiles POSTGRES_PASSWORD --dry-run \
          && has "password postgres" "$T/s-take-dry.out" && untouched'
check "a rotation: the box takes the dotfiles' value of the one secret named" \
    eval 'exits 0 "$T/s-take.out" --take-from-dotfiles POSTGRES_PASSWORD && line "POSTGRES_PASSWORD=$PG2" "$S/box-stack.conf" \
          && count 1 "^POSTGRES_PASSWORD=" "$S/box-stack.conf"'
check "... on the line it was on, every other line as it was, the mode kept" \
    eval '[ "$(grep -n "^POSTGRES_PASSWORD=" "$S/box-stack.conf")" = "3:POSTGRES_PASSWORD=$PG2" ] \
          && grep -v "^POSTGRES_PASSWORD=" "$S/box-stack.conf" | cmp -s - <(grep -v "^POSTGRES_PASSWORD=" "$S.was/box-stack.conf") \
          && [ "$(stat -c %a "$S/box-stack.conf")" = 640 ]'
check "... the other secret that differs is left alone, and so are the dotfiles" \
    eval 'cmp -s "$S/voice/box-voice.conf" "$S.was/voice/box-voice.conf" && cmp -s "$S/dotfiles.conf" "$S.was/dotfiles.conf"'
check "... and it says to change the password inside Postgres before the deploy" \
    eval 'has "password postgres" "$T/s-take.out" && has "deploy.sh" "$T/s-take.out"'
check "a rotation of the bridge token, by its DOGRAH_ name: restart the bridge, then provision" \
    eval 'exits 0 "$T/s-take-bridge.out" --take-from-dotfiles DOGRAH_VOICE_BRIDGE_TOKEN \
          && line "BRIDGE_TOKEN=$BRIDGE2" "$S/voice/box-voice.conf" && line "DOGRAH_API_KEY=$KEY" "$S/voice/box-voice.conf" \
          && has "restart batesste-dograh-hermes-voice" "$T/s-take-bridge.out" \
          && has "hermes-voice-provision.py" "$T/s-take-bridge.out"'
snapshot
check "a rotation with nothing to take says so" \
    eval 'exits 0 "$T/s-take-same.out" --take-from-dotfiles BRIDGE_TOKEN && has "nothing to take" "$T/s-take-same.out" && untouched'
check "a rotation needs a name this script knows, and only one mode is taken at a time" \
    eval 'exits 1 "$T/s-take-bad.out" --take-from-dotfiles MINIO_ROOT_USER && exits 1 "$T/s-take-none.out" --take-from-dotfiles \
          && exits 1 "$T/s-two.out" --check --to-dotfiles && exits 2 "$T/s-unknown.out" --force && untouched'
unmigrated; snapshot
check "a rotation of a secret the dotfiles do not have is refused" \
    eval 'exits 1 "$T/s-take-absent.out" --take-from-dotfiles TURN_SECRET && untouched'

# Each secret is written another way in one of the two places.
unmigrated
printf '%s\n' "OSS_JWT_SECRET=$JWT" "POSTGRES_PASSWORD=$PG" "REDIS_PASSWORD=$REDIS" "MINIO_ROOT_PASSWORD=$MINIO" \
    "export TURN_SECRET='$TURN'" > "$S/box-stack.conf"
printf '%s\n' "  BRIDGE_TOKEN = $BRIDGE  " "DOGRAH_API_KEY=$KEY" > "$S/voice/box-voice.conf"
printf '%s\n' "DOGRAH_OSS_JWT_SECRET=\"$JWT\"" "export DOGRAH_POSTGRES_PASSWORD='$PG'" "DOGRAH_REDIS_PASSWORD = $REDIS" \
    "DOGRAH_TURN_SECRET=$TURN" "DOGRAH_VOICE_BRIDGE_TOKEN=$BRIDGE" >> "$S/dotfiles.conf"
printf 'DOGRAH_MINIO_ROOT_PASSWORD=%s\r\nDOGRAH_API_KEY=%s' "$MINIO" "$KEY" >> "$S/dotfiles.conf"
sync "$T/s-forms.out" --check || true
check "a value in double quotes is the value" has "^same  *OSS_JWT_SECRET:" "$T/s-forms.out"
check "... and so is one in single quotes after export" \
    eval 'has "^same  *POSTGRES_PASSWORD:" "$T/s-forms.out" && has "^same  *TURN_SECRET:" "$T/s-forms.out"'
check "spaces around the = are not part of a name or a value, and an = in a value is" \
    has "^same  *REDIS_PASSWORD: ${#REDIS} chars, sha256:$(fp "$REDIS")$" "$T/s-forms.out"
check "a carriage return at the end of a line is not part of the value" has "^same  *MINIO_ROOT_PASSWORD:" "$T/s-forms.out"
check "the bridge's file is read the way the bridge reads it, spaces and all" has "^same  *BRIDGE_TOKEN:" "$T/s-forms.out"
check "a last line with no newline is read" has "^same  *DOGRAH_API_KEY:" "$T/s-forms.out"
migrated
printf '%s\n' "BRIDGE_TOKEN=\"$BRIDGE\"" "DOGRAH_API_KEY=$KEY" > "$S/voice/box-voice.conf"
check "a BRIDGE_TOKEN in quotes is another token, as it is to the bridge" \
    eval 'exits 1 "$T/s-quoted.out" --check && has "^DIFFERS  *BRIDGE_TOKEN:" "$T/s-quoted.out"'

migrated
sed -i 's/^TURN_SECRET=.*/TURN_SECRET=/' "$S/box-stack.conf"
sed -i 's/^DOGRAH_API_KEY=.*/DOGRAH_API_KEY=/' "$S/dotfiles.conf"
check "an empty value on the box counts as none: its line takes the dotfiles' value" \
    eval 'exits 0 "$T/s-empty.out" && [ "$(grep -n "^TURN_SECRET=" "$S/box-stack.conf")" = "7:TURN_SECRET=$TURN" ]'
check "an empty value in the dotfiles counts as none: the box's copy is the only one" \
    has "^box only  *DOGRAH_API_KEY:" "$T/s-empty.out"

migrated
echo "POSTGRES_PASSWORD=$PG" >> "$S/box-stack.conf"
check "a name that is there twice with one value is that value" exits 0 "$T/s-dup-same.out" --check
migrated
echo "POSTGRES_PASSWORD=$PG2" >> "$S/box-stack.conf"
sed -i '/^TURN_SECRET=/d' "$S/box-stack.conf"; snapshot
check "a name that is there twice with two values is refused, and nothing is written" \
    eval 'exits 1 "$T/s-dup.out" && has "POSTGRES_PASSWORD is in .*box-stack.conf more than once" "$T/s-dup.out" && untouched'
unmigrated
printf '%s\n' "DOGRAH_TURN_SECRET=$TURN" "DOGRAH_TURN_SECRET=$TURN2" >> "$S/dotfiles.conf"; snapshot
check "... in the dotfiles too, where the migration then appends nothing" \
    eval 'exits 1 "$T/s-dup-dot.out" --to-dotfiles && has "DOGRAH_TURN_SECRET is in .*dotfiles.conf more than once" "$T/s-dup-dot.out" && untouched'

migrated
sed -i "s/^TURN_SECRET=.*/# TURN_SECRET=$TURN2/" "$S/box-stack.conf"
check "a line that is commented out is no secret, and stays" \
    eval 'exits 0 "$T/s-comment.out" && line "# TURN_SECRET=$TURN2" "$S/box-stack.conf" && line "TURN_SECRET=$TURN" "$S/box-stack.conf"'

migrated
rm -rf "$S/box-stack.conf" "$S/voice"
sed -i "s/^DOGRAH_TURN_SECRET=.*/DOGRAH_TURN_SECRET=\"$SPACED\"/" "$S/dotfiles.conf"; snapshot
check "a value that cannot be written bare is refused, and none of the other six is written" \
    eval 'exits 1 "$T/s-spaced.out" && has "place TURN_SECRET by hand" "$T/s-spaced.out" && untouched'
unmigrated
sed -i "s/^TURN_SECRET=.*/TURN_SECRET='$SPACED'/" "$S/box-stack.conf"; snapshot
check "... and the migration will not copy one either" \
    eval 'exits 1 "$T/s-spaced-mig.out" --to-dotfiles && untouched'

unmigrated
rm "$S/dotfiles.conf"; snapshot
check "no dotfiles file: a real run stops with the reason" \
    eval 'exits 1 "$T/s-nodot.out" && has "cannot be read" "$T/s-nodot.out" && has "git-crypt unlock" "$T/s-nodot.out"'
check "... a dry run notes it and goes on" \
    eval 'exits 0 "$T/s-nodot-dry.out" --dry-run && has "^note: .*cannot be read" "$T/s-nodot-dry.out"'
check "... --check fails, and the migration makes no file" \
    eval 'exits 1 "$T/s-nodot-check.out" --check && exits 1 "$T/s-nodot-mig.out" --to-dotfiles && untouched'
unmigrated
printf '\0GITCRYPT\0\0\0\2 %s' "$OTHER" > "$S/dotfiles.conf"; snapshot
check "dotfiles that are still git-crypt ciphertext are not read as text" \
    eval 'exits 1 "$T/s-locked.out" && has "git-crypt ciphertext" "$T/s-locked.out"'
check "... and the migration appends nothing to them" \
    eval 'exits 1 "$T/s-locked-mig.out" --to-dotfiles && untouched'

# One more run of each kind with tracing asked for by the caller, and
# with every program the script starts replaced by one that first writes
# down its arguments and its environment.
mkdir -p "$T/spybin"
printf '%s\n' '#!/bin/sh' '{ echo "argv: $0 $*"; env; } >> "$SPY_LOG"' \
    'PATH="$SPY_PATH"; export PATH; exec "${0##*/}" "$@"' > "$T/spybin/spy"
chmod +x "$T/spybin/spy"
for program in cat sha256sum cut head tail tr stat mktemp mv chmod mkdir readlink dirname basename rm; do
    ln -s spy "$T/spybin/$program"
done
cp "$T/fakebin/git" "$T/spybin/git"
watched() {  # watched <file for its output> [option...]
    local out="$1" real_path="$PATH"
    shift
    SPY_LOG="$T/spy.log" SPY_PATH="$real_path" PATH="$T/spybin:$real_path" SECRETS_ENV="$S/dotfiles.conf" \
        STACK_ENV="$S/box-stack.conf" VOICE_SECRETS="$S/voice/box-voice.conf" \
        bash -x "$DOGRAH/sync-secrets.sh" "$@" > "$out" 2>&1 || true
    cat "$out" >> "$SYNC_LOG"
}
unmigrated
watched "$T/s-w1.out" --to-dotfiles
rm -rf "$S/box-stack.conf" "$S/voice"
watched "$T/s-w2.out"
sed -i "s/^DOGRAH_POSTGRES_PASSWORD=.*/DOGRAH_POSTGRES_PASSWORD=$PG2/" "$S/dotfiles.conf"
watched "$T/s-w3.out"
watched "$T/s-w4.out" --take-from-dotfiles POSTGRES_PASSWORD
watched "$T/s-w5.out" --check
check "those runs did their work: a migration, a rebuild, a refusal, a rotation, a check" \
    eval 'count 7 "^copied " "$T/s-w1.out" && count 7 "^written " "$T/s-w2.out" && has "^DIFFERS " "$T/s-w3.out" \
          && has "^written: POSTGRES_PASSWORD" "$T/s-w4.out" && has "agree$" "$T/s-w5.out" \
          && has "^argv: .*/sha256sum" "$T/spy.log" && has "^argv: .*/mv -f " "$T/spy.log"'
check "tracing asked for by the caller is switched off before a value is read" \
    eval 'count 1 "^+" "$T/s-w1.out" && count 1 "^+" "$T/s-w4.out"'
# found <file>: a fixture value, or any six characters of one, is in it
found() {
    local value i
    for value in "${FIXTURE_VALUES[@]}"; do
        for ((i = 0; i + 6 <= ${#value}; i++)); do
            if grep -qF -- "${value:i:6}" "$1"; then return 0; fi
        done
    done
    return 1
}
check "no run printed a fixture value, or six characters of one" \
    eval '! found "$SYNC_LOG" && [ "$(wc -l < "$SYNC_LOG")" -gt 200 ]'
check "no program the script started was given one, as an argument or in its environment" \
    eval '! found "$T/spy.log" && [ "$(grep -c "^argv: " "$T/spy.log")" -gt 50 ]'
check "no run started git" [ ! -e "$T/git-was-run" ]

echo "== deploy.sh and the secrets"
# The order in the file is the order in a deploy.
at() { grep -n -- "$1" "$DOGRAH/deploy.sh" | head -n 1 | cut -d: -f1; }
check "deploy.sh syncs before the .env step, with --dry-run in a dry run, and checks while verifying" \
    eval '[ "$(at "sync-secrets.sh\" --dry-run 2>&1")" -lt "$(at "^echo \"==> Dograh .env\"")" ] \
          && [ "$(at "sync-secrets.sh\" 2>&1")" -lt "$(at "^echo \"==> Dograh .env\"")" ] \
          && [ "$(at "sync-secrets.sh\" --check 2>&1")" -gt "$(at "^echo \"==> Verifying\"")" ]'
# deploy.sh's own step, cut out of it and run on a neutral name: what it
# generates for a file that was there, for one the sync made just now,
# and for none.
sed -n '/^gen_secret() {$/,/^}$/p; /^STACK_SECRETS=/p; /^MADE=()$/p; /^fill_env() {$/,/^}$/p' "$DOGRAH/deploy.sh" > "$T/fill-env.sh"
fill() {  # fill <dry run: true|false> <file> <was there before: true|false>; prints MADE
    ( set -euo pipefail
      # shellcheck disable=SC2034  # read by the function cut out of deploy.sh
      DRY_RUN="$1"
      # shellcheck source=/dev/null
      . "$T/fill-env.sh"
      fill_env "$2" "$3"
      echo "made: ${MADE[*]}" )
}
F="$T/fill"
mkdir -p "$F"
printf '%s\n' "OSS_JWT_SECRET=$JWT" "REDIS_PASSWORD=$REDIS" "MINIO_ROOT_PASSWORD=$MINIO" > "$F/there.conf"
chmod 640 "$F/there.conf"
cp -p "$F/there.conf" "$F/there.was"
check "a file from before the deploy is given the relay's secret and nothing else that is missing" \
    eval '[ "$(fill false "$F/there.conf" true)" = "made: TURN_SECRET" ] && count 1 "^TURN_SECRET=[0-9a-f]\{64\}$" "$F/there.conf" \
          && ! has "^POSTGRES_PASSWORD=" "$F/there.conf" && ! has "^MINIO_ROOT_USER=" "$F/there.conf" \
          && grep -v "^TURN_SECRET=" "$F/there.conf" | cmp -s - "$F/there.was"'
cp -p "$F/there.conf" "$F/there.was"
check "... and is left alone once it has one" \
    eval '[ "$(fill false "$F/there.conf" true)" = "made: " ] && cmp -s "$F/there.conf" "$F/there.was"'
printf '%s\n' "OSS_JWT_SECRET=$JWT" "POSTGRES_PASSWORD=$PG" "REDIS_PASSWORD=$REDIS" > "$F/synced.conf"
chmod 600 "$F/synced.conf"
cp -p "$F/synced.conf" "$F/synced.was"
check "a file the sync made just now: only what the dotfiles lacked is generated, and the two settings added" \
    eval '[ "$(fill false "$F/synced.conf" false)" = "made: MINIO_ROOT_PASSWORD TURN_SECRET" ] \
          && head -n 3 "$F/synced.conf" | cmp -s - "$F/synced.was" \
          && count 1 "^MINIO_ROOT_PASSWORD=[0-9a-f]\{64\}$" "$F/synced.conf" && count 1 "^TURN_SECRET=[0-9a-f]\{64\}$" "$F/synced.conf" \
          && line "MINIO_ROOT_USER=dograh" "$F/synced.conf" && line "ENABLE_SIGNUP=true" "$F/synced.conf" \
          && count 7 "" "$F/synced.conf" && [ "$(stat -c %a "$F/synced.conf")" = 600 ]'
check "no file at all: all five are generated, 0600, as before" \
    eval '[ "$(fill false "$F/none.conf" false)" = "made: OSS_JWT_SECRET POSTGRES_PASSWORD REDIS_PASSWORD MINIO_ROOT_PASSWORD TURN_SECRET" ] \
          && count 5 "^[A-Z_]*\(SECRET\|PASSWORD\)=[0-9a-f]\{64\}$" "$F/none.conf" && line "MINIO_ROOT_USER=dograh" "$F/none.conf" \
          && line "ENABLE_SIGNUP=true" "$F/none.conf" && [ "$(stat -c %a "$F/none.conf")" = 600 ]'
check "a dry run says what it would generate and makes no file" \
    eval '[ "$(fill true "$F/dry.conf" false)" = "made: OSS_JWT_SECRET POSTGRES_PASSWORD REDIS_PASSWORD MINIO_ROOT_PASSWORD TURN_SECRET" ] \
          && [ ! -e "$F/dry.conf" ]'

echo
if [ "$FAILED" -eq 0 ]; then echo "tests: OK"; else echo "tests: FAILED"; exit 1; fi
