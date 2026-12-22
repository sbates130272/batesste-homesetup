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
import socket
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
check("arithmetic keeps its stars and a link beside a footnote mark is not a picture",
      b.spoken("It is 2*3 and then 4*5.") == "It is 2*3 and then 4*5."
      and b.spoken("It works![1] Read [the guide](https://example.com/g) first.")
      == "It works![1] Read the guide first.")
mostly_markup = b.spoken(("- [item](https://example.com/" + "a" * 300 + ")\n") * 40)
check("an answer cut before it is cleaned still says there is more",
      mostly_markup.endswith(b.MORE) and len(mostly_markup) <= b.MAX_SAY, mostly_markup[-70:])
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
              "![" * 300000 + "\n](x)", "![a](b) " * 100000 + "Done."):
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


# --------------------------------------------------- a stand-in for Hermes
class FakeHermes:
    """Answers /v1/chat/completions from a script: `plan` is a list of
    (status, body, seconds to wait first); the last entry repeats."""

    def __init__(self):
        self.requests = []          # (headers, body) of every POST
        self.plan = []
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
                status, reply, wait = entry
                time.sleep(wait)
                try:
                    self.reply(status, reply)
                except OSError:
                    pass            # the bridge stopped waiting

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.url = "http://127.0.0.1:%d" % self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def keys(self):
        return [h.get("Idempotency-Key") for h, _ in self.requests]


def said_ok(text, reason="stop", **extra):
    return 200, dict({"choices": [{"message": {"role": "assistant", "content": text},
                                   "finish_reason": reason}]}, **extra), 0


def refusal(status, code):
    return status, {"error": {"message": code, "code": code}}, 0


fake = FakeHermes()
env.write_text(f"API_SERVER_KEY={fake.key}\n")
(SCRATCH / ".config" / "batesste-dograh").mkdir(parents=True)

# The times that matter, shortened.
b.RETRY_EVERY, b.QUEUED_RETRY, b.DOWN_WINDOW, b.BUSY_WINDOW = 0.05, 0.05, 0.6, 0.4
b.LONG_POLL, b.TURN_DEADLINE = 5, 2


def live_bridge(log_text=False, fresh_for=b.FRESH_FOR):
    hermes = b.Hermes(fake.url, env)
    return b.Bridge("t" * 40, hermes.answer, log_text=log_text, fresh_for=fresh_for), hermes


def ask(bridge, run, message):
    """What a /turn would get."""
    turn, at_once = bridge.ask(run, message)
    if turn is None:
        return at_once
    return bridge.reply(run, "/turn", turn)[0]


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
    fake.plan = [refusal(429, "rate_limit_exceeded")] * 2 + [said_ok("Got there.")]
    check("a busy Hermes is tried again", ask(bridge, "70", "patience please now")["say"] == "Got there.")
    fake.plan = [refusal(429, "rate_limit_exceeded")]
    check("and given up on in the end", ask(bridge, "71", "patience again please")["say"] == b.HERMES_BUSY)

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
    fake.plan = [said_ok("First."), said_ok("Second.")]
    ask(bridge, "85", "...")
    ask(bridge, "85", "!!!")
    check("messages with no words in them never share a key", fake.keys()[-1] != fake.keys()[-2])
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
    check("a filler coming back while a question runs is an echo, not a second question",
          reply == {"state": "echo", "say": ""} and len(fake.requests) == asked, reply)
    reply = ask(bridge, "94", "There is no question waiting for an answer")
    check("and so is any other sentence of the bridge's own", reply["state"] == "echo", reply)
    fake.plan = [said_ok("", "cancelled")]
    ask(bridge, "92", "stop that")
    asked = len(fake.requests)
    check("a failure sentence coming back is not a question either",
          ask(bridge, "92", "Hermes was stopped before it finished that")["state"] == "echo"
          and len(fake.requests) == asked)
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
    fake.plan = [said_ok("First look.")]
    turn, _ = quick.ask("95", "Is it finished")
    turn.done.wait(5)
    asked = len(fake.requests)
    again, _ = quick.ask("95", "is it finished?")
    check("the same question soon after gets the answer that was waiting",
          again is turn and len(fake.requests) == asked)
    time.sleep(0.4)
    reply = ask(quick, "95", "Is it finished")
    check("later, it is still given, and said to be the earlier answer",
          reply["say"] == b.FIRST_ASKED + "First look." and len(fake.requests) == asked, reply)
    fake.plan = [said_ok("Second look.")]
    reply = ask(quick, "95", "Is it finished")
    check("and asked once more, it is asked anew", reply["say"] == "Second look."
          and len(fake.requests) == asked + 1, (reply, len(fake.requests) - asked))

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
    except Exception as exc:
        check("the script answers over HTTP", False, repr(exc))
    finally:
        proc.terminate()
        script_log = proc.communicate(timeout=10)[0]
    check("the script logs no words and neither secret",
          "secret question" not in script_log and "secret answer" not in script_log
          and fake.key not in script_log and "u" * 40 not in script_log and "27 chars" in script_log,
          script_log[-300:])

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
           "429 rate_limit_exceeded", "502 agent_incomplete", "the reply could not be read", ": 401",
           "after admission_queued", "the call is nearly over", "the reply is over the size")
missing = [reason for reason in REASONS if reason not in text]
check("every failure has its reason in the log", not missing, missing)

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
    first = {}
    worker = threading.Thread(target=lambda: first.update(reply=call("/turn", {"message": "Wait 1 second", "run_id": 9})))
    worker.start()
    time.sleep(0.3)
    check("a different question while one runs is not passed on",
          call("/turn", {"message": "something else", "run_id": 9})[1]["state"] == "busy")
    joined = call("/turn", {"message": "wait 1 second.", "run_id": 9})
    worker.join()
    check("the same question again joins the first", joined == first["reply"] and joined[1]["state"] == "answered", joined)
    status, reply = call("/turn", {"message": "The stub waited one second and the code word is heron", "run_id": 9})
    check("the answer coming back is an echo over HTTP too",
          reply == {"state": "echo", "say": b.HEARD_MYSELF}, reply)

    # The peer check: this host is always let in; an address that is
    # neither this host's nor in --allow is not.
    check("this host is let in whatever --allow says", server.allowed("127.0.0.1"))
    check("an address outside --allow is refused", not server.allowed("198.51.100.9") and server.allowed("192.0.2.9"))

check("a refusal is logged", "refused:" in log.getvalue())

print()
print("tests: FAILED (" + ", ".join(FAILED) + ")" if FAILED else "tests: OK")
sys.exit(1 if FAILED else 0)
