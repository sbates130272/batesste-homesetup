#!/usr/bin/env python3
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
"""Offline tests of the voice bridge.

The bridge is loaded from its file and run in this process: its HTTP
server on a loopback port, and for live mode a stand-in for Hermes' API
server on another. HOME is a scratch directory, so no real secret is read
and nothing outside it is written. No Hermes, no Dograh, no network.

    ./test_bridge.py [path to hermes-voice-bridge.py]

Prints one "ok" or "FAIL" line per check and exits non-zero on a FAIL.
"""

import contextlib
import importlib.util
import io
import json
import os
import pathlib
import re
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = pathlib.Path(__file__).resolve().parent
SCRIPT = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else HERE.parent / "hermes-voice-bridge.py"
SCRATCH = pathlib.Path(tempfile.mkdtemp(prefix="voice-bridge-test."))
os.environ["HOME"] = str(SCRATCH)
# A clock eleven hours behind UTC, wherever this runs: a session's title
# is in the host's time, and on a host that keeps UTC that would not show.
# Session ids carry the date, so this clock's midnight is where a run can
# straddle two days: 11:00 UTC is outside most people's working day.
os.environ["TZ"] = "TEST+11"
time.tzset()

spec = importlib.util.spec_from_file_location("bridge", SCRIPT)
b = importlib.util.module_from_spec(spec)
spec.loader.exec_module(b)

FAILED = []


def check(name, good, detail=""):
    # To the real stdout: the bridge's own log lines are captured below.
    print(("ok    " if good else "FAIL  ") + name + (f"  [{detail}]" if detail and not good else ""),
          file=sys.__stdout__)
    if not good:
        FAILED.append(name)


# ------------------------------------------------------------ pure functions
check("a wait is read from digits or words, with its unit",
      [b.seconds_named(t) for t in (
          "Please wait 10 seconds.", "wait sixty seconds", "wait one hundred and fifty seconds",
          "wait one fifty seconds", "Please wait to 200 seconds.", "wait 2.5 minutes",
          "wait 1000 seconds", "hold on a minute")] == [10, 60, 150, 150, 200, 150, 600, 60])
check("words that only look like a wait are none",
      [b.seconds_named(t) for t in (
          "listen to the content often", "wait ten", "Wait 150.",
          "The stub waited zero seconds and the code word is heron.")] == [0, 0, 0, 0])

MARKDOWN = """## Disk usage \U0001F4BE

Here is the **summary** for `snoc-beelink`:

| Mount | Used |
|-------|------|
| / | 41G |

- See [the docs](https://example.com/docs) or https://example.com/x for more.

```bash
rm -rf /tmp/x
```

1. Run `rm -rf /tmp/y` \u2705
"""
said = b.spoken(MARKDOWN)
check("an answer is made one plain line",
      "\n" not in said and not any(c in said for c in "*#|`") and "\U0001F4BE" not in said, said)
check("a name in backticks is kept and a link keeps its text",
      "snoc-beelink" in said and "the docs" in said and "example.com" not in said, said)
check("a command is never read out", "rm -rf" not in said and "a command" in said, said)
check("nor one with no flag in it, nor code in a tilde fence",
      b.spoken("Run `systemctl restart nginx` or `shutdown now`.") == "Run a command or a command."
      and b.spoken("Here:\n~~~\nrm -r /srv\n~~~\nDone.") == "Here: Done.",
      b.spoken("Run `systemctl restart nginx` or `shutdown now`."))
check("nor one whose first word goes on after a dot",
      b.spoken("Then run `mkfs.ext4 /dev/sdb1` on it.") == "Then run a command on it.",
      b.spoken("Then run `mkfs.ext4 /dev/sdb1` on it."))
check("arithmetic keeps its stars and a link beside a footnote mark is not a picture",
      b.spoken("It is 2*3 and then 4*5.") == "It is 2*3 and then 4*5."
      and b.spoken("It works![1] Read [the guide](https://example.com/g) first.")
      == "It works![1] Read the guide first.")
check("a picture's alt text does not run over a line end",
      b.without_images("![a\n](b) and ![c](d)!") == "![a\n](b) and  !", b.without_images("![a\n](b) and ![c](d)!"))
mostly_markup = b.spoken(("- [item](https://example.com/" + "a" * 300 + ")\n") * 40)
check("an answer cut before it is cleaned still says there is more",
      mostly_markup.endswith(b.MORE) and len(mostly_markup) <= b.MAX_SAY, mostly_markup[-70:])
check("and is cut between two lines, not inside one",
      mostly_markup == " ".join(["item."] * 12) + b.MORE, mostly_markup[-70:])
# One line of markup inside the cap that cleans to SIZE characters, and
# more beyond the cap: at each size near MAX_SAY the rest is still spoken of.
nearly_all = {size: b.spoken("[%s](https://example.com/%s)\n[more](https://example.com/%s)\nThe last line."
                             % ("w" * (size - 1), "u" * 2500, "v" * 3000))
              for size in range(b.MAX_SAY - 45, b.MAX_SAY + 5)}
silent = [size for size, text in nearly_all.items()
          if not text.endswith(b.MORE) or len(text) > b.MAX_SAY or "last line" in text]
check("the same when what is inside the cap is nearly all that can be read out", not silent, silent)
check("a long thought before the answer is not read out",
      b.spoken("<think>" + "x" * 6000 + "</think>The answer.") == "The answer."
      and b.spoken("\n" * 6000 + "Real answer.") == "Real answer.")
check("nothing to say is said so",
      b.spoken("") == b.NOTHING and b.spoken("[SILENT]") == b.NOTHING and b.spoken("  \n ") == b.NOTHING)
long = b.spoken("This is a sentence about something. " * 60)
check("a long answer is cut at a sentence end and says where the rest is",
      len(long) <= b.MAX_SAY and long.endswith("something." + b.MORE), long[-60:])
FOOTER = "\n\u26a0 File-mutation verifier: 1 edit FAILED\n  /etc/x"
check("a failed file edit is not read out as done",
      b.spoken("Done." + FOOTER) == "Done." + b.EDITS_FAILED)
long_edit = b.spoken("I updated the config and reloaded it. " * 30 + FOOTER)
check("nor when the answer is long enough to be cut",
      long_edit.endswith(b.EDITS_FAILED) and len(long_edit) <= b.MAX_SAY, long_edit[-90:])
check("an answer with no space in it still fits", len(b.spoken("x" * 3000)) <= b.MAX_SAY)
check("an answer that is only code or a picture is not called silence",
      b.spoken("```\nls -l\n```") == b.NOT_FOR_THE_EAR
      and b.spoken("![shot](data:image/png;base64," + "A" * 5000 + ")") == b.NOT_FOR_THE_EAR)
check("a star or a tilde that is not emphasis is left alone",
      b.spoken("It is **2*3** in ~/.hermes, about ~5 GB.") == "It is 2*3 in ~/.hermes, about ~5 GB.",
      b.spoken("It is **2*3** in ~/.hermes, about ~5 GB."))
began = time.time()
for nasty in ("\n" * 40000 + "Done.", "-" * 20000 + " word", "a" + "_" * 20000 + "a",
              "![" * 20000, "<think>" * 8000, "![x](data:image/png;base64," + "A" * 5000000 + ") Done.",
              "![" * 300000 + "\n](x)", "![a](b) " * 100000 + "Done.", "![a](" * 300000,
              "![a](x\n" * 200000):
    b.spoken(nasty)
check("no answer takes long to clean", time.time() - began < 3, f"{time.time() - began:.1f}s")

ANSWER = "The backup finished at ten and the disk is at seventy percent."
check("an answer coming back garbled is an echo",
      b.is_echo("The stop waited zero seconds and the code word is herring.",
                "The stub waited 0 seconds and the code word is heron.")
      and b.is_echo("and the disk is at seventy percent", ANSWER))
check("a follow-up that shares words with the answer is not",
      not b.is_echo("Is the disk at seventy percent or eighty?", ANSWER)
      and not b.is_echo("seventy percent", ANSWER) and not b.is_echo("What about tomorrow?", ANSWER)
      and not b.is_echo("Yes, restart the gateway please",
                        "Do you want me to restart the gateway or the dashboard?")
      and not b.is_echo("When did the backup finish and is it safe?", ANSWER)
      and not b.is_echo("Yes it is seven then", "Seven.") and not b.is_echo("ok do that now please", "Ok."))
check("a more garbled echo is still one",
      b.is_echo("This stop. Wait, it's zero seconds, and the code word is heron.",
                "The stub waited 0 seconds and the code word is heron."))
check("questions that differ in a sign or a decimal point are different questions",
      not b.same_question("set it to 1.5", "set it to 15") and not b.same_question("go to -5", "go to 5")
      and b.same_question("Restart the thing!", "restart the thing") and not b.same_question("...", "!!!"))
check("the bridge knows the agent's greeting and every sentence of its own",
      b.GREETING in b.FIXED_SAYS and all(x in b.FIXED_SAYS for x in (
          b.STILL_WORKING, b.NOTHING_WAITING, b.NO_QUESTION, b.TOO_LONG, b.NO_CALL_ID, b.TIMED_OUT)))

env = SCRATCH / "hermes.env"
shapes = {
    "API_SERVER_KEY=abcdefghijklmnop1234\n": "abcdefghijklmnop1234",
    "export API_SERVER_KEY = 'abcdefghijklmnop1234'\r\n": "abcdefghijklmnop1234",
    'X=1\nAPI_SERVER_KEY="short"\n': "",
    "OTHER_API_SERVER_KEY=abcdefghijklmnop1234\n": "",
    "API_SERVER_KEY=first_first_first_1\nAPI_SERVER_KEY=second_second_second\n": "second_second_second",
    "API_SERVER_KEY=abcdefghijklmnop1234   # rotated in December\n": "abcdefghijklmnop1234",
    "\ufeffAPI_SERVER_KEY='abcdefghijklmnop1234' # note\n": "abcdefghijklmnop1234",
    "API_SERVER_KEY=abcdefghijklmnop\u00e91234\n": "",
}
got = {}
for text, want in shapes.items():
    env.write_text(text)
    got[text] = b.read_hermes_key(env)
check("the key line is read in the forms a .env takes, and only that line", got == shapes, got)
check("a missing file has no key", b.read_hermes_key(SCRATCH / "nowhere") == "")
check("this host's own addresses are told from others",
      b.is_this_host("127.0.0.1") and not b.is_this_host("192.0.2.7") and not b.is_this_host("0.0.0.0"))
early, tested = b.Call("7"), b.Call("tool-test-" + "x" * 54)
early.first_seen = time.mktime((2026, 3, 5, 9, 4, 7, 0, 0, -1))
tested.first_seen = time.mktime((2026, 12, 22, 11, 5, 3, 0, 0, -1))
check("a session's title says what it is and when, in this host's time, with no zero before the day",
      [b.title_of(call) for call in (early, tested)]
      == ["Voice call, Mar 5 09:04:07", "Voice line test, Dec 22 11:05:03"],
      [b.title_of(call) for call in (early, tested)])
check("a test is known by the call id it made up, and a call from Dograh is not one",
      [bool(b.TEST_RUN_RE.match(run)) for run in (
          "smoke-1797958743", "tool-test-1797964026", "smoke-1797958743-busy", "tool-test", "smoke",
          "19", "smoker-1", "7-smoke-1", "tool-tested")] == [True] * 5 + [False] * 4)


# --------------------------------------------------- a stand-in for Hermes
class FakeHermes:
    """Answers /v1/chat/completions from a script: `plan` is a list of
    (status, body, seconds to wait first); the last entry repeats. The
    status "drop" takes the question and closes the connection with no
    reply. PATCH /api/sessions/<id> is answered the way Hermes does it:
    a title another session holds is refused, anything else is taken.
    `patch_plan` holds, for a session, entries like those of `plan` to
    answer its next requests with."""

    def __init__(self):
        self.requests = []          # (headers, body) of every POST
        self.plan = []
        self.patches = []           # (session, headers, body) of every PATCH
        self.patch_plan = {}
        self.titles = {}            # the title each session holds
        self.key = "k" * 20
        fake = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def reply(self, status, body):
                data = json.dumps(body).encode()
                self.send_response(status)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self):
                if self.path == "/health":
                    self.reply(200, {"status": "ok"})
                elif self.headers.get("Authorization") == "Bearer " + fake.key:
                    self.reply(200, {"status": "ok"})
                else:
                    self.reply(401, {"error": {"code": "gateway_auth_failed"}})

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                fake.requests.append((dict(self.headers), body))
                if self.headers.get("Authorization") != "Bearer " + fake.key:
                    self.reply(401, {"error": {"code": "gateway_auth_failed"}})
                    return
                entry = fake.plan.pop(0) if len(fake.plan) > 1 else fake.plan[0]
                if entry == "trickle":          # a reply that comes a byte at a time
                    self.send_response(200)
                    self.send_header("Content-Length", "500")
                    self.end_headers()
                    try:
                        for _ in range(40):
                            self.wfile.write(b" ")
                            self.wfile.flush()
                            time.sleep(0.2)
                    except OSError:
                        pass
                    return
                if entry == "short":            # a reply cut off in mid-body
                    self.send_response(200)
                    self.send_header("Content-Length", "500")
                    self.end_headers()
                    self.wfile.write(b'{"choices": [')
                    return
                if entry == "stall":            # a late head, then a body that stops
                    time.sleep(0.4)
                    self.send_response(200)
                    self.send_header("Content-Length", "500")
                    self.end_headers()
                    self.wfile.write(b'{"choices": [')
                    time.sleep(1.5)
                    return
                status, reply, wait = entry
                time.sleep(wait)
                try:
                    if status == "drop":
                        self.close_connection = True
                        self.connection.shutdown(socket.SHUT_RDWR)
                    else:
                        self.reply(status, reply)
                except OSError:
                    pass            # the bridge stopped waiting

            def do_PATCH(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                session = self.path.rpartition("/api/sessions/")[2]
                fake.patches.append((session, dict(self.headers), body))
                title = body.get("title")
                if fake.patch_plan.get(session):
                    status, reply, wait = fake.patch_plan[session].pop(0)
                elif self.headers.get("Authorization") != "Bearer " + fake.key:
                    status, reply, wait = refusal(401, "gateway_auth_failed")
                elif title and any(held == title and holder != session
                                   for holder, held in fake.titles.items()):
                    status, reply, wait = refusal(400, "invalid_title")
                else:
                    if title:
                        fake.titles[session] = title
                    status, reply, wait = 200, {"object": "hermes.session"}, 0
                time.sleep(wait)
                try:
                    if status == "drop":
                        self.close_connection = True
                        self.connection.shutdown(socket.SHUT_RDWR)
                    else:
                        self.reply(status, reply)
                except OSError:
                    pass            # the bridge stopped waiting

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.url = "http://127.0.0.1:%d" % self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def keys(self):
        return [h.get("Idempotency-Key") for h, _ in self.requests]

    def changes(self, run):
        """What the PATCH requests for the session of call RUN asked for."""
        session = "voice-%s-%s" % (time.strftime("%Y%m%d"), run)
        return [body for where, _, body in self.patches if where == session]


def said_ok(text, reason="stop", **extra):
    return 200, dict({"choices": [{"message": {"role": "assistant", "content": text},
                                   "finish_reason": reason}]}, **extra), 0


def refusal(status, code, wait=0):
    return status, {"error": {"message": code, "code": code}}, wait


def dropped(wait=0):
    return "drop", None, wait


fake = FakeHermes()
env.write_text(f"API_SERVER_KEY={fake.key}\n")
(SCRATCH / ".config" / "batesste-dograh").mkdir(parents=True)

# The times that matter, shortened.
b.RETRY_EVERY, b.QUEUED_RETRY, b.DOWN_WINDOW, b.BUSY_WINDOW = 0.05, 0.05, 0.6, 0.4
b.LONG_POLL, b.TURN_DEADLINE = 5, 2


def live_bridge(log_text=False, fresh_for=b.FRESH_FOR):
    hermes = b.Hermes(fake.url, env)
    return b.Bridge("t" * 40, hermes.answer, log_text=log_text, fresh_for=fresh_for,
                    title_session=hermes.title_session), hermes


def ask(bridge, run, message):
    """What a /turn would get."""
    turn, at_once = bridge.ask(run, message)
    if turn is None:
        return at_once
    return bridge.reply(run, "/turn", turn)[0]


def titled(run, wait=3):
    """The log lines about the title of call RUN's session: looked for
    until there is one, or for WAIT seconds."""
    until = time.time() + wait
    while True:
        lines = [line for line in log.getvalue().splitlines() if f"run={run} session " in line]
        if lines or time.time() >= until:
            return lines
        time.sleep(0.02)


log = io.StringIO()
with contextlib.redirect_stdout(log):
    bridge, hermes = live_bridge()
    check("the bridge's own check finds Hermes and the key accepted", hermes.check()[0], hermes.check()[1])

    # 1. A question, and a second one in the same call.
    fake.plan = [said_ok("**Seven** degrees.\n\nTaken from `the sensor`.")]
    reply = ask(bridge, "41", "How warm is it in the kitchen")
    headers, body = fake.requests[-1]
    check("an answer comes back cleaned", reply == {"state": "answered", "say": "Seven degrees. Taken from the sensor."}, reply)
    check("the question goes to Hermes as the last message, after the voice note",
          body["stream"] is False and [m["role"] for m in body["messages"]] == ["system", "user"]
          and body["messages"][0]["content"] == b.VOICE_NOTE
          and body["messages"][1]["content"] == "How warm is it in the kitchen", body)
    session = headers.get("X-Hermes-Session-Id", "")
    check("the call has its own session, named for the day and the call",
          session == "voice-%s-41" % time.strftime("%Y%m%d"), session)
    check("the key is sent as a bearer token", headers.get("Authorization") == "Bearer " + fake.key)
    ask(bridge, "41", "And in the bedroom")
    check("a second question keeps the session and gets a new idempotency key",
          fake.requests[-1][0]["X-Hermes-Session-Id"] == session
          and len(set(fake.keys()[-2:])) == 2 and all(fake.keys()[-2:]))
    ask(bridge, "41", "And in the bedroom")
    check("the same words after an answer are a new question, with a new key",
          len(set(fake.keys()[-3:])) == 3)
    ask(bridge, "9.9..1", "Another call")
    check("another call has another session, with no dots in it",
          fake.requests[-1][0]["X-Hermes-Session-Id"] == "voice-%s-9-9--1" % time.strftime("%Y%m%d"))

    # 1b. The session gets a title of the bridge's own, once, after the
    # call's first answer. Three questions have been answered on call 41
    # by now; the pause is for a second request, had one been sent.
    WHEN = r"[A-Z][a-z]{2} [1-9]\d? \d\d:\d\d:\d\d"
    lines = titled("41")
    time.sleep(0.3)
    sent = [(where, headers, body) for where, headers, body in fake.patches if where == session]
    title = sent[0][2].get("title", "") if sent else ""
    check("after its first answer a call's session is given a title: what it is and when, to the second",
          bool(re.fullmatch("Voice call, " + WHEN, title)) and title == b.title_of(bridge.calls["41"])
          and len(lines) == 1 and lines[0].endswith(f" session {session} titled"), (sent, lines))
    check("that is all the request asks for, a real call is not archived, and the key goes with it",
          bool(sent) and sent[0][2] == {"title": title}
          and sent[0][1].get("Authorization") == "Bearer " + fake.key, sent)
    check("the call's later questions send no second title",
          len(sent) == 1 and len(titled("41")) == 1 and bridge.calls["41"].titled, (len(sent), titled("41")))
    # A title another session holds is refused. Both calls are heard of
    # in the same second here.
    for run in ("101", "102"):
        bridge.calls[run] = b.Call(run)
    bridge.calls["102"].first_seen = bridge.calls["101"].first_seen
    taken = b.title_of(bridge.calls["102"])
    fake.titles.update({"held-by-another": taken, "and-by-another": f"{taken} (102)"})
    fake.plan = [said_ok("Fine.")]
    replies = [ask(bridge, run, "Is that name taken") for run in ("101", "102")]
    lines = {run: titled(run) for run in ("101", "102")}
    check("a title Hermes refuses as taken is sent once more with the call id after it",
          fake.changes("101") == [{"title": taken}, {"title": f"{taken} (101)"}]
          and len(lines["101"]) == 1 and "titled with the call id" in lines["101"][0],
          (fake.changes("101"), lines["101"]))
    ask(bridge, "102", "And the next question")
    time.sleep(0.3)
    check("refused again it is left: two requests, one line in the log, and never tried again",
          fake.changes("102") == [{"title": taken}, {"title": f"{taken} (102)"}]
          and len(titled("102")) == 1 and "not titled: 400 invalid_title" in lines["102"][0]
          and replies == [{"state": "answered", "say": "Fine."}] * 2, (fake.changes("102"), titled("102")))
    # Whatever becomes of the request, the caller has the answer first
    # and the log has one line. The slow one is given up on after
    # TITLE_TIMEOUT, well after the answer.
    keep, b.TITLE_TIMEOUT = b.TITLE_TIMEOUT, 1
    troubles = {"103": ((200, {}, 2.5), "TimeoutError"),
                "104": (refusal(401, "gateway_auth_failed"), "401 gateway_auth_failed"),
                "105": (refusal(404, "session_not_found"), "404 session_not_found"),
                "106": (refusal(500, ""), "500"),
                "107": (dropped(), "")}
    answers, took = {}, {}
    for run, (trouble, _) in troubles.items():
        fake.patch_plan["voice-%s-%s" % (time.strftime("%Y%m%d"), run)] = [trouble]
        fake.plan = [said_ok("The answer, as ever.")]
        began = time.time()
        answers[run] = [ask(bridge, run, "Does the title get in the way")]
        took[run] = time.time() - began
        answers[run].append(ask(bridge, run, "And at the next question"))
    lines = {run: titled(run) for run in troubles}
    time.sleep(0.3)
    b.TITLE_TIMEOUT = keep
    wrong = [run for run, (_, logged) in troubles.items()
             if answers[run] != [{"state": "answered", "say": "The answer, as ever."}] * 2
             or took[run] > 0.8 or len(fake.changes(run)) != 1 or len(titled(run)) != 1
             or not re.search(r" not titled: %s\w*$" % logged, lines[run][0])]
    check("a title request that is slow, refused (401, 404, 500) or dropped changes no answer, "
          "delays none, is sent once and logged once", not wrong,
          [(run, answers[run], round(took[run], 2), fake.changes(run), titled(run)) for run in wrong])
    # A test's call id, as the smoke test and --test-tools make them up.
    # The two are heard of two seconds apart, to have a title each.
    for apart, run in enumerate(("smoke-1797958743", "tool-test-1797964026")):
        bridge.calls[run] = b.Call(run)
        bridge.calls[run].first_seen -= 2 * apart
        fake.plan = [said_ok("Ready.")]
        ask(bridge, run, "This is a test of the voice line")
    lines = {run: titled(run) for run in ("smoke-1797958743", "tool-test-1797964026")}
    wrong = [run for run in lines
             if len(fake.changes(run)) != 1 or set(fake.changes(run)[0]) != {"title", "archived"}
             or fake.changes(run)[0]["archived"] is not True
             or not re.fullmatch("Voice line test, " + WHEN, fake.changes(run)[0]["title"])
             or len(lines[run]) != 1 or "archived as a test" not in lines[run][0]]
    check("a test's session is titled as a test and archived, in one request",
          not wrong, [(run, fake.changes(run), lines[run]) for run in wrong])
    # No answer, no request: a test that failed stays where it can be found.
    fake.plan = [refusal(500, "")]
    ask(bridge, "smoke-9", "This is a test of the voice line")
    check("a call whose question got no answer is not titled, and a test that failed is not archived",
          fake.changes("smoke-9") == [] and not titled("smoke-9", 0.3),
          (fake.changes("smoke-9"), titled("smoke-9", 0)))
    # Straight to the request, with a call whose time and id are the
    # longest there are: its two titles are taken.
    tested.session = "voice-20261222-" + tested.run[:40]
    fake.titles.update({"held-by-a-third": b.title_of(tested),
                        "and-by-a-fourth": f"{b.title_of(tested)} ({tested.run})"})
    outcome = hermes.title_session(tested)
    sent = [body for where, _, body in fake.patches if where == tested.session]
    check("a test whose title is refused both times is archived all the same, and that is all",
          sent == [{"title": "Voice line test, Dec 22 11:05:03", "archived": True},
                   {"title": f"Voice line test, Dec 22 11:05:03 ({tested.run})", "archived": True},
                   {"archived": True}]
          and outcome == "not titled (400 invalid_title), archived as a test", (sent, outcome))
    check("the longest title the bridge sends is within the hundred characters Hermes takes",
          len(tested.run) == 64 and max(len(body.get("title", "")) for body in sent) <= 100,
          [len(body.get("title", "")) for body in sent])

    # 2. Turns that end without an answer.
    fake.plan = [said_ok("Traceback: something broke", "error")]
    check("a failed turn's diagnostic is not read out",
          ask(bridge, "42", "do a thing") == {"state": "failed", "say": b.TURN_FAILED})
    fake.plan = [said_ok("Done this time.")]
    check("and the same words then run again, under a new key",
          ask(bridge, "42", "do a thing")["say"] == "Done this time."
          and fake.keys()[-1] != fake.keys()[-2])
    fake.plan = [said_ok("", "cancelled")]
    check("a stopped turn says so", ask(bridge, "43", "do a thing")["say"] == b.STOPPED)
    fake.plan = [said_ok("It was cut", "length", hermes={"error_code": "output_truncated"})]
    check("a truncated answer says it was cut short",
          ask(bridge, "44", "tell me everything")["say"] == "It was cut." + b.CUT_SHORT)
    fake.plan = [said_ok("A sentence of the answer. " * 60, "length", hermes={"error_code": "output_truncated"})]
    cut = ask(bridge, "44b", "tell me everything")["say"]
    check("and a long one says so once and still fits",
          cut.endswith(b.CUT_SHORT) and b.MORE not in cut and len(cut) <= b.MAX_SAY, cut[-80:])
    fake.plan = [(200, "x" * (b.MAX_REPLY // 1024 + 2), 0)]
    b.MAX_REPLY //= 1024 * 1024
    check("a reply too large to read is said to be that",
          ask(bridge, "44c", "send me the picture")["say"] == b.TOO_LARGE)
    b.MAX_REPLY *= 1024 * 1024
    fake.plan = [(200, {"unexpected": True}, 0)]
    check("a reply that cannot be read is a failure, not a crash",
          ask(bridge, "45", "anything") == {"state": "failed", "say": b.TURN_FAILED})
    fake.plan = [refusal(502, "agent_incomplete")]
    check("an incomplete turn is a failure", ask(bridge, "46", "anything")["say"] == b.TURN_FAILED)
    fake.plan = [refusal(500, "")]
    ask(bridge, "47", "do it once only")
    fake.plan = [said_ok("Once.")]
    ask(bridge, "47", "do it once only")
    check("a server error may have come after Hermes took the question: same key again",
          fake.keys()[-1] == fake.keys()[-2])
    fake.plan = ["short"] + [said_ok("Whole now.")]
    check("a reply cut off in mid-body is asked for again",
          ask(bridge, "48", "are you whole")["say"] == "Whole now.")

    # 3. The key.
    bad_bridge, bad_hermes = live_bridge()
    bad_hermes.key = "wrong" * 5
    env.write_text("API_SERVER_KEY=" + "wrong" * 5 + "\n")
    fake.plan = [said_ok("never reached")]
    check("a refused key is said plainly", ask(bad_bridge, "50", "hello there you")["say"] == b.KEY_REFUSED)
    env.write_text(f"API_SERVER_KEY={fake.key}\n")
    fake.plan = [said_ok("Fine now.")]
    check("a key changed on disk is read again and used",
          ask(bad_bridge, "51", "hello again there")["say"] == "Fine now." and bad_hermes.key == fake.key)

    # 4. A session Hermes will not take anything on.
    fake.plan = [refusal(409, "unknown_execution")]
    before = len(fake.requests)
    check("a stuck session is said, with what to do", ask(bridge, "60", "one")["say"] == b.STUCK)
    asked = len(fake.requests)
    check("and the call sends Hermes nothing more",
          ask(bridge, "60", "two")["say"] == b.STUCK and len(fake.requests) == asked and asked == before + 1)

    # 5. Too busy, for a while and for too long.
    busy = refusal(429, "rate_limit_exceeded")
    fake.plan = [busy] * 2 + [said_ok("Got there.")]
    check("a busy Hermes is tried again", ask(bridge, "70", "patience please now")["say"] == "Got there.")
    fake.plan = [refusal(409, "queue_full")] * 2 + [said_ok("Room now.")]
    check("a full queue is waited out the same way, not taken for a stuck session",
          ask(bridge, "70b", "queue up please now")["say"] == "Room now."
          and ask(bridge, "70b", "and one more thing")["say"] == "Room now.")
    fake.plan = [busy]
    check("and given up on in the end", ask(bridge, "71", "patience again please")["say"] == b.HERMES_BUSY)
    keep, b.FRESH_FOR = b.FRESH_FOR, 0
    fake.plan = [said_ok("Room for it now.")]
    reply = ask(bridge, "71", "patience again please")
    b.FRESH_FOR = keep
    check("nothing ran then, so the same words afterwards are a first asking: a new key, and not marked",
          reply["say"] == "Room for it now." and fake.keys()[-1] != fake.keys()[-2], reply)
    start = len(fake.requests)
    fake.plan = [refusal(500, "")]
    ask(bridge, "71b", "do this once only please")
    fake.plan = [busy]
    ask(bridge, "71b", "do this once only please")
    fake.plan = [said_ok("Once.")]
    ask(bridge, "71b", "do this once only please")
    check("being turned away at a later asking does not lose the key of an earlier one Hermes may have taken",
          len(set(fake.keys()[start:])) == 1, len(set(fake.keys()[start:])))

    # 6. Saved across a restart: the same key finds it, however long the
    # restart takes within the deadline.
    fake.plan = [refusal(503, "admission_queued")] * 14 + [said_ok("Back.")]
    start = len(fake.requests)
    began = time.time()
    reply = ask(bridge, "72", "survive a restart please")
    check("a question Hermes saved over a restart is collected under the same key",
          reply["say"] == "Back." and len(set(fake.keys()[start:])) == 1
          and len(fake.keys()[start:]) == 15 and time.time() - began > b.DOWN_WINDOW, reply)
    fake.plan = [refusal(503, "admission_queued"), refusal(503, "gateway_draining")]
    check("if it is then lost sight of, the caller is told Hermes has it",
          ask(bridge, "73", "restart and vanish")["say"] == b.QUEUED)
    fake.plan = [refusal(503, "admission_queued"), refusal(502, "agent_incomplete")]
    check("but if Hermes then says it ran and failed, that is what the caller hears",
          ask(bridge, "74", "restart and fail")["say"] == b.TURN_FAILED)
    keep, b.DOWN_WINDOW = b.DOWN_WINDOW, 3
    fake.plan = [refusal(503, "gateway_draining")] * 10 + [refusal(429, "rate_limit_exceeded"), said_ok("Through.")]
    check("being busy after being away is given its own patience",
          ask(bridge, "75", "wait it out please")["say"] == "Through.")
    b.DOWN_WINDOW = keep

    # 6b. The two kinds of trouble have a clock each, and a clock starts
    # again after the other kind, after Hermes has saved the question, and
    # after an attempt that held for a while. One window is short here
    # and the other long, so that only the short one can run out.
    away, gone, saved = refusal(503, "gateway_draining"), dropped(), refusal(503, "admission_queued")
    keep = b.DOWN_WINDOW, b.BUSY_WINDOW
    b.DOWN_WINDOW, b.BUSY_WINDOW = 3, 0.2
    for run, between, name in (
            ("76", gone, "being busy gets its patience anew after a spell of dropped connections"),
            ("76b", away, "and after a spell of being away")):
        fake.plan = [busy] + [between] * 4 + [busy, said_ok("Through again.")]
        check(name, ask(bridge, run, "wait it out once more")["say"] == "Through again.")
    start = len(fake.requests)
    fake.plan = [saved, busy]
    told = ask(bridge, "79", "restart and then be busy")["say"]
    fake.plan = [said_ok("It ran once.")]
    ask(bridge, "79", "restart and then be busy")
    check("a question Hermes saved and then had no room for is Hermes' to run: the same key when asked again",
          told == b.QUEUED and len(set(fake.keys()[start:])) == 1, told)
    b.DOWN_WINDOW, b.BUSY_WINDOW = 0.2, 3
    for run, plan, name in (
            ("76c", [away] + [busy] * 4 + [away], "being away gets its patience anew after a spell of being busy"),
            ("76d", [away] + [saved] * 4 + [away], "and after Hermes has said it saved the question"),
            ("76e", [gone, dropped(0.3)], "an attempt that held for a while and was then dropped starts a new outage"),
            ("76f", [away, refusal(503, "gateway_draining", 0.3)],
             "and so does one that held before Hermes said it was away")):
        fake.plan = plan + [said_ok("Back again.")]
        check(name, ask(bridge, run, "wait for it to come back")["say"] == "Back again.")
    # Given up on, with the question perhaps in Hermes' hands: the same
    # words then go under the same key, so that nothing runs twice.
    for run, trouble, name in (
            ("77", gone, "a connection dropped after the question was sent may have left it with Hermes: same key again"),
            ("78", away, "and so may a Hermes that only said it was away")):
        start = len(fake.requests)
        fake.plan = [trouble]
        told = ask(bridge, run, "restart the gateway once")["say"]
        fake.plan = [said_ok("Restarted once.")]
        reply = ask(bridge, run, "restart the gateway once")
        check(name, told == b.HERMES_DOWN and reply["say"] == "Restarted once."
              and len(set(fake.keys()[start:])) == 1, (told, reply))
    b.DOWN_WINDOW, b.BUSY_WINDOW = keep

    # 7. A turn longer than the bridge waits, then the same words again.
    fake.plan = [(200, said_ok("Late answer.")[1], 3)]
    start = len(fake.requests)
    began = time.time()
    reply = ask(bridge, "80", "Restart the thing")
    check("a turn over the deadline is given up, in a sentence",
          reply == {"state": "failed", "say": b.TIMED_OUT} and time.time() - began < 3, reply)
    fake.plan = [said_ok("Late answer.")]
    reply = ask(bridge, "80", "restart the thing!")
    check("the same words asked again go under the same key and with the same text",
          reply["say"] == "Late answer." and len(set(fake.keys()[start:])) == 1
          and fake.requests[-1][1]["messages"][1]["content"] == "Restart the thing", fake.keys()[start:])
    check("an answer replayed soon after is not marked", reply["say"] == "Late answer.", reply)
    fake.plan = [(200, said_ok("Late again. " * 80)[1], 3)]
    ask(bridge, "83", "Do the long thing")
    keep, b.FRESH_FOR = b.FRESH_FOR, 1
    fake.plan = [said_ok("Late again. " * 80)]
    reply = ask(bridge, "83", "do the long thing")
    b.FRESH_FOR = keep
    check("one replayed long after is said to be from the first asking, and still fits",
          reply["say"].startswith(b.FIRST_ASKED + "Late again.") and len(reply["say"]) <= b.MAX_SAY,
          (len(reply["say"]), reply["say"][:60]))
    fake.plan = ["trickle"]
    began = time.time()
    reply = ask(bridge, "84", "Send it slowly")
    check("a reply that trickles in is not waited for past the deadline",
          reply["say"] == b.TIMED_OUT and time.time() - began < b.TURN_DEADLINE + 1.5,
          (reply, round(time.time() - began, 1)))
    # The head comes after 0.4 s and the body then stops: 0.7 s is all the
    # reply gets, not 0.7 s more from each read.
    fake.plan = ["stall"]
    began = time.time()
    try:
        stalled = hermes.request("POST", "/v1/chat/completions", 0.7,
                                 {"Authorization": "Bearer " + fake.key}, b"{}")
    except TimeoutError:
        stalled = time.time() - began
    check("nor is one that stops after a late head: the time allowed is for the whole reply",
          isinstance(stalled, float) and stalled < 1.05, stalled)
    # The first is given up on while Hermes works, as "Restart the thing"
    # was: words would have left a key behind for the second to find.
    keep, b.TURN_DEADLINE = b.TURN_DEADLINE, 1.2
    fake.plan = [(200, said_ok("First.")[1], 2)]
    ask(bridge, "85", "...")
    b.TURN_DEADLINE = keep
    left_behind = dict(bridge.calls["85"].unsettled)
    fake.plan = [said_ok("Second.")]
    reply = ask(bridge, "85", "!!!")
    check("messages with no words in them never share a key",
          reply["say"] == "Second." and fake.keys()[-1] != fake.keys()[-2] and not left_behind
          and fake.requests[-1][1]["messages"][1]["content"] == "!!!",
          (reply, left_behind, fake.requests[-1][1]["messages"][1]["content"]))
    fake.plan = [(200, said_ok("Slow again.")[1], 3)]
    first = len(fake.requests)
    ask(bridge, "82", "Restart the backup job")
    fake.plan = [said_ok("Ten past four.")]
    ask(bridge, "82", "What time is it")
    check("a different question straight after gets a key and words of its own",
          fake.keys()[-1] != fake.keys()[first]
          and fake.requests[-1][1]["messages"][1]["content"] == "What time is it")
    fake.plan = [said_ok("Restarted.")]
    ask(bridge, "82", "restart the backup job")
    check("and the first question, asked again after it, still goes under its own key",
          fake.keys()[-1] == fake.keys()[first], fake.keys()[first:])

    # 8. Late in a call there is no time left to wait.
    late_bridge, _ = live_bridge()
    late_bridge.calls["81"] = b.Call("81")
    late_bridge.calls["81"].first_seen = time.time() - b.CALL_LIMIT
    asked = len(fake.requests)
    check("a question at the end of a call is not sent, and the caller is told why",
          ask(late_bridge, "81", "one last thing")["say"] == b.NO_TIME and len(fake.requests) == asked)
    late_bridge.calls["81b"] = b.Call("81b")
    late_bridge.calls["81b"].first_seen = time.time() - b.CALL_LIMIT + 80
    check("nor is one a minute before the bridge thinks the call ends: it began before the bridge heard of it",
          ask(late_bridge, "81b", "one more last thing")["say"] == b.NO_TIME and len(fake.requests) == asked)

    # 9. The answer coming back through the microphone.
    fake.plan = [said_ok(ANSWER)]
    ask(bridge, "90", "How did the backup go")
    asked = len(fake.requests)
    reply = ask(bridge, "90", "the backup finished at ten and the disc is at seventy percent")
    check("an echo is not passed to Hermes, and the caller hears why once",
          reply == {"state": "echo", "say": b.HEARD_MYSELF} and len(fake.requests) == asked, reply)
    reply = ask(bridge, "90", "sorry I heard my own voice there go ahead")
    check("the bridge's own sentence coming back is an echo too, answered with silence",
          reply == {"state": "echo", "say": ""} and len(fake.requests) == asked, reply)
    fake.plan = [said_ok("Eighty.")]
    check("a real follow-up is passed on",
          ask(bridge, "90", "Is the disk at seventy percent or eighty?")["say"] == "Eighty.")
    fake.plan = [said_ok(ANSWER)]
    ask(bridge, "91", "How did the backup go")
    asked = len(fake.requests)
    ask(bridge, "91", "The backup finished at ten and the disk is at seventy percent")
    fake.plan = [said_ok("Yes, that is right.")]
    check("words refused as an echo are passed on when the caller says them again",
          ask(bridge, "91", "The backup finished at ten and the disk is at seventy percent")["say"]
          == "Yes, that is right." and len(fake.requests) == asked + 1)
    fake.plan = [(200, said_ok("Working answer.")[1], 1)]
    waiter = threading.Thread(target=lambda: ask(bridge, "94", "Think about it for a second"))
    waiter.start()
    time.sleep(0.3)
    asked = len(fake.requests)
    reply = ask(bridge, "94", "Hermes is still working on it")
    waiter.join()
    check("a filler coming back while a question runs is turned away as busy, with nothing to say",
          reply == {"state": "busy", "say": ""} and len(fake.requests) == asked, reply)
    reply = ask(bridge, "94", "There is no question waiting for an answer")
    check("and with no question running any sentence of the bridge's own is an echo",
          reply["state"] == "echo", reply)
    fake.plan = [said_ok("", "cancelled")]
    ask(bridge, "92", "stop that")
    asked = len(fake.requests)
    check("a failure sentence coming back is not a question either",
          ask(bridge, "92", "Hermes was stopped before it finished that")["state"] == "echo"
          and len(fake.requests) == asked)
    fake.plan = [said_ok(ANSWER)]
    ask(bridge, "92b", "How did the backup go")
    fake.plan = [said_ok("", "cancelled")]
    ask(bridge, "92b", "stop that")
    fake.plan = [said_ok("Yes, at ten.")]
    reply = ask(bridge, "92b", "The backup finished at ten and the disk is at seventy percent")
    check("once a failure sentence has been read out, it and not the answer before it is what can come back",
          reply["say"] == "Yes, at ten.", reply)
    fake.plan = [said_ok("Short.")]
    ask(bridge, "93", "Give me a short answer")
    keep, b.ECHO_AFTER = b.ECHO_AFTER, -5
    fake.plan = [said_ok("Understood.")]
    reply = ask(bridge, "93", "The backup finished and short")
    check("once the answer has long been read out, the same words are the caller's",
          reply["say"] == "Understood.", reply)
    b.ECHO_AFTER = keep

    # 10. An answer nobody collected.
    quick, _ = live_bridge(fresh_for=0.3)
    for run, answer in (("95c", said_ok("I changed the two files as asked. " * 19 + FOOTER)),
                        ("95d", said_ok("Changed a file as asked now. " * 60, "length",
                                        hermes={"error_code": "output_truncated"}))):
        fake.plan = [answer]
        quick.ask(run, "Edit the files")[0].done.wait(5)
    fake.plan = [said_ok("First look.")]
    turn, _ = quick.ask("95", "Is it finished")
    turn.done.wait(5)
    asked = len(fake.requests)
    again, _ = quick.ask("95", "is it finished?")
    check("the same question soon after gets the answer that was waiting",
          again is turn and len(fake.requests) == asked)
    fake.plan = [refusal(502, "agent_incomplete")]
    failed, _ = quick.ask("95b", "Is it done yet")
    failed.done.wait(5)
    asked = len(fake.requests)
    check("or the failure that was",
          quick.ask("95b", "is it done yet?")[0] is failed and len(fake.requests) == asked)
    time.sleep(0.4)
    quick.ask("95", "Is it finished")       # two requests for it at once: marked by the first only
    reply = ask(quick, "95", "Is it finished")
    check("later, it is still given, and said once to be the earlier answer",
          reply["say"] == b.FIRST_ASKED + "First look." and len(fake.requests) == asked, reply)
    fake.plan = [said_ok("Second look.")]
    reply = ask(quick, "95", "Is it finished")
    check("and asked once more, it is asked anew", reply["say"] == "Second look."
          and len(fake.requests) == asked + 1, (reply, len(fake.requests) - asked))
    fake.plan = [said_ok("Done now.")]
    reply = ask(quick, "95b", "Is it done yet")
    check("a failure nobody collected is not given that late: the question is asked again",
          reply["say"] == "Done now." and len(fake.requests) == asked + 2, reply)
    # Given up on while Hermes still worked, and the failure never
    # collected: Hermes may hold the question, so its key goes with it.
    keep = b.TURN_DEADLINE, b.FRESH_FOR
    b.TURN_DEADLINE, b.FRESH_FOR = 1.2, 0.3
    fake.plan = [(200, said_ok("Backup finished.")[1], 2)]
    start = len(fake.requests)
    quick.ask("95e", "Run the backup")[0].done.wait(5)
    time.sleep(1.2)
    fake.plan = [said_ok("Backup finished.")]
    reply = ask(quick, "95e", "run the backup")
    b.TURN_DEADLINE, b.FRESH_FOR = keep
    check("one given up on while Hermes worked is asked again under its first key, not run twice",
          len(set(fake.keys()[start:])) == 1 and reply["say"] == b.FIRST_ASKED + "Backup finished.",
          (fake.keys()[start:], reply))
    marked = [ask(quick, run, "Edit the files")["say"] for run in ("95c", "95d")]
    check("a long answer given late still fits, with its closing notices whole and each said once",
          all(say.startswith(b.FIRST_ASKED) and len(say) <= b.MAX_SAY for say in marked)
          and marked[0].endswith(b.MORE + b.EDITS_FAILED) and marked[0].count(b.MORE) == 1
          and marked[1].endswith(b.CUT_SHORT) and b.MORE not in marked[1],
          [(len(say), say[-100:]) for say in marked])

    # 10c. Hermes not there for the whole first asking: nothing ran, so
    # the same words later are a first run and its answer a fresh one.
    away = FakeHermes()
    away.server.shutdown()
    away.server.server_close()
    env.write_text(f"API_SERVER_KEY={away.key}\n")
    absent, absent_hermes = live_bridge()
    absent.answer = b.Hermes(away.url, env).answer
    check("with Hermes away the caller is told so", ask(absent, "97", "Is anyone there now")["say"] == b.HERMES_DOWN)
    absent.answer = b.Hermes(fake.url, env).answer
    env.write_text(f"API_SERVER_KEY={fake.key}\n")
    absent.answer = b.Hermes(fake.url, env).answer
    keep, b.FRESH_FOR = b.FRESH_FOR, 0
    fake.plan = [said_ok("Here now.")]
    reply = ask(absent, "97", "Is anyone there now")
    b.FRESH_FOR = keep
    check("and the same words afterwards get a fresh answer, not marked as an earlier one",
          reply["say"] == "Here now.", reply)

    # 10d. A request that went away before its answer could be sent.
    fake.plan = [said_ok("Kept for you.")]
    turn, _ = bridge.ask("98", "Hold this for me")
    body, handed = bridge.reply("98", "/turn", turn)
    bridge.not_sent("98", handed)
    again = bridge.waiting("98")
    check("an answer that could not be sent is still there for the next request",
          again is turn and bridge.reply("98", "/result", again)[0]["say"] == "Kept for you.")
    # Two requests wait on one answer and one of them has gone. The other
    # got it, whichever of the two the bridge hears about first.
    for run, order in (("98b", "the one that stayed"), ("98c", "the one that went")):
        fake.plan = [said_ok("For whoever stayed.")]
        turn, _ = bridge.ask(run, "Hold this for the two of us")
        bridge.ask(run, "hold this for the two of us")
        stayed, went = bridge.reply(run, "/turn", turn)[1], bridge.reply(run, "/turn", turn)[1]
        if order == "the one that stayed":
            bridge.sent(stayed)
            bridge.not_sent(run, went)
        else:
            bridge.not_sent(run, went)
            bridge.sent(stayed)
        check(f"an answer that reached one of two requests is handed over ({order} known first)",
              stayed is turn and went is turn and bridge.waiting(run) is None)

    # The hand-over is marked before the lock is let go, so that a request
    # arriving while the answer is being sent finds nothing waiting.
    class Watched:
        def __init__(self, lock, turn):
            self.lock, self.turn, self.marked = lock, turn, []

        def __enter__(self):
            return self.lock.__enter__()

        def __exit__(self, *exc):
            self.marked.append(self.turn.delivered)
            return self.lock.__exit__(*exc)

    fake.plan = [said_ok("Said once.")]
    turn, _ = bridge.ask("98d", "Say this to one of us")
    turn.done.wait(5)
    watched = bridge.lock = Watched(bridge.lock, turn)
    bridge.reply("98d", "/turn", turn)
    bridge.lock = watched.lock
    check("an answer is marked as handed over while the lock is still held", watched.marked == [True], watched.marked)

    # 10a. An answer that comes after the request waiting for it gave up.
    keep, b.LONG_POLL = b.LONG_POLL, 0.2
    fake.plan = [(200, said_ok("Nobody heard this.")[1], 1)]
    reply = ask(bridge, "96", "Take your time over it")
    check("a turn longer than the long poll comes back pending", reply["state"] == "pending", reply)
    time.sleep(1.3)
    b.LONG_POLL = keep
    waiting = bridge.waiting("96")
    reply = bridge.reply("96", "/result", waiting)[0]
    check("and its answer is there for the next request", reply["say"] == "Nobody heard this.", reply)

    # 10b. The script itself, as the unit runs it, against the stand-in.
    secrets_file = SCRATCH / ".config" / "batesste-dograh" / "hermes-voice.secrets"
    secrets_file.write_text("BRIDGE_TOKEN=" + "u" * 40 + "\n")
    secrets_file.chmod(0o600)
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    fake.plan = [said_ok("From the stand-in, a secret answer.")]
    proc = subprocess.Popen(
        [sys.executable, "-B", str(SCRIPT), "--live", "--hermes", fake.url, "--hermes-env", str(env),
         "--bind", "127.0.0.1", "--port", str(port)],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=dict(os.environ, HOME=str(SCRATCH)))
    try:
        def over_http(path, body=None):
            data = None if body is None else json.dumps(body).encode()
            headers = {"Authorization": "Bearer " + "u" * 40} if body is not None else {}
            for _ in range(50):
                try:
                    with urllib.request.urlopen(urllib.request.Request(
                            "http://127.0.0.1:%d%s" % (port, path), data=data, headers=headers),
                            timeout=20) as r:
                        return json.loads(r.read())
                except urllib.error.URLError:
                    time.sleep(0.1)
            return {}
        health = over_http("/healthz")
        check("the script started with --live says so", health.get("mode") == "live", health)
        reply = over_http("/turn", {"message": "What is the secret question", "run_id": 5})
        check("and answers a question through Hermes",
              reply == {"state": "answered", "say": "From the stand-in, a secret answer."}, reply)
        for _ in range(100):
            if fake.changes("5"):
                break
            time.sleep(0.05)
        check("and then gives that call's session its title",
              [set(change) for change in fake.changes("5")[:1]] == [{"title"}], fake.changes("5"))
    except Exception as exc:
        check("the script answers over HTTP", False, repr(exc))
    finally:
        proc.terminate()
        script_log = proc.communicate(timeout=10)[0]
    check("the script logs no words and neither secret",
          "secret question" not in script_log and "secret answer" not in script_log
          and fake.key not in script_log and "u" * 40 not in script_log and "27 chars" in script_log,
          script_log[-300:])

    # The same start in this process, up to the point of serving, to see
    # the bridge it makes.
    made = {}

    class Unserved:
        def __init__(self, address, handler, bridge, *more):
            made[sys.argv[1]] = bridge

        def serve_forever(self):
            pass

    keep, b.Server = (b.Server, sys.argv), Unserved
    try:
        for mode in ("--live", "--stub"):
            sys.argv = [str(SCRIPT), mode, "--hermes", fake.url, "--hermes-env", str(env)]
            with contextlib.redirect_stdout(io.TextIOWrapper(io.BytesIO())):
                b.main()
    except SystemExit as stopped:
        made["stopped"] = stopped.code
    finally:
        b.Server, sys.argv = keep
    check("the live bridge is started with the limit on how long an answer stays fresh",
          getattr(made.get("--live"), "fresh_for", None) == b.FRESH_FOR, made)
    # The stub, told where a Hermes is all the same, and asked under a
    # test's call id and under a call's.
    before = len(fake.requests), len(fake.patches)
    replies = [ask(made["--stub"], run, "Is anyone there") for run in ("smoke-55", "55")] \
        if "--stub" in made else []
    time.sleep(0.3)
    check("the stub bridge sends Hermes nothing, a title included",
          [reply["state"] for reply in replies] == ["answered"] * 2
          and getattr(made.get("--stub"), "title_session", "") is None
          and (len(fake.requests), len(fake.patches)) == before
          and not titled("smoke-55", 0) and not titled("55", 0),
          (made, replies, len(fake.requests), len(fake.patches), before))

    # 11. Hermes not there at all.
    fake.server.shutdown()
    fake.server.server_close()
    began = time.time()
    reply = ask(bridge, "99", "anyone home at all")
    check("a Hermes that is down is said so, after trying for a while",
          reply == {"state": "failed", "say": b.HERMES_DOWN} and 0.5 < time.time() - began < 5, reply)

text = log.getvalue()
WORDS = ("kitchen", "Seven degrees", "backup", "Traceback: something broke", "Restart the thing",
         "seventy", "bedroom", "Late answer", fake.key, "t" * 40)
leaked = [word for word in WORDS if word.lower() in text.lower()]
check("live mode logs no words of the caller or of Hermes, and no secret",
      not leaked and "chars" in text, leaked)
check("a turn nobody waited for is on record",
      "nobody waiting (session voice-" in text, text[-400:])
collected = [line for line in text.splitlines() if "run=41 answered" in line]
check("and a turn that was waited for is not said to have had nobody",
      collected and not any("nobody waiting" in line for line in collected), collected)
REASONS = ("finish_reason error", "finish_reason cancelled", "409 unknown_execution", "the deadline passed",
           "429 rate_limit_exceeded", "502 agent_incomplete", "the reply could not be read", "s: 401,",
           "after admission_queued", "the call is nearly over", "the reply is over the size")
missing = [reason for reason in REASONS if reason not in text]
check("every failure has its reason in the log", not missing, missing)
titles = [body["title"] for _, _, body in fake.patches if "title" in body]
SHAPE = re.compile(r"Voice (call|line test), [A-Z][a-z]{2} [1-9]\d? \d\d:\d\d:\d\d( \([A-Za-z0-9_.-]{1,64}\))?")
told = [title for title in titles
        if not SHAPE.fullmatch(title) or any(word.lower() in title.lower() for word in WORDS)]
check("no title has a word of the caller's or of Hermes' in it: what it is, when, and at most the call id",
      titles and not told, told[:3])

log = io.StringIO()
with contextlib.redirect_stdout(log):
    wordy, _ = live_bridge(log_text=True)
    fake2 = FakeHermes()
    env.write_text(f"API_SERVER_KEY={fake2.key}\n")
    wordy.answer = b.Hermes(fake2.url, env).answer
    fake2.plan = [said_ok("Loud and clear.")]
    ask(wordy, "7", "Can you hear me")
check("--log-text logs the question and the answer",
      "Can you hear me" in log.getvalue() and "Loud and clear." in log.getvalue(), log.getvalue())


# ------------------------------------------------- the bridge over HTTP, stub
b.LONG_POLL = 1
log = io.StringIO()
with contextlib.redirect_stdout(log):
    stub = b.Bridge("s" * 40, lambda turn, call: b.stub_answer(turn.message), log_text=True)
    server = b.Server(("127.0.0.1", 0), b.handler_for(stub, "stub"), stub,
                      [__import__("ipaddress").ip_network("192.0.2.0/24")])
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = "http://127.0.0.1:%d" % server.server_address[1]

    def call(path, body=None, token="s" * 40):
        data = None if body is None else json.dumps(body).encode()
        headers = {"Authorization": "Bearer " + token} if body is not None else {}
        try:
            with urllib.request.urlopen(urllib.request.Request(base + path, data=data, headers=headers),
                                        timeout=20) as r:
                return r.status, json.loads(r.read())
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read() or b"{}")

    check("healthz needs no token, names the mode and counts what is in flight",
          call("/healthz") == (200, {"ok": True, "mode": "stub", "in_flight": 0}))
    status, reply = call("/turn", {"message": "hi", "run_id": 1}, token="nope")
    check("a wrong token is refused in the common shape", status == 401 and reply["state"] == "failed")
    check("and its value is not logged", "nope" not in log.getvalue() and "s" * 40 not in log.getvalue())
    check("a call id that is not one is refused",
          all(call("/turn", {"message": "hi", "run_id": bad})[0] == 400
              for bad in ("{{x}}", "", ["a"], True, 1.5, "a\nb", "x" * 65, None)))
    check("an empty question is refused", call("/turn", {"message": "  ", "run_id": 1})[0] == 400)
    status, reply = call("/turn", {"message": "wait 2 seconds", "run_id": 7})
    check("a wait over the long poll comes back pending", reply.get("state") == "pending", reply)
    status, reply = call("/result", {"run_id": 7})
    while reply.get("state") == "pending":
        status, reply = call("/result", {"run_id": 7})
    check("and the second request gets the answer",
          reply == {"state": "answered", "say": "The stub waited 2 seconds and the code word is heron."}, reply)
    check("which is handed over once", call("/result", {"run_id": "7"})[1]["state"] == "failed")
    check("another call sees nothing of it", call("/result", {"run_id": 8})[1]["state"] == "failed")
    b.LONG_POLL = 5

    def gone(body):
        """A /turn whose client asks and is gone, by a reset, before the
        answer."""
        data = json.dumps(body).encode()
        with socket.create_connection(server.server_address) as sock:
            sock.sendall(b"POST /turn HTTP/1.1\r\nAuthorization: Bearer " + b"s" * 40
                         + b"\r\nContent-Length: %d\r\n\r\n" % len(data) + data)
            time.sleep(0.1)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))

    gone({"message": "Wait 1 second", "run_id": 10})
    first = {}
    worker = threading.Thread(target=lambda: first.update(reply=call("/turn", {"message": "Wait 1 second", "run_id": 9})))
    worker.start()
    time.sleep(0.3)
    check("a different question while one runs is not passed on",
          call("/turn", {"message": "something else", "run_id": 9})[1]["state"] == "busy")
    gone({"message": "wait 1 second", "run_id": 9})
    joined = call("/turn", {"message": "wait 1 second.", "run_id": 9})
    worker.join()
    check("the same question again joins the first", joined == first["reply"] and joined[1]["state"] == "answered", joined)
    status, reply = call("/turn", {"message": "The stub waited one second and the code word is heron", "run_id": 9})
    check("the answer coming back is an echo over HTTP too",
          reply == {"state": "echo", "say": b.HEARD_MYSELF}, reply)
    # The bridge has heard by now, or will in a moment, how each send went:
    # two that reached their request, and one for each call that did not.
    for _ in range(100):
        if stub.turns["9"].handed == 2 and log.getvalue().count("the asker had gone") == 2:
            break
        time.sleep(0.05)
    check("a send that failed because the asker had gone is on record",
          log.getvalue().count("the asker had gone") == 2, log.getvalue().count("the asker had gone"))
    check("an answer that reached the requests which stayed is not kept for the one that had gone",
          call("/result", {"run_id": 9})[1] == {"state": "failed", "say": b.NOTHING_WAITING})
    check("one whose only request had gone is still there for /result",
          call("/result", {"run_id": 10})[1]
          == {"state": "answered", "say": "The stub waited 1 seconds and the code word is heron."})

    # The peer check: this host is always let in; an address that is
    # neither this host's nor in --allow is not.
    check("this host is let in whatever --allow says", server.allowed("127.0.0.1"))
    check("an address outside --allow is refused", not server.allowed("198.51.100.9") and server.allowed("192.0.2.9"))
    # A stranger makes the server look at its Docker network again, in the
    # loop that accepts connections: briefly, and not for every stranger.
    looks = []
    keep, b.network_ranges = b.network_ranges, lambda name, patience=20: looks.append(patience) or server.allow
    server.network, server.network_read = "a-network", time.time() - 60
    refused = [server.verify_request(None, ("198.51.100.9", 1)) for _ in range(2)]
    b.network_ranges, server.network = keep, None
    check("a stranger is refused after one short look at the Docker network",
          refused == [False, False] and len(looks) == 1 and looks[0] <= 5, (refused, looks))

check("a refusal is logged", "refused:" in log.getvalue())

print()
print("tests: FAILED (" + ", ".join(FAILED) + ")" if FAILED else "tests: OK")
sys.exit(1 if FAILED else 0)
