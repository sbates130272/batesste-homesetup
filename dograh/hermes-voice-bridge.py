#!/usr/bin/env python3
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
r"""The voice bridge: what a Dograh call talks to when it wants Hermes.

A browser call to Dograh is answered by Dograh's own model. That model
knows nothing; for anything real it calls a tool, the tool posts here, and
this asks Hermes and hands the answer back to be read out. Hermes takes 40
to 100 seconds for a typical turn and Dograh ends a call whose model says
nothing for 35, so Hermes cannot be Dograh's model directly. A tool call
may run for 180 seconds with spoken fillers, and a second tool can wait
again, which is what the two endpoints here are for:

  POST /turn    {"message": "...", "run_id": <call id>}
                Ask. Waits up to LONG_POLL seconds for the answer.
  POST /result  {"run_id": <call id>}
                Wait again for the answer to the question already asked.
  GET  /healthz No token needed. Says which mode is running.

Both POSTs need "Authorization: Bearer <BRIDGE_TOKEN>" and answer with
{"state": ..., "say": "..."}; "say" is always something to read out.

  answered  "say" is Hermes' answer.
  pending   Hermes is still working; ask /result.
  busy      /turn only: a different question came in while one is still
            running. It was NOT passed on; "say" tells the caller so.
  failed    there is no answer: "say" gives the reason.

One call has one question at a time. A /turn that repeats the question in
progress waits on it, and one that repeats a question whose answer was
never collected gets that answer; neither asks Hermes twice. An answer is
handed over once: it goes to the requests already waiting for it, and
after that /result says there is nothing waiting, so an old answer is
never read out as a new one.

The call id is put into the request by Dograh itself, not by the model, so
a question is found again by the call it belongs to and the model never
has to copy an id.

ONLY --stub WORKS SO FAR. In stub mode nothing is sent to Hermes: the
bridge waits for the time named in the message and returns a sentence
with a code word in it. The time has to come with its unit -- "wait 60
seconds", "wait two minutes" -- and a message with no such time is
answered at once; the longest wait is 600 seconds. That is the experiment
the design rests on -- whether the front model calls the tool every time
with the caller's words intact, sits through a long wait, and reads the
answer back unchanged -- and it has to pass before this is given the key
to Hermes. It passed on 2026-12-21 for waits of 10, 60, 150 and 200
seconds, once each, with Dograh's default model answering the call. Those
calls were served by this file as it stood earlier that evening; what
changed afterwards (what is logged, the test for this host's own
addresses, the limits on a slow client) has been through the smoke test
and a scripted long wait, not another call.

Running the trial

  ./hermes-voice-bridge.py --init-secrets
  systemd-run --user --collect --unit batesste-dograh-hermes-voice-stub \
      "$PWD/hermes-voice-bridge.py" --stub
  systemctl --user status batesste-dograh-hermes-voice-stub
  ./hermes-voice-smoke.sh              # the bridge, from inside the container
  ./hermes-voice-provision.py          # credential, tools and workflow in Dograh
  journalctl --user -u batesste-dograh-hermes-voice-stub -f

systemd-run reports success even when the bridge exits at once, which is
why the status line is there. The unit is a transient one: it is gone
after a reboot. The bridge reads
the token once, at start, so restart the unit after the secrets file
changes and run the provisioning again. Then open the workflow in the
Dograh UI and start a web call:

  - Call from a device whose browser can exchange UDP with this server: a
    tailnet device, with the microphone allowed before the call starts. A
    call that ends within five seconds with no greeting, and
    `audio_output_write_failed` / `call status: system_cancelled` in the
    Dograh log, never had a media path. It says nothing about the model.
  - Wear headphones. Through speakers the agent hears its own voice and
    passes it on as a new question.
  - Say each request in one breath and then stay quiet until the answer
    has been read out. Dograh ends a turn after 0.6 s of silence, mutes
    the caller while a tool call is in flight and discards what is said
    then, and lets two recognised words interrupt an answer.
  - A wait under 150 s finishes inside one tool call; a longer one comes
    back "pending" and goes through hermes_voice_result. At exactly 150 s
    either can happen, so use 140 and 200. One call is cut at 20 minutes.

What a pass looks like here, for "Please wait 200 seconds.":

  run=N turn: 'Please wait 200 seconds.'
  run=N turn -> pending after 150s
  run=N result
  run=N answered after 200s
  run=N result -> answered

This log shows what reached the bridge. Whether the model called a tool
at all is in Dograh's log:

  docker logs --since 15m dograh-api-1 2>&1 | grep 'run_id=N\]' \
      | grep -v 'ws/signaling' \
      | grep -E 'Tool|Arguments|8790|Finishing run|timed out|Failed to write|chat/completions|audio/speech'

`HTTP Tool EXECUTED` and the `Arguments:` line after it are the tool
call and exactly what the model passed. A `chat/completions` line after
the caller spoke, followed by `audio/speech` with no tool line between
them, is the model answering by itself. (Leave the `ws/signaling` lines
filtered out: they carry the browser's session token.)

It listens on the Docker bridge address (172.17.0.1) and takes connections
only from Docker's own address ranges and from this host (--allow). The
address alone does not keep the LAN out: Linux accepts a packet for any
of its addresses on any interface, so a LAN machine that routes
172.17.0.1 here would reach the socket. The peer check refuses it, and
the token is the guard all the same.

Secrets are in ~/.config/batesste-dograh/hermes-voice.secrets (0600), one
NAME=value per line. --init-secrets creates it with a fresh BRIDGE_TOKEN
and prints nothing secret.

Usage:
    ./hermes-voice-bridge.py --init-secrets
    ./hermes-voice-bridge.py --stub [--bind ADDRESS] [--port PORT] [--allow CIDR ...]
"""

import argparse
import hmac
import ipaddress
import json
import os
import re
import secrets
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

SECRETS = Path.home() / ".config" / "batesste-dograh" / "hermes-voice.secrets"
BIND = "172.17.0.1"
PORT = 8790
# Docker's default address pools, which is where the Dograh containers
# are. This host is always allowed, whichever of its addresses it uses.
ALLOW = ("172.16.0.0/12",)
MIN_TOKEN = 32
MAX_BODY = 32 * 1024
MAX_MESSAGE = 4000
# How long one request waits for an answer. Under the tools' own 165 s
# timeout, which is under the 180 s Dograh allows a tool call before it
# ends the call.
LONG_POLL = 150
KEEP = 3600  # seconds a finished turn is remembered
# A client that connects and then says nothing is dropped after this long,
# and one that sends its request a byte at a time is dropped once the
# whole request has taken REQUEST_DEADLINE. The wait for an answer is not
# on the socket, so neither cuts it short.
SOCKET_TIMEOUT = 10
REQUEST_DEADLINE = 30
# Requests served at once. Dograh allows ten calls at a time; each can hold
# one request open for LONG_POLL.
MAX_CLIENTS = 32
STUB_MAX_WAIT = 600
RUN_ID_RE = re.compile(r"[A-Za-z0-9_.-]{1,64}\Z")

UNITS = {word: n for n, word in enumerate(
    "zero one two three four five six seven eight nine ten eleven twelve thirteen "
    "fourteen fifteen sixteen seventeen eighteen nineteen".split())}
TENS = {word: 10 * n for n, word in enumerate(
    "twenty thirty forty fifty sixty seventy eighty ninety".split(), start=2)}
TIME_UNITS = {"second": 1, "seconds": 1, "sec": 1, "secs": 1,
              "minute": 60, "minutes": 60, "min": 60, "mins": 60}


def read_secret(name):
    """The value of NAME in the secrets file, or ''. Never logged."""
    try:
        for line in SECRETS.read_text().splitlines():
            key, sep, value = line.partition("=")
            if sep and key.strip() == name:
                return value.strip()
    except OSError:
        pass
    return ""


def init_secrets():
    SECRETS.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(SECRETS.parent, 0o700)
    if SECRETS.exists():
        os.chmod(SECRETS, 0o600)
    try:
        text = SECRETS.read_text()
    except OSError:
        text = ""
    if any(line.partition("=")[0].strip() == "BRIDGE_TOKEN" for line in text.splitlines()):
        if len(read_secret("BRIDGE_TOKEN")) >= MIN_TOKEN:
            print(f"{SECRETS}: BRIDGE_TOKEN already there, left alone")
            return 0
        sys.exit(f"{SECRETS} has a BRIDGE_TOKEN line the bridge will not accept "
                 f"(under {MIN_TOKEN} characters). Remove that line by hand and run "
                 f"this again.")
    fd = os.open(SECRETS, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    with os.fdopen(fd, "a") as f:
        # A hand-made file may not end in a newline; without one the new
        # line would be glued onto the last value.
        if text and not text.endswith("\n"):
            f.write("\n")
        f.write(f"BRIDGE_TOKEN={secrets.token_urlsafe(48)}\n")
    os.chmod(SECRETS, 0o600)
    if len(read_secret("BRIDGE_TOKEN")) < MIN_TOKEN:
        sys.exit(f"{SECRETS}: the token was written but does not read back; "
                 f"look at the file by hand")
    print(f"{SECRETS}: BRIDGE_TOKEN written (0600)")
    return 0


def spoken_number(tokens):
    """The value of a run of number words -- digits, 'sixty', 'two hundred
    and fifty', 'one fifty', 'a' -- or None if it is not a number."""
    tokens = [t for t in tokens if t != "and"]
    if not tokens:
        return None
    if len(tokens) == 1 and tokens[0][0].isdigit():
        return float(tokens[0])
    if tokens in (["a"], ["an"]):
        return 1
    if tokens[0] in ("a", "an") and tokens[1:2] == ["hundred"]:
        tokens = ["one"] + tokens[1:]
    total, previous = 0, None
    for token in tokens:
        if token in UNITS:
            if previous in UNITS or previous == "tens-and-unit" \
                    or (previous in TENS and not 0 < UNITS[token] < 10):
                return None
            total += UNITS[token]
            previous = "tens-and-unit" if previous in TENS else token
        elif token in TENS:
            if previous in UNITS and 0 < total < 10:
                total = total * 100 + TENS[token]      # "one fifty" is 150
            elif previous in (None, "hundred"):
                total += TENS[token]
            else:
                return None
            previous = token
        elif token == "hundred":
            if previous not in UNITS or not 0 < total < 10:
                return None
            total *= 100
            previous = token
        else:
            return None
    return total


def seconds_named(message):
    """The wait a stub request asks for: the first number that is followed
    by 'seconds' or 'minutes', in digits or in words, since speech-to-text
    may spell it out. No such number is no wait."""
    tokens = re.findall(r"[a-z]+|\d+(?:\.\d+)?", message.lower())
    for at, token in enumerate(tokens):
        if token not in TIME_UNITS:
            continue
        start = at
        while start > 0 and (tokens[start - 1][0].isdigit() or tokens[start - 1] in UNITS
                             or tokens[start - 1] in TENS
                             or tokens[start - 1] in ("hundred", "and", "a", "an")):
            start -= 1
        # Longest run first, so "wait and ten seconds" still finds the ten.
        for begin in range(start, at):
            number = spoken_number(tokens[begin:at])
            if number is not None:
                return min(round(number * TIME_UNITS[token]), STUB_MAX_WAIT)
    return 0


def stub_answer(message):
    seconds = seconds_named(message)
    time.sleep(seconds)
    return f"The stub waited {seconds} seconds and the code word is heron."


def same_question(a, b):
    """Whether two messages are the same question, give or take case,
    spacing and punctuation -- what a repeated tool call may change."""
    def bare(text):
        return re.sub(r"[\W_]+", " ", text.casefold()).strip()
    return bare(a) == bare(b)


class Turn:
    def __init__(self, message):
        self.message = message
        self.started = time.time()
        self.finished = None
        self.done = threading.Event()
        self.state = "pending"
        self.say = ""
        self.delivered = False


class Bridge:
    def __init__(self, token, answer, log_text):
        self.token = ("Bearer " + token).encode()
        self.answer = answer
        self.log_text = log_text
        self.turns = {}
        self.lock = threading.Lock()
        self.refused = 0
        self.refusal_logged = 0.0
        self.refusal_timer = None

    def log(self, line):
        try:
            print(time.strftime("%Y-%m-%d %H:%M:%S"), line, flush=True)
        except (OSError, ValueError):
            pass  # a log line that cannot be written must not lose a turn

    def log_refusal(self, what):
        """One line for a refused request, at most every ten seconds: a
        flood must not fill the journal, and must not go unseen either.
        The ones held back are counted in a line of their own when the ten
        seconds are up."""
        with self.lock:
            now = time.time()
            if now - self.refusal_logged < 10:
                self.refused += 1
                if self.refusal_timer is None:
                    self.refusal_timer = threading.Timer(
                        10 - (now - self.refusal_logged), self._count_refusals)
                    self.refusal_timer.daemon = True
                    self.refusal_timer.start()
                return
            self.refusal_logged = now
        self.log(f"refused: {what}")

    def _count_refusals(self):
        with self.lock:
            count, self.refused, self.refusal_timer = self.refused, 0, None
            self.refusal_logged = time.time()
        if count:
            self.log(f"refused: {count} more in the last ten seconds")

    def _work(self, run, turn):
        try:
            turn.say = self.answer(turn.message)
            turn.state = "answered"
        except Exception as exc:  # the caller must hear something either way
            turn.say = "Hermes could not answer that."
            turn.state = "failed"
            self.log(f"run={run} failed: {type(exc).__name__}")
        turn.finished = time.time()
        turn.done.set()
        self.log(f"run={run} {turn.state} after {turn.finished - turn.started:.0f}s")

    def _prune(self, now):
        for key in [k for k, t in self.turns.items()
                    if t.finished and now - t.finished > KEEP]:
            del self.turns[key]

    def ask(self, run, message):
        """The turn to wait on for this question, or None if the call is
        busy with a different one."""
        with self.lock:
            self._prune(time.time())
            turn = self.turns.get(run)
            if turn is not None and not turn.done.is_set():
                if same_question(turn.message, message):
                    self.log(f"run={run} the same question again: waiting on the first")
                    return turn
                self.log(f"run={run} a different question while one is running: "
                         f"not passed on")
                return None
            if turn is not None and not turn.delivered \
                    and same_question(turn.message, message):
                self.log(f"run={run} the same question again: its answer was waiting")
                return turn
            if turn is not None and not turn.delivered:
                self.log(f"run={run} an answer was never collected; dropped")
            turn = self.turns[run] = Turn(message)
            try:
                threading.Thread(target=self._work, args=(run, turn), daemon=True).start()
            except RuntimeError:
                # No worker, so nothing would ever finish this turn.
                turn.state, turn.say = "failed", "Hermes could not answer that."
                turn.finished = time.time()
                turn.done.set()
        shown = repr(message[:200]) if self.log_text else f"{len(message)} chars"
        self.log(f"run={run} turn: {shown}")
        return turn

    def waiting(self, run):
        """The turn /result should wait on: one that is running, or one
        whose answer has not been handed over yet."""
        with self.lock:
            self._prune(time.time())
            turn = self.turns.get(run)
            return None if turn is None or turn.delivered else turn

    def reply(self, run, path, turn):
        """(body, turn-or-None): what to send, and the turn to mark as
        handed over once it has been sent. The state sent is logged: at
        the long-poll limit it is the only record of which way it went."""
        what = path.lstrip("/")
        if turn is None:
            self.log(f"run={run} {what} -> failed: nothing waiting")
            return {"state": "failed", "say": "There is no question waiting for an answer."}, None
        if turn.done.wait(LONG_POLL):
            self.log(f"run={run} {what} -> {turn.state}")
            return {"state": turn.state, "say": turn.say}, turn
        self.log(f"run={run} {what} -> pending after {time.time() - turn.started:.0f}s")
        return {"state": "pending", "say": "Hermes is still working on it."}, None


BUSY = {"state": "busy",
        "say": "I did not pass that on, because Hermes has not finished your last question."}
UNREACHABLE = "Hermes could not be reached."


def handler_for(bridge, mode):
    class Handler(BaseHTTPRequestHandler):
        server_version = "hermes-voice-bridge"
        sys_version = ""
        timeout = SOCKET_TIMEOUT

        def log_message(self, *args):  # the bridge writes its own log lines
            pass

        def setup(self):
            super().setup()
            # The socket timeout is per read. This bounds the whole request.
            self.deadline = threading.Timer(REQUEST_DEADLINE, self.too_slow)
            self.deadline.daemon = True
            self.deadline.start()

        def too_slow(self):
            bridge.log_refusal(f"from {self.client_address[0]}: request not "
                               f"complete after {REQUEST_DEADLINE}s")
            try:
                self.connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

        def finish(self):
            self.deadline.cancel()
            super().finish()

        def send(self, status, body):
            data = json.dumps(body).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)
            self.wfile.flush()

        def failed(self, status, say, error=None, run=None, known=True):
            """Refuse a request. Logged, or a tool call the bridge turned
            away would read like a tool call that was never made. A
            request without the token is logged at most every ten seconds;
            one with it always is."""
            body = {"state": "failed", "say": say}
            if error:
                body["error"] = error
            who = f"run={run}" if run else f"from {self.client_address[0]}"
            line = f"{who} {self.command} {self.path[:40]!r} {status}: {error or say}"
            if known:
                bridge.log("refused: " + line)
            else:
                bridge.log_refusal(line)
            self.send(status, body)

        def do_GET(self):
            self.deadline.cancel()
            if self.path == "/healthz":
                self.send(200, {"ok": True, "mode": mode})
            else:
                self.failed(404, UNREACHABLE, "not found", known=False)

        def do_POST(self):
            try:
                self.post()
            except OSError:
                raise  # the client went away; there is nobody to answer
            except Exception as exc:
                bridge.log(f"request failed: {type(exc).__name__}")
                self.failed(500, UNREACHABLE, "bridge error")

        def post(self):
            given = (self.headers.get("Authorization") or "").encode()
            if not hmac.compare_digest(given, bridge.token):
                self.failed(401, UNREACHABLE, "wrong or missing token", known=False)
                return
            if self.path not in ("/turn", "/result"):
                self.failed(404, UNREACHABLE, "not found")
                return
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                length = -1
            if not 0 < length <= MAX_BODY:
                self.failed(413, "That was too long to pass on.")
                return
            try:
                data = self.rfile.read(length)
            finally:
                self.deadline.cancel()     # the request is in; the wait may be long
            try:
                body = json.loads(data)
            except (ValueError, RecursionError):
                body = None
            run = body.get("run_id") if isinstance(body, dict) else None
            # Dograh sends its run number. Anything else -- a template that
            # was never filled in, a list, a line break -- is not a call id.
            if isinstance(run, int) and not isinstance(run, bool):
                run = str(run)
            if not isinstance(run, str) or not RUN_ID_RE.match(run):
                self.failed(400, "The call could not be identified.")
                return
            if self.path == "/result":
                bridge.log(f"run={run} result")
                turn = bridge.waiting(run)
            else:
                message = body.get("message")
                if not isinstance(message, str) or not message.strip():
                    self.failed(400, "I did not catch a question.", run=run)
                    return
                turn = bridge.ask(run, message.strip()[:MAX_MESSAGE])
                if turn is None:
                    bridge.log(f"run={run} turn -> busy")
                    self.send(200, BUSY)
                    return
            reply, handed_over = bridge.reply(run, self.path, turn)
            self.send(200, reply)
            if handed_over is not None:
                handed_over.delivered = True

    return Handler


def is_this_host(address):
    """Whether ADDRESS is one of this machine's own. The kernel may pick
    any of them as the source of a local connection, so the bind address
    alone is not the test. Asked of the routing table: a UDP socket
    "connected" to one of the machine's own addresses gets that same
    address as its source, and one connected anywhere else does not.
    Nothing is sent. (Trying to bind the address is no test here: this
    host sets net.ipv4.ip_nonlocal_bind for nginx, and with it any
    address can be bound.)"""
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
            probe.connect((address, 9))
            return probe.getsockname()[0] == address
    except OSError:
        return False


class Server(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 64

    def __init__(self, address, handler, bridge, allow):
        super().__init__(address, handler)
        self.bridge = bridge
        self.allow = allow
        self.slots = threading.BoundedSemaphore(MAX_CLIENTS)

    def verify_request(self, request, client_address):
        try:
            peer = ipaddress.ip_address(client_address[0])
        except ValueError:
            return False
        if any(peer in network for network in self.allow) \
                or is_this_host(client_address[0]):
            return True
        self.bridge.log_refusal(f"connection from {client_address[0]}, outside --allow")
        return False

    def process_request(self, request, client_address):
        if not self.slots.acquire(blocking=False):
            self.bridge.log_refusal(f"connection from {client_address[0]}, "
                                    f"{MAX_CLIENTS} already open")
            try:
                request.sendall(b"HTTP/1.0 503 Service Unavailable\r\n"
                                b"Content-Length: 0\r\n\r\n")
            except OSError:
                pass
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except BaseException:
            self.slots.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.slots.release()

    def handle_error(self, request, client_address):
        # A client that hangs up or times out is not worth a traceback.
        self.bridge.log(f"connection from {client_address[0]} dropped: "
                        f"{type(sys.exc_info()[1]).__name__}")


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--init-secrets", action="store_true",
                        help="create the secrets file with a fresh BRIDGE_TOKEN and exit")
    parser.add_argument("--stub", action="store_true",
                        help="answer from a timer, not from Hermes (the only mode so far)")
    parser.add_argument("--bind", default=BIND)
    parser.add_argument("--port", type=int, default=PORT)
    parser.add_argument("--allow", action="append", metavar="CIDR",
                        help=f"take connections from this range as well as from "
                             f"this host; repeatable. Default: {', '.join(ALLOW)}")
    args = parser.parse_args()

    if args.init_secrets:
        return init_secrets()
    if not args.stub:
        sys.exit("only --stub exists so far: the bridge has not been given a way to "
                 "reach Hermes yet")
    try:
        allow = [ipaddress.ip_network(cidr) for cidr in args.allow or ALLOW]
    except ValueError as exc:
        sys.exit(f"--allow: {exc}")
    try:
        mode = SECRETS.stat().st_mode
    except OSError:
        sys.exit(f"no {SECRETS}; run with --init-secrets first")
    if mode & 0o077:
        sys.exit(f"{SECRETS} can be read by other users; chmod 600 it first")
    token = read_secret("BRIDGE_TOKEN")
    if len(token) < MIN_TOKEN:
        sys.exit(f"no BRIDGE_TOKEN of at least {MIN_TOKEN} characters in {SECRETS}; "
                 f"run with --init-secrets first")

    # The caller's words go into the log; none of them may stop a line
    # from being written.
    sys.stdout.reconfigure(errors="backslashreplace")
    bridge = Bridge(token, stub_answer, log_text=True)
    server = Server((args.bind, args.port), handler_for(bridge, "stub"), bridge, allow)
    bridge.log(f"stub bridge listening on {args.bind}:{args.port}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
