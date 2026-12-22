#!/usr/bin/env bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Check the voice bridge from where Dograh's tools will call it: inside the
# dograh-api container, with the bridge token, the way a tool call does.
#
#   1. /healthz answers from the host and from the container;
#   2. a request with a wrong token is refused;
#   3. a /turn with the right token gets an answer, which is handed over
#      once: /result for the same call then has nothing waiting;
#   4. a second, different question while one is running is not passed on,
#      and the first is still answered;
#   5. a request with no usable call id is refused.
#
# The token is read from the secrets file here and handed to the container
# in the environment, never on a command line, and is never printed. In
# stub mode the answer is a canned sentence and is shown; otherwise only
# its length is.

set -euo pipefail

SECRETS="${HOME}/.config/batesste-dograh/hermes-voice.secrets"
BRIDGE="${1:-http://172.17.0.1:8790}"
CONTAINER="${CONTAINER:-dograh-api-1}"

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

# Everything else from inside the container, with Python the image has.
if out="$(docker exec -e HERMES_VOICE_TOKEN -e BRIDGE="${BRIDGE}" -e MODE="${mode}" "${CONTAINER}" python -c '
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
run = "smoke-%d" % time.time()
start = time.time()
status, reply = call("/turn", {"message": "Please wait 2 seconds.", "run_id": run}, timeout=200)
took = time.time() - start
state = reply.get("state")
shown = repr(reply.get("say")) if mode == "stub" else "%d characters" % len(reply.get("say") or "")
report(status == 200 and state == "answered",
       f"a turn is answered: state {state!r} after {took:.0f}s, say {shown}")
status, again = call("/result", {"run_id": run})
report(status == 200 and again.get("state") == "failed",
       "an answer is handed over once: nothing is waiting afterwards")
status, none = call("/result", {"run_id": run + "-other"})
report(status == 200 and none.get("state") == "failed", "another call sees no answer of this one")

first = {}
def ask_first():
    first["reply"] = call("/turn", {"message": "Please wait 4 seconds.", "run_id": run + "-busy"},
                          timeout=200)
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

for bad in ("{{initial_context.workflow_run_id}}", "", ["x"], "two\nlines"):
    status, reply = call("/turn", {"message": "wait 1 second", "run_id": bad})
    if status != 400:
        break
report(status == 400, f"a request with no usable call id is refused (HTTP {status})")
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
