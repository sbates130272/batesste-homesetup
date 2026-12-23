#!/usr/bin/env bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Check the voice bridge from where Dograh's tools will call it: inside the
# dograh-api container, with the bridge token, the way a tool call does.
#
# Always:
#   1. /healthz answers from the host and from the container;
#   2. a request with a wrong token is refused;
#   3. a request with no usable call id is refused;
#   4. /result for a call that asked nothing has nothing waiting.
#
# Against a stub bridge, which answers from a timer:
#   5. a /turn gets an answer, which is handed over once;
#   6. a second, different question while one is running is not passed on,
#      and the first is still answered.
#
# Against a live bridge a /turn is a real question to Hermes, so:
#   5. Hermes is up and takes the bridge's key (the bridge's own check);
#   6. only with SMOKE_LIVE_TURN=1: one small question is asked, and the
#      answer has to come back fit to read aloud. That leaves one Hermes
#      session behind, which the bridge titles "Voice line test, <when>"
#      and archives once the answer is in, so it is not in the chat list.
#
# The token is read from the secrets file here and handed to the container
# in the environment, never on a command line, and is never printed. A
# stub's answer is a canned sentence and is shown; of a live answer only
# the length is.

set -euo pipefail

SECRETS="${HOME}/.config/batesste-dograh/hermes-voice.secrets"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BRIDGE="${1:-http://172.17.0.1:8790}"
CONTAINER="${CONTAINER:-dograh-api-1}"
# The bridge script to ask about Hermes: the installed one checks the
# installed bridge.
BRIDGE_SCRIPT="${BRIDGE_SCRIPT:-${HERE}/hermes-voice-bridge.py}"

if [[ ! -r "${SECRETS}" ]]; then
    echo "FAIL  cannot read ${SECRETS}: run hermes-voice-bridge.py --init-secrets" >&2
    echo "RESULT: FAILED"
    exit 1
fi
# Read the way the bridge reads it: spaces around the name, the "=" and
# the value do not count.
HERMES_VOICE_TOKEN="$(sed -n 's/^[[:space:]]*BRIDGE_TOKEN[[:space:]]*=[[:space:]]*//p' "${SECRETS}" \
    | sed 's/[[:space:]]*$//' | head -n 1 || true)"
if [[ -z "${HERMES_VOICE_TOKEN}" ]]; then
    echo "FAIL  no BRIDGE_TOKEN in ${SECRETS}" >&2
    echo "RESULT: FAILED"
    exit 1
fi
export HERMES_VOICE_TOKEN

FAILURES=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAILURES=$((FAILURES + 1)); }

mode="$(curl -s --noproxy '*' -m 5 "${BRIDGE}/healthz" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("mode",""))' 2>/dev/null || true)"
if [[ -n "${mode}" ]]; then
    pass "bridge answers on ${BRIDGE} from the host (mode: ${mode})"
else
    fail "bridge does not answer on ${BRIDGE} from the host"
fi

if [[ "${mode}" == live ]]; then
    if said="$("${BRIDGE_SCRIPT}" --check-hermes 2>&1)"; then
        pass "${said}"
    else
        fail "${said:-the bridge script could not check Hermes}"
    fi
fi

# Everything else from inside the container, with Python the image has.
if out="$(docker exec -e HERMES_VOICE_TOKEN -e BRIDGE="${BRIDGE}" -e MODE="${mode}" \
        -e LIVE_TURN="${SMOKE_LIVE_TURN:-}" "${CONTAINER}" python -c '
import json, os, threading, time, urllib.error, urllib.request

bridge, token, mode = os.environ["BRIDGE"], os.environ["HERMES_VOICE_TOKEN"], os.environ["MODE"]

def call(path, body=None, auth=token, timeout=10):
    """(status, body). Status 0 means the bridge could not be reached."""
    data = None if body is None else json.dumps(body).encode()
    headers = {"Content-Type": "application/json"}
    if body is not None:
        headers["Authorization"] = "Bearer " + auth
    req = urllib.request.Request(bridge + path, data=data, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read())
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read())
        except ValueError:
            return e.code, {}
    except (OSError, ValueError):
        return 0, {}

ok = True
def report(good, text):
    global ok
    ok = ok and good
    print(("PASS  " if good else "FAIL  ") + text)

status, _ = call("/healthz")
report(status == 200, f"bridge answers from inside the container (HTTP {status})")
status, refused = call("/turn", {"message": "wait 1 second", "run_id": "smoke"}, auth="wrong-token")
report(status == 401 and refused.get("state") == "failed",
       f"a wrong token is refused (HTTP {status})")
for bad in ("{{initial_context.workflow_run_id}}", "", ["x"], "two\nlines"):
    status, reply = call("/turn", {"message": "wait 1 second", "run_id": bad})
    if status != 400:
        break
report(status == 400, f"a request with no usable call id is refused (HTTP {status})")
run = "smoke-%d" % time.time()
status, none = call("/result", {"run_id": run + "-other"})
report(status == 200 and none.get("state") == "failed", "a call that asked nothing has nothing waiting")

def one_turn(message):
    """Ask, check the answer and that it is handed over once. Returns it."""
    start = time.time()
    status, reply = call("/turn", {"message": message, "run_id": run}, timeout=170)
    while status == 200 and reply.get("state") == "pending" and time.time() - start < 600:
        status, reply = call("/result", {"run_id": run}, timeout=170)
    took = time.time() - start
    state, say = reply.get("state"), reply.get("say") or ""
    shown = repr(say) if mode == "stub" else "%d characters" % len(say)
    report(status == 200 and state == "answered",
           f"a turn is answered: state {state!r} after {took:.0f}s, say {shown}")
    status, again = call("/result", {"run_id": run})
    report(status == 200 and again.get("state") == "failed",
           "an answer is handed over once: nothing is waiting afterwards")
    return say

if mode == "stub":
    one_turn("Please wait 2 seconds.")
    first = {}
    def ask_first():
        first["reply"] = call("/turn", {"message": "Please wait 4 seconds.", "run_id": run + "-busy"},
                              timeout=170)
    worker = threading.Thread(target=ask_first)
    worker.start()
    time.sleep(1)
    status, second = call("/turn", {"message": "Something else entirely.", "run_id": run + "-busy"})
    got = second.get("state")
    report(status == 200 and got == "busy",
           f"a different question while one is running is not passed on (state {got!r})")
    worker.join()
    status, reply = first["reply"]
    report(status == 200 and reply.get("state") == "answered", "and the first question is still answered")
elif os.environ.get("LIVE_TURN") == "1":
    say = one_turn("This is a test of the voice line. Reply with the one word ready.")
    fit = 0 < len(say) <= 700 and not any(c in say for c in "*#|`\n")
    report(fit, "the answer is fit to read aloud: one line, no markdown, not too long")
else:
    print("SKIP  no question was sent to Hermes (set SMOKE_LIVE_TURN=1 to ask one)")
raise SystemExit(0 if ok else 1)
' 2>&1)"; then
    printf '%s\n' "${out}"
else
    printf '%s\n' "${out}"
    FAILURES=$((FAILURES + 1))
fi

if [[ "${FAILURES}" -eq 0 ]]; then
    echo "RESULT: ALL CHECKS PASSED"
else
    echo "RESULT: FAILED"
    exit 1
fi
