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

echo
if [ "$FAILED" -eq 0 ]; then echo "tests: OK"; else echo "tests: FAILED"; exit 1; fi
