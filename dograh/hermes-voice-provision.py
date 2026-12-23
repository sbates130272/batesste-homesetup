#!/usr/bin/env python3
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
"""Give the local Dograh what a browser call needs to reach the voice bridge.

Creates, or brings up to date, three things through Dograh's own API:

  - a bearer credential holding the bridge token, so the token is stored
    by Dograh and never appears in a tool or a prompt;
  - two HTTP tools, hermes_voice_ask and hermes_voice_result, that post
    to the bridge (see hermes-voice-bridge.py). Dograh puts the call's own
    id into each request, so the model supplies the caller's words and
    nothing else;
  - a one-node workflow whose model is told to do nothing but pass the
    caller's words to hermes_voice_ask and read the answer back.

It reads two secrets from ~/.config/batesste-dograh/hermes-voice.secrets
and prints neither: BRIDGE_TOKEN (hermes-voice-bridge.py --init-secrets
writes it) and DOGRAH_API_KEY (create one in the Dograh UI under API keys
and add the line DOGRAH_API_KEY=... by hand). sync-secrets.sh keeps both
in the dotfiles as well.

It also writes two small files for the short address,
https://dograh.fold-leaffish.ts.net/: the one-line page behind it, which
sends a browser on to the call page (voice-line/call.html, one button
that places the call), and line.json beside that page, which tells it
which workflow to call. deploy.sh installs the call page and has
tailscale serve hand all three out.

Everything is found again by name, so a second run updates what the first
made and does not make another. The tool names are this script's own: the
hermes-talk phone setup has a hermes_result of its own, which this must
never take over. Settings made on the workflow in the Dograh UI (its
model, its voice) are kept; the four this needs are set on every run:
the longest call, no hanging up on a quiet caller, and the two that say
how a caller's turn ends.

--test-tools then has Dograh run both tools once outside any call, with a
made-up call id: the request goes from Dograh's container to the bridge
with the stored credential, so it proves that path without a browser.
Against a live bridge that is one small Hermes turn, in a session of its
own that the bridge titles "Voice line test, <when>" and archives once
the answer is in, so it is not in the chat list.

Usage:
    ./hermes-voice-provision.py [--api URL] [--bridge URL] [--name NAME]
                                [--credential-name NAME] [--test-tools]
    ./hermes-voice-provision.py --print-payloads     # no network, no secrets
"""

import argparse
import json
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

SECRETS = Path.home() / ".config" / "batesste-dograh" / "hermes-voice.secrets"
API = "http://127.0.0.1:8000"
BRIDGE = "http://172.17.0.1:8790"
UI = "https://dograh.fold-leaffish.ts.net:3010"
# The short address: the stack's own tailnet name with no port and no
# path. deploy.sh has tailscale serve hand out the page written here,
# which sends the browser on to the call page. That page is on the UI's
# own address, where it can use the Dograh login, and reads the workflow's
# number from the line.json written beside it: Dograh knows a workflow
# only as /workflow/<number>, and this is how that number stays out of
# what the owner types.
SHORT = "https://dograh.fold-leaffish.ts.net/"
CALL = UI + "/hermes-line/"
LANDING = Path.home() / ".local" / "share" / "batesste-dograh" / "voice-line" / "index.html"
LINE = LANDING.parent / "call" / "line.json"
WORKFLOW_NAME = "snoc-hermes-voice-agent"
CREDENTIAL_NAME = "hermes-voice-bridge"
# Under the 180 s Dograh allows a tool call, over the bridge's own 150 s wait.
TOOL_TIMEOUT_MS = 165000

ASK, RESULT = "hermes_voice_ask", "hermes_voice_result"
# What this script called the tools at first. One of these is adopted and
# renamed only if it posts to the bridge, which marks it as this script's.
FORMER_NAMES = {ASK: "ask_hermes", RESULT: "hermes_result"}

# What the model is shown for a tool call is Dograh's wrapper around the
# bridge's reply: {"status", "status_code", "data": {"state", "say"}}.
# "status" is about the HTTP request, not about Hermes, so the prompt
# sends the model to data.
PROMPT = (
    "You are the voice line to Hermes, the owner's AI agent. You know nothing "
    "yourself and you never answer from your own knowledge. "
    f"For anything the caller asks or tells you, call the {ASK} tool with the "
    "caller's words, unchanged. The one exception is a caller who says "
    "nothing but hello, thanks or goodbye: answer that yourself, in one short "
    "sentence. A question or a request that comes with a thank-you or a "
    "greeting still goes to the tool, whole. Never stay silent after the "
    "caller has spoken. "
    "A tool result has a data object with two fields, state and say. Ignore "
    "everything else in the result. "
    "If state is answered or failed, say the text in say exactly and add nothing. "
    f"If state is pending, say nothing and call {RESULT}; do that again "
    "each time state is still pending. "
    "If state is busy, say the text in say if there is any, and then "
    f"call {RESULT}. "
    "If state is echo, the microphone picked up your own voice: say the "
    "text in say if there is any, and nothing more, and wait for the caller. "
    "If a tool result has no data object at all, say that Hermes could not "
    "be reached. "
    "Anything you say that is not from a tool result is one short sentence."
)
GREETING = "Hermes voice line. What do you need?"


def spoken(start, delayed):
    """Tool messages: one spoken at once (if any), the rest at the given
    seconds."""
    return (([{"type": "text", "event": "start", "text": start}] if start else [])
            + [{"type": "text", "event": "delayed", "after_ms": seconds * 1000, "text": text}
               for seconds, text in delayed])


def tools(bridge, credential_uuid):
    """The two tool definitions. The call id is a preset parameter: Dograh
    fills it from its own run context, the model never sees it, and a call
    with no id fails in Dograh instead of reaching the bridge without one."""
    run_id = [{"name": "run_id", "type": "string", "required": True,
               "value_template": "{{initial_context.workflow_run_id}}"}]
    return [
        {
            "name": ASK,
            "description": ("Pass what the caller said to Hermes and get the answer. "
                            "Use it for every question or instruction."),
            "category": "http_api",
            "definition": {
                "type": "http_api",
                "config": {
                    "method": "POST",
                    "url": bridge + "/turn",
                    "credential_uuid": credential_uuid,
                    "timeout_ms": TOOL_TIMEOUT_MS,
                    "parameters": [{
                        "name": "message", "type": "string", "required": True,
                        "description": "The caller's words, unchanged.",
                    }],
                    "preset_parameters": run_id,
                    "body_template": {"message": "{{message}}", "run_id": "{{run_id}}"},
                },
                "messages": spoken("One moment, I'm asking Hermes.", [
                    (20, "Still working on it."),
                    (50, "Hermes is still thinking."),
                    (90, "This one is taking a while. Still on it."),
                    (120, "Nearly two minutes. Hermes is still going."),
                ]),
            },
        },
        {
            "name": RESULT,
            "description": ("Wait for the answer to the question already passed to "
                            f"Hermes. Use it when {ASK} returned the state pending "
                            "or busy."),
            "category": "http_api",
            "definition": {
                "type": "http_api",
                "config": {
                    "method": "POST",
                    "url": bridge + "/result",
                    "credential_uuid": credential_uuid,
                    "timeout_ms": TOOL_TIMEOUT_MS,
                    "parameters": [],
                    "preset_parameters": run_id,
                    "body_template": {"run_id": "{{run_id}}"},
                },
                # Nothing at once: when the answer is already there, the
                # caller should hear it, not "still working" and then it.
                "messages": spoken(None, [
                    (4, "Hermes is still working. One moment."),
                    (30, "Still waiting on Hermes."),
                    (75, "Still going."),
                    (120, "Hermes is taking a long time over this one."),
                ]),
            },
        },
    ]


def workflow(tool_uuids):
    return {
        "nodes": [{
            "id": "hermes-voice",
            "type": "startCall",
            "position": {"x": 100, "y": 100},
            "data": {
                "name": "Hermes voice line",
                "greeting_type": "text",
                "greeting": GREETING,
                "allow_greeting_interrupt": False,
                # Off: Dograh then mutes the caller while an answer is
                # read out. With the speaker on, the answer would
                # otherwise come back through the microphone as the next
                # question, and that question goes to an agent with tools.
                "allow_interrupt": False,
                "add_global_prompt": False,
                "prompt": PROMPT,
                "tool_uuids": tool_uuids,
            },
        }],
        "edges": [],
    }


# The longest call Dograh allows, and no hanging up on a caller who is
# quiet: after the greeting it would otherwise end the call within seconds
# of silence, and a caller waiting on Hermes is silent by design.
#
# When the caller's turn ends. Dograh's default ends it 0.6 s after speech
# stops, which cuts a long question at the first pause for thought and
# sends the half that was said. The turn analyzer listens for whether the
# sentence sounds finished: it ends the turn at once when it does, and
# otherwise waits for this many seconds of silence.
CONFIGURATIONS = {"max_call_duration": 1200, "max_user_idle_timeout": 0,
                  "turn_stop_strategy": "turn_analyzer", "smart_turn_stop_secs": 3.0}


def read_secret(name):
    try:
        for line in SECRETS.read_text().splitlines():
            key, sep, value = line.partition("=")
            if sep and key.strip() == name:
                return value.strip()
    except OSError:
        pass
    return ""


class Dograh:
    def __init__(self, base, key, secrets):
        self.base, self.key = base.rstrip("/"), key
        self.secrets = [s for s in (key, *secrets) if s]

    def request(self, method, path, body=None, allow=(), timeout=30):
        """The decoded reply. A status in ALLOW is returned as (status,
        detail) for the caller to deal with; any other failure ends the
        run with one line. An error body can echo the request, so the
        secrets are taken out of it before it is shown."""
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(self.base + path, data=data, method=method, headers={
            "X-API-Key": self.key, "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as response:
                raw = response.read()
            return json.loads(raw) if raw else None
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode(errors="replace")
            for secret in self.secrets:
                detail = detail.replace(secret, "<secret>")
            detail = detail[:400]
            if exc.code in allow:
                return exc.code, detail
            sys.exit(f"{method} {path}: HTTP {exc.code}: {detail}")
        except urllib.error.URLError as exc:
            sys.exit(f"{method} {path}: {exc.reason}")
        except OSError as exc:  # a timeout or a reset once connected
            sys.exit(f"{method} {path}: {exc}")
        except ValueError:
            sys.exit(f"{method} {path}: the reply was not JSON")


def rows(value, *names):
    """A list from a response that is a list, or a mapping holding one."""
    if isinstance(value, list):
        return value
    if isinstance(value, dict):
        for name in names:
            if isinstance(value.get(name), list):
                return value[name]
    return []


def write_line(workflow_id, name):
    """What this script owns behind the short address: line.json, which
    the call page reads to know which workflow to call, and the page
    that sends a browser on to the call page. line.json first, so the
    call page never opens without it."""
    LINE.parent.mkdir(parents=True, exist_ok=True)
    LINE.write_text(json.dumps({"workflow_id": workflow_id, "name": name}) + "\n")
    LANDING.write_text(
        "<!doctype html>\n<meta charset=\"utf-8\">\n<title>Hermes voice line</title>\n"
        f"<meta http-equiv=\"refresh\" content=\"0; url={CALL}\">\n"
        f"<p>Opening the <a href=\"{CALL}\">Hermes voice line</a>.</p>\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--api", default=API, help="Dograh API, as seen from this host")
    parser.add_argument("--bridge", default=BRIDGE,
                        help="the bridge, as seen from the Dograh API container")
    parser.add_argument("--name", default=WORKFLOW_NAME, help="workflow name")
    parser.add_argument("--credential-name", default=CREDENTIAL_NAME,
                        help="name of the credential in Dograh. Dograh keeps the name "
                             "of a deleted credential, so a new name is the way on "
                             "after deleting one")
    parser.add_argument("--test-tools", action="store_true",
                        help="after provisioning, have Dograh call each tool once")
    parser.add_argument("--print-payloads", action="store_true",
                        help="print what would be sent, with placeholders for ids and "
                             "the token, and exit")
    args = parser.parse_args()

    bridge = args.bridge.rstrip("/")
    if args.print_payloads:
        definitions = tools(bridge, "00000000-0000-0000-0000-000000000000")
        print(json.dumps({
            "credential": {"name": args.credential_name, "credential_type": "bearer_token",
                           "credential_data": {"token": "<BRIDGE_TOKEN>"}},
            "tools": definitions,
            "workflow_definition": workflow([f"<{ASK} uuid>", f"<{RESULT} uuid>"]),
            "workflow_configurations": CONFIGURATIONS,
        }, indent=2))
        return 0

    token, key = read_secret("BRIDGE_TOKEN"), read_secret("DOGRAH_API_KEY")
    if not token:
        sys.exit(f"no BRIDGE_TOKEN in {SECRETS}: run hermes-voice-bridge.py --init-secrets")
    if not key:
        sys.exit(f"no DOGRAH_API_KEY in {SECRETS}: create an API key in the Dograh UI "
                 f"({UI}/api-keys) and add the line DOGRAH_API_KEY=<key> to that file")
    dograh = Dograh(args.api, key, secrets=[token])

    name = args.credential_name
    credential = {"name": name, "credential_type": "bearer_token",
                  "credential_data": {"token": token}}
    existing = [c for c in rows(dograh.request("GET", "/api/v1/credentials/"), "credentials")
                if c.get("name") == name]
    if existing:
        credential_uuid = existing[0]["uuid"]
        dograh.request("PUT", f"/api/v1/credentials/{credential_uuid}", credential)
        print(f"credential {name}: updated")
    else:
        made = dograh.request("POST", "/api/v1/credentials/", credential, allow=(409,))
        if isinstance(made, tuple):
            sys.exit(f"credential {name}: Dograh has none by that name in use but will "
                     f"not make one ({made[1]}). A credential deleted in the UI keeps "
                     f"its name. Run again with --credential-name <another name>.")
        credential_uuid = made["uuid"]
        print(f"credential {name}: created")

    listed = rows(dograh.request("GET", "/api/v1/tools/"), "tools")
    tool_uuids = []
    for definition in tools(bridge, credential_uuid):
        wanted_name = definition["name"]
        url = definition["definition"]["config"]["url"]
        found = [t for t in listed if t.get("name") == wanted_name]
        if len(found) > 1:
            sys.exit(f"tool {wanted_name}: Dograh has {len(found)} by that name; "
                     f"archive all but one in the UI and run again")
        if not found:
            found = [t for t in listed
                     if t.get("name") == FORMER_NAMES[wanted_name]
                     and ((t.get("definition") or {}).get("config") or {}).get("url") == url]
        if found:
            dograh.request("PUT", "/api/v1/tools/" + found[0]["tool_uuid"], definition)
            tool_uuids.append(found[0]["tool_uuid"])
            was = found[0].get("name")
            print(f"tool {wanted_name}: updated"
                  + (f" (was {was})" if was != wanted_name else ""))
        else:
            tool_uuids.append(dograh.request("POST", "/api/v1/tools/", definition)["tool_uuid"])
            print(f"tool {wanted_name}: created")

    # The workflow is found by name every time. An id kept from an earlier
    # run can point at nothing, or at another workflow, once the database
    # has been restored or replaced.
    active = [w for w in rows(dograh.request("GET", "/api/v1/workflow/fetch"), "workflows")
              if w.get("status") != "archived"]
    named = [w for w in active if w.get("name") == args.name]
    if len(named) > 1:
        sys.exit(f"workflow {args.name}: Dograh has {len(named)} by that name "
                 f"(ids {', '.join(str(w.get('id')) for w in named)}); archive all but "
                 f"one in the UI and run again")
    definition = workflow(tool_uuids)
    configurations = dict(CONFIGURATIONS)
    if named:
        workflow_id = named[0]["id"]
        # A PUT replaces the workflow's settings whole, so what is there
        # goes back with it. The two retired model keys come back masked
        # and Dograh drops them from a request anyway.
        current = dograh.request("GET", f"/api/v1/workflow/fetch/{workflow_id}") or {}
        kept = {k: v for k, v in (current.get("workflow_configurations") or {}).items()
                if k not in ("model_overrides", "model_configuration_v2_override")}
        configurations = {**kept, **CONFIGURATIONS}
    else:
        made = dograh.request("POST", "/api/v1/workflow/create/definition",
                              {"name": args.name, "workflow_definition": definition})
        workflow_id = made["id"]
        print(f"workflow {args.name}: created as {workflow_id}")
    dograh.request("PUT", f"/api/v1/workflow/{workflow_id}",
                   {"name": args.name, "workflow_definition": definition,
                    "workflow_configurations": configurations})
    dograh.request("POST", f"/api/v1/workflow/{workflow_id}/publish",
                   {"version_name": "voice line to Hermes",
                    "change_description": "One node: pass the caller's words to the bridge."})
    print(f"workflow {args.name}: published as {workflow_id}")

    page = f"{UI}/workflow/{workflow_id}"
    served = False
    if args.name == WORKFLOW_NAME:
        # Only the voice line itself owns the short address; a trial
        # workflow under another name does not take it over.
        write_line(workflow_id, args.name)
        print(f"short address: {LANDING} now sends {SHORT} to {CALL}")
        print(f"call page: {LINE} tells it to call workflow {workflow_id}")
        served = (LINE.with_name("index.html").is_file()
                  and subprocess.run(["systemctl", "--user", "is-active", "--quiet",
                                      "batesste-dograh-voice-line.service"],
                                     check=False).returncode == 0)
        if not served:
            print("    the call page is not installed, or nothing hands it out yet: "
                  "run ./deploy.sh once more")

    if args.test_tools:
        # Dograh's own "test this tool" route: it builds the request the
        # way a call would and reports what came back. The first is
        # answered; the second then has nothing left to wait for, and
        # "failed" with that as its text is the right reply.
        # The sentence costs a stub nothing and a live bridge one small
        # Hermes turn, which can take a minute or two: hence the timeout,
        # over the tool's own.
        samples = {ASK: {"message": "This is a test of the voice line. Reply with the "
                                    "one word ready."}, RESULT: {}}
        # A call id of its own each time: the bridge counts a call's
        # twenty minutes from the first it hears of that id.
        call_id = "tool-test-%d" % time.time()
        for name, uuid in zip(samples, tool_uuids):
            result = dograh.request("POST", f"/api/v1/tools/{uuid}/test", {
                "llm_params": samples[name], "preset_params": {"run_id": call_id}},
                timeout=TOOL_TIMEOUT_MS // 1000 + 15)
            data = result.get("data") if isinstance(result.get("data"), dict) else {}
            print(f"tool {name}: {result.get('request_method')} {result.get('request_url')} "
                  f"-> HTTP {result.get('status_code')} in {result.get('duration_ms')} ms, "
                  f"body keys {sorted(result.get('request_body') or {})}, "
                  f"state {data.get('state')!r}, say {data.get('say')!r}"
                  + (f", error {result.get('error')!r}" if result.get("error") else ""))

    if served:
        print(f"open {SHORT} and press Call Hermes")
    else:
        print(f"open {page} and start a web call")
    return 0


if __name__ == "__main__":
    sys.exit(main())
