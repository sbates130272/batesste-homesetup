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
{"state": ..., "say": "..."}:

  answered  "say" is Hermes' answer, made fit to read aloud.
  pending   Hermes is still working; ask /result.
  busy      /turn only: something else came in while a question is still
            running. It was NOT passed on, and the answer to the one in
            progress is still to be collected with /result. "say" tells
            the caller so, or is empty when what came in was a sentence
            of the bridge's own back through the caller's microphone:
            there is nothing to say to that.
  echo      /turn only, with no question running: the "question" is the
            bridge's own voice coming back through the caller's
            microphone. Not passed on; "say" is one short sentence the
            first time and empty straight after, so that the sentence
            does not become the next echo. After that silence Dograh
            ends the call if the caller says nothing for 35 seconds: a
            call that only hears itself ends.
  failed    there is no answer: "say" gives the reason.

One call has one question at a time. A /turn that repeats the question in
progress waits on it, and one that repeats a question whose answer was
never collected gets that answer (in live mode marked as the earlier one
once it has waited a minute); neither asks Hermes twice. A failure that
was never collected is given the same way, but in live mode only for a
minute: after that the question is asked again. An answer is handed over
once: it goes to the requests already waiting for it, and after that
/result says there is nothing waiting, so an old answer is never read out
as a new one.

The call id is put into the request by Dograh itself, not by the model, so
a question is found again by the call it belongs to and the model never
has to copy an id.

Live mode (--live)

A question becomes one request to Hermes' own API on this host:

  POST http://127.0.0.1:8642/v1/chat/completions      (not streaming)
  X-Hermes-Session-Id: voice-<date>-<call id>         one session per call
  Idempotency-Key: <one per question>

with a system message that asks for an answer fit for the ear. The
session header gives the call its memory: Hermes takes the last message
as the question and the history from the session. The key makes a retry
safe: Hermes joins the turn already running for that key, or replays its
result, and never runs a question twice. A question repeated by the
caller after the bridge gave up on it (timed out, Hermes down) is sent
under the same key for the same reason. The keys are kept in memory: a
question still running in Hermes when the bridge is restarted is a new
question if it is asked again, which is why deploy.sh will not restart a
bridge that is waiting on Hermes.

Hermes sends nothing until the turn ends, so the limit is the bridge's:
TURN_DEADLINE seconds a question, and never past the 20 minutes Dograh
allows a call. A turn the bridge stops waiting for carries on in Hermes,
and so does one whose caller hung up; the full answer is in the Hermes
session either way. Nobody can stop a question once it is asked.

Left to itself Hermes titles a session from the first words spoken in
it, so the bridge gives each of its sessions a title: "Voice call, Dec 22
11:05:03", the time the bridge first heard of the call, by this host's
clock. A call id that the smoke test or --test-tools made up (smoke-...,
tool-test-...) gets "Voice line test, ..." and is archived in the same
request, so that tests do not pile up in the chat list; a real call
stays in it. That is one

  PATCH http://127.0.0.1:8642/api/sessions/<session>    {"title": ...}

with the same key, once a call, when the call's first answer is there.
It is not sent sooner: Hermes makes the session while it works on the
first question and says nothing until that turn ends. Hermes refuses a
title that another session holds, archived or not, which is why this one
has the seconds in it. Refused all the same, it is sent once more with
the call id after it and then left; a test is then archived without a
title. Each request is given TITLE_TIMEOUT seconds and none is sent
again. Whatever comes of it is one line in the log and nothing on the
call: the thread that asked Hermes lets the answer go first and sends
this afterwards, so no caller waits for it. Hermes counts a title set
this way as the owner's own, and its title model leaves those alone. A
call that never got an answer gets no title, and a test that never got
one is not archived: it stays in the list under the title Hermes gave
it, which is where to look for what went wrong. A bridge restarted in
the middle of a call titles the session again, from when it next heard
of the call.

What comes back is cleaned before it is read out (spoken()): no markdown,
code, links, tables or pictographs, one line, at most MAX_SAY characters.
A failure is a sentence too; they are the constants below.

The key to Hermes is the API_SERVER_KEY line of ~/.hermes/.env, read at
start and again if Hermes refuses it. It is never logged and never
copied. That key is as strong as Hermes. By the owner's decision the
voice line reaches the default agent with the tools it has in chat, the
shell and file edits included, and nobody approves anything on a call.
Hermes runs a flagged command if its permanent approvals list covers it
and refuses any other at once; its code-execution tool is refused on
every turn nobody attends, whatever that list says, unless
approvals.unattended_mode is changed in Hermes. What a voice turn may do
is therefore decided in Hermes (that list, that setting, and the toolset
of its API route), not here. What is here is the
token, the peer check, the note that tells Hermes to change nothing it
was not clearly asked to change, and the refusal of what can be told to
be an echo before Hermes sees it.

Live mode logs no words, only lengths, states, times and the session id:
the Hermes session holds the transcript. --log-text adds the first 200
characters of each question and answer, for a trial. The session's title
has no word of the caller's in it either.

Stub mode (--stub)

Nothing is sent to Hermes: the bridge waits for the time named in the
message and returns a sentence with a code word in it. The time has to
come with its unit -- "wait 60 seconds", "wait two minutes" -- and a
message with no such time is answered at once; the longest wait is 600
seconds. That is the experiment the design rests on -- whether the front
model calls the tool every time with the caller's words intact, sits
through a long wait, and reads the answer back unchanged. It passed on
2026-12-21 for waits of 10, 60, 150 and 200 seconds, once each, with
Dograh's default model answering the call.

Running a stub trial

The live bridge is the unit batesste-dograh-hermes-voice, installed by
deploy.sh. A stub trial borrows its port:

  systemctl --user stop batesste-dograh-hermes-voice
  systemd-run --user --collect --unit batesste-dograh-hermes-voice-stub \
      "$PWD/hermes-voice-bridge.py" --stub
  systemctl --user status batesste-dograh-hermes-voice-stub
  ./hermes-voice-smoke.sh              # the bridge, from inside the container
  journalctl --user -u batesste-dograh-hermes-voice-stub -f
  ...
  systemctl --user stop batesste-dograh-hermes-voice-stub
  systemctl --user start batesste-dograh-hermes-voice

systemd-run reports success even when the bridge exits at once, which is
why the status line is there. The bridge reads the token once, at start,
so restart it after the secrets file changes and run
./hermes-voice-provision.py again. Then open the workflow in the Dograh
UI and start a web call:

  - Call from a device whose browser has a path for the audio: a tailnet
    device, or one behind SSH forwards that also forwards 3478 to the
    stack's relay (see the README). Allow the microphone before the call
    starts. A call that ends within five seconds with no greeting, and
    `audio_output_write_failed` / `call status: system_cancelled` in the
    Dograh log, never had a media path. It says nothing about the model.
  - Say each request and then stay quiet until the answer has been read
    out. The turn ends when the sentence sounds finished, or after three
    seconds of silence. The caller is muted while a tool call is in
    flight and while an answer is read; what is said then is lost.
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
filtered out: they carry the browser's session token. Dograh's log holds
the caller's words in the `Arguments:` lines whatever this bridge logs.)

Who can connect

It listens on the Docker bridge address (172.17.0.1) and takes connections
only from this host and from the Docker network named with
--allow-network (or the ranges given with --allow; by default all of
Docker's own). The address alone does not keep the LAN out: Linux accepts
a packet for any of its addresses on any interface, so a LAN machine that
routes 172.17.0.1 here would reach the socket. The peer check refuses it,
and the token is the guard all the same.

Secrets are in ~/.config/batesste-dograh/hermes-voice.secrets (0600), one
NAME=value per line. --init-secrets creates it with a fresh BRIDGE_TOKEN
and prints nothing secret.

Exit status 78 means the configuration is wrong (no secrets file, no
token, no key to Hermes): starting again would not help. Anything else
that stops the bridge is worth a restart.

Usage:
    ./hermes-voice-bridge.py --init-secrets
    ./hermes-voice-bridge.py --live [--hermes URL] [--hermes-env PATH] [--log-text]
    ./hermes-voice-bridge.py --stub
    ./hermes-voice-bridge.py --check-config [--live]    # exit 0 or 78, prints nothing secret
    ./hermes-voice-bridge.py --check-hermes             # is Hermes up, is the key accepted
  with, for --live and --stub:
        [--bind ADDRESS] [--port PORT] [--allow CIDR ... | --allow-network NAME]
"""

import argparse
import difflib
import hmac
import http.client
import ipaddress
import json
import os
import re
import secrets
import socket
import subprocess
import sys
import threading
import time
import urllib.parse
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

SECRETS = Path.home() / ".config" / "batesste-dograh" / "hermes-voice.secrets"
HERMES_ENV = Path.home() / ".hermes" / ".env"
HERMES_URL = "http://127.0.0.1:8642"
BIND = "172.17.0.1"
PORT = 8790
EX_CONFIG = 78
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

# ---- live mode ----
# How long the bridge waits for Hermes on one question: /turn and up to
# two /result calls. Hermes has no wall-clock limit of its own on this
# route and sends nothing until the turn ends.
TURN_DEADLINE = 420
# Dograh ends a call this long after it started, whatever is going on
# (max_call_duration in hermes-voice-provision.py). A question is given
# up early enough for the caller to hear that it was.
CALL_LIMIT = 1200
# Counted from when the bridge first hears of a call, which is its first
# question and so some way into it: hence a margin this wide.
CALL_MARGIN = 90
RETRY_EVERY = 3      # seconds between attempts while Hermes is not answering
DOWN_WINDOW = 90     # ... and how long that is put up with: a restart drains first
BUSY_WINDOW = 30     # the same for "too many turns running"
QUEUED_RETRY = 5     # Hermes saved the question across a restart; look again
MIN_HERMES_KEY = 16  # Hermes refuses to start with a shorter one
MAX_REPLY = 8 * 1024 * 1024   # an answer can carry an inlined picture
MAX_SAY = 700        # characters read out: about 45 seconds
MAX_CLEAN = 4000     # of an answer, as much as is looked at to find them
SAY_RATE = 15        # characters a second, roughly, when read out
# An answer that reaches the caller later than this after it was ready, or
# after the question was first asked and given up on, is said to be the
# earlier one: "is it finished?" may have a different answer by now. A
# failure nobody collected in that time is not said: the question is
# asked again.
FRESH_FOR = 60
# The answer coming back through the microphone: a "question" that holds
# most of what was just said, or the end of it, while it is being read
# out and for this long after.
ECHO_AFTER = 20
ECHO_MIN_WORDS = 4
ECHO_SHARE = 0.6     # of the answer's words found in the message, in order
ECHO_TAIL = 0.7      # of the message's words that are the answer's last words
# How long Hermes is given for each request that titles a session. Nobody
# waits on it: the call's answer is let go first.
TITLE_TIMEOUT = 10
# The call ids the smoke test and --test-tools make up (tests/run.sh
# checks that both are still known here). A call from Dograh has a number.
TEST_RUN_RE = re.compile(r"(?:smoke|tool-test)(?:-|\Z)")

VOICE_NOTE = (
    "This message comes from the voice line. The owner is on a call: a speech "
    "recogniser wrote down what they said, and your reply will be read aloud. The "
    "transcript may contain mis-hearings; go by the most likely meaning. If it makes "
    "no sense as a request, or it is your own last reply coming back, say so in one "
    "sentence and do nothing else. Reply in plain spoken sentences and start with the "
    "answer: two or three short sentences, more only if asked, never over a hundred "
    "words. No markdown, lists, tables, code, emoji, URLs or file paths. Say each "
    "number once, the way a person would say it. Finish the work in this turn. Do not "
    "start background work or hand anything off to finish later: only this reply "
    "reaches the caller. Nobody can approve a command during a call. If one is "
    "refused, do not try another way; say what was refused and that it needs the "
    "chat. Change nothing (files, services, schedules, messages) unless the caller "
    "clearly asked for that change, and if a request to change or remove something "
    "could have been misheard, ask the caller to say it again before doing it. Never "
    "say something was done before it was. If the full answer is long, give the gist "
    "and say the details are in this session."
)

# What the caller hears when there is no answer.
HERMES_DOWN = ("Hermes is not answering right now. If you ask again, use the same "
               "words, so that it is not done twice.")
KEY_REFUSED = "Hermes refused the voice line's key. That has to be fixed on the server."
TURN_FAILED = "Hermes ran into a problem and did not finish that."
TIMED_OUT = ("Hermes is taking too long, so I have stopped waiting. If it finishes, "
             "the answer will be in the Hermes session.")
HERMES_BUSY = "Hermes has too much running right now. Try again in a minute."
STUCK = "This call's Hermes session is stuck. Hang up and call again."
STOPPED = "Hermes was stopped before it finished that."
NOTHING = "Hermes finished without saying anything."
NOT_FOR_THE_EAR = ("Hermes answered with something that cannot be read aloud, such as "
                   "code or a picture. It is in the Hermes session.")
TOO_LARGE = "Hermes' answer is too large to read out. It is in the Hermes session."
QUEUED = ("Hermes is restarting. It has your question and will do it when it is "
          "back, so do not ask it again.")
NO_TIME = "There is no time left in this call for another question. Please call again."
NO_ANSWER = "Hermes could not answer that."
NOTHING_WAITING = "There is no question waiting for an answer."
STILL_WORKING = "Hermes is still working on it."
FIRST_ASKED = "From when you first asked: "
MORE = " The rest is in the Hermes session."
CUT_SHORT = " That answer was cut short; the rest is in the Hermes session."
EDITS_FAILED = " Some file edits failed; the details are in the Hermes session."
# Said once when the bridge hears its own voice. Not said a second time in
# a row: a sentence that comes back is the next echo.
HEARD_MYSELF = "Sorry, I heard my own voice there. Go ahead."
TOO_LONG = "That was too long to pass on."
NO_CALL_ID = "The call could not be identified."
NO_QUESTION = "I did not catch a question."
# What the agent says when a call starts (GREETING in
# hermes-voice-provision.py; tests/run.sh keeps the two the same). Dograh
# says it, not the bridge, but through a speaker it comes back like the rest.
GREETING = "Hermes voice line. What do you need?"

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


def bare_words(text):
    """TEXT as lower-case words: no punctuation, no spacing. A sign before
    a digit and a point or colon between digits are kept: "minus 5" and
    "5", "1.5" and "15" are not the same thing to ask about."""
    text = re.sub(r"(?<![\w.])-(?=\d)", " minus ", text.casefold())
    text = re.sub(r"(?<=\d)[.:](?=\d)", "\u00b7", text)
    return re.sub(r"[^\w\u00b7]+|_+", " ", text).split()


def same_question(a, b):
    """Whether two messages are the same question, give or take case,
    spacing and punctuation -- what a repeated tool call may change. A
    message with no words in it is the same as nothing."""
    words = bare_words(a)
    return bool(words) and words == bare_words(b)


def is_echo(message, said):
    """Whether MESSAGE is SAID coming back through a microphone. What a
    leak looks like: the message holds most of the answer, in the answer's
    order, or it is the answer's last words (the mute lifted early).
    Speech recognition garbles an echo, so this catches a clear one and
    lets a doubtful one through. A caller's own follow-up may use the
    answer's words, but neither most of them nor exactly its ending."""
    heard, answer = bare_words(message), bare_words(said)
    if len(heard) < ECHO_MIN_WORDS or not answer:
        return False
    blocks = difflib.SequenceMatcher(None, heard, answer, autojunk=False).get_matching_blocks()
    # Only for an answer long enough to be told from a few shared words:
    # the echo of a shorter one is under ECHO_MIN_WORDS itself.
    if len(answer) >= ECHO_MIN_WORDS \
            and sum(block.size for block in blocks) / len(answer) >= ECHO_SHARE:
        return True
    tail = [block for block in blocks if block.size and block.b + block.size == len(answer)]
    return bool(tail) and tail[0].size / len(heard) >= ECHO_TAIL


# Pictographs, dingbats, arrows, variation selectors and joiners: nothing
# a voice can say.
UNSPOKEN = re.compile("[\U0001F000-\U0001FAFF\u2190-\u21FF\u2300-\u23FF\u2460-\u24FF"
                      "\u2600-\u27BF\u2B00-\u2BFF\uFE00-\uFE0F\u200B-\u200F\u2060-\u2064"
                      "\uFEFF]")
CONTROL = re.compile(r"[\x00-\x08\x0b-\x1f\x7f]")
SILENT = {"[SILENT]", "SILENT", "NO_REPLY", "NO REPLY"}
# The footer Hermes appends when a file edit it reported did not happen.
VERIFIER = "File-mutation verifier:"


COMMAND_WORDS = set(
    "sudo su rm rmdir mv cp ln cat tee touch mkdir ls cd dd shred truncate wipefs mkfs fdisk "
    "parted mount umount git gh docker podman kubectl helm systemctl service journalctl "
    "crontab shutdown reboot poweroff halt kill pkill killall ssh scp rsync curl wget chmod "
    "chown chgrp usermod passwd apt dnf yum snap brew pip uv python python3 node npm npx yarn "
    "cargo go make cmake bash sh zsh env export source nohup xargs echo sed awk grep find tar "
    "ip iptables nft ufw tailscale hermes ansible ansible-playbook terraform".split())


def is_command(span):
    """Whether text between backticks is a command line, as opposed to a
    name, a path or a value: it has a flag or a shell operator, or it
    starts with a command and goes on. A list of command words, so a
    command it does not know is read out; nothing here is enforcement."""
    words = span.split()
    return bool(re.search(r"(?:^|\s)-{1,2}[A-Za-z]|[|;&<>]|\$\(", span)
                or (len(words) > 1 and words[0].split(".")[0] in COMMAND_WORDS))


def without_images(text):
    """TEXT with markdown images taken out, in one pass: an inlined picture
    is megabytes of base64, and a pattern would walk it more than once. An
    image is "![", an alt text with no "]" or line break in it, "](", and
    the rest up to ")"."""
    out, at = [], 0
    # Where the line ends and where its next "]" is, each looked up once
    # and kept, and whether any ")" is left at all: -2 is not looked up
    # yet, -1 is none left.
    line_end = closing = paren = -2
    while True:
        start = text.find("![", at)
        if start < 0:
            out.append(text[at:])
            return "".join(out)
        if line_end < start:        # a new line: look both up again, once
            line_end = text.find("\n", start)
            line_end = len(text) if line_end < 0 else line_end
            closing = -2
        if closing != -1 and closing < start + 2:
            closing = text.find("]", start + 2, line_end)
        end = -1
        if closing >= 0 and text.startswith("](", closing):
            if paren != -1 and paren < closing + 2:
                paren = text.find(")", closing + 2)
            end = paren
        if end < 0:                 # "![" that opens no image: keep it and look further on
            out.append(text[at:start + 2])
            at = start + 2
            continue
        out.append(text[at:start])
        out.append(" ")
        at = end + 1


def without_thinking(text):
    """TEXT with <think>...</think> blocks taken out, in one pass."""
    out, at, lowered = [], 0, text.lower()
    while True:
        start = lowered.find("<think>", at)
        end = lowered.find("</think>", start) if start >= 0 else -1
        if end < 0:
            out.append(text[at:])
            return "".join(out)
        out.append(text[at:start])
        out.append(" ")
        at = end + len("</think>")


def fit(text, limit, more):
    """TEXT cut at a sentence end so that, with MORE after it, it is no
    longer than LIMIT. Unchanged if it fits already."""
    if len(text) <= limit:
        return text
    cut = text[:limit - len(more)]
    ends = [m.end() for m in re.finditer(r"[.!?](?=\s|\Z)", cut)]
    if ends and ends[-1] >= limit // 3:
        cut = cut[:ends[-1]]
    else:
        cut = cut[:-1].rsplit(" ", 1)[0].rstrip(",;:") + "."
    return cut + more


def spoken(text, limit=MAX_SAY, more=MORE):
    """Hermes' answer as one line a voice can read: markdown, code, links,
    tables and pictographs taken out, cut at a sentence end if it is over
    LIMIT, with MORE to say that it was. A command line in backticks is
    replaced; a name or a path in backticks is read."""
    there_was_something = bool(text.strip())
    text = without_thinking(without_images(text.replace("\r\n", "\n").replace("\r", "\n")))
    edits_failed = VERIFIER in text
    if edits_failed:
        text = text[:text.index(VERIFIER)]
        there_was_something = bool(text.strip())
    # Fenced code out, then no more than MAX_CLEAN characters, in whole
    # lines: only MAX_SAY are read, and the patterns below are not all
    # linear. What is left out by that is said to be left out.
    kept, fenced = [], False
    for line in text.split("\n"):
        if re.match(r"\s*(```|~~~)", line):
            fenced = not fenced
        elif not fenced:
            kept.append(line)
    text = "\n".join(kept).lstrip()
    capped = len(text) > MAX_CLEAN
    if capped:
        text = text[:MAX_CLEAN]
        text = text[:text.rfind("\n")] if "\n" in text else text
    text = CONTROL.sub(" ", text)
    text = re.sub(r"\[([^\]\n]+)\]\([^)\n]*\)", r"\1", text)            # a link keeps its text
    text = re.sub(r"(?m)^[ \t]*MEDIA:\S+[ \t]*$", " ", text)
    text = re.sub(r"MEDIA:\S+", "a file", text)
    text = re.sub(r"\b(?:https?://|data:[a-z]+/)\S+", "a link", text)
    text = re.sub(r"`([^`\n]+)`",
                  lambda m: "a command" if is_command(m.group(1)) else m.group(1), text)
    lines = []
    for line in text.split("\n"):
        marks = line.strip()
        if marks and "-" in marks and not marks.strip("|:- \t"):          # a table or horizontal rule
            continue
        line = re.sub(r"^\s*(?:#{1,6}\s+|>+\s?|[-*+\u2022]\s+|\d{1,3}[.)]\s+)+", "", line)
        if "|" in line:
            line = ", ".join(cell.strip() for cell in line.strip().strip("|").split("|")
                             if cell.strip())
        # Emphasis marks go; a star, a tilde or an underscore inside a
        # word or a number is not one and stays.
        line = re.sub(r"(?<![\w*])(\*{1,3}|~~|__)(?=\S)(.+?)(?<=\S)\1(?![\w*])", r"\2", line)
        line = re.sub(r"(?<![\w*])_(?=\S)(.+?)(?<=\S)_(?![\w*])", r"\1", line)
        line = " ".join(UNSPOKEN.sub("", line.replace("`", "")).split())
        if not line:
            continue
        if line[-1] not in ".!?:;,":
            line += "."
        lines.append(line)
    text = " ".join(lines)
    if text.rstrip(".").upper() in SILENT:
        text, there_was_something = "", False
    # The notice that an edit failed is never the part that is cut off.
    notice = EDITS_FAILED if edits_failed else ""
    limit -= len(notice)
    if not text:
        text = NOT_FOR_THE_EAR if there_was_something else NOTHING
    else:
        # After the cap there is always more, however little is left of
        # what was inside it: MORE goes on first, and room is made for it.
        text = fit(text + more if capped else text, limit, more)
    return text + notice


def read_hermes_key(path):
    """The value of the last API_SERVER_KEY line in Hermes' .env, or ''.
    Only that line is looked at, and it is read the way Hermes' own
    loader reads it: a quoted value ends at its closing quote, an
    unquoted one at a comment. Never logged."""
    key = ""
    try:
        for line in Path(path).read_text(encoding="utf-8-sig", errors="replace").splitlines():
            line = line.strip()
            if line.startswith("export "):
                line = line[len("export "):].lstrip()
            name, sep, value = line.partition("=")
            if not sep or name.strip() != "API_SERVER_KEY":
                continue
            value = value.strip()
            if value[:1] in ("'", '"'):
                closing = value.find(value[0], 1)
                value = value[1:closing] if closing > 0 else value[1:]
            else:
                value = re.split(r"\s+#", value, maxsplit=1)[0]
            key = value
    except OSError:
        pass
    # A key Hermes would refuse to start with, or one that cannot go into a
    # header, is no key.
    usable = len(key) >= MIN_HERMES_KEY and re.fullmatch(r"[\x21-\x7e]+", key)
    return key if usable else ""


class Failed(Exception):
    """A question that ends without an answer. SAY is read to the caller;
    REASON goes to the log."""

    def __init__(self, say, reason):
        super().__init__(reason)
        self.say, self.reason = say, reason


class Call:
    """What is remembered about one call."""

    def __init__(self, run):
        self.run = run
        self.first_seen = self.last_used = time.time()
        self.session = None       # the Hermes session, named at the first question
        self.titled = False       # that session was given its title, or it was tried
        self.stuck = False        # Hermes will take nothing more on that session
        # Questions sent to Hermes whose fate is not known, by their bare
        # words: (key, the words as sent, when first asked). The same
        # words asked again go under the same key.
        self.unsettled = {}
        self.said = ""            # the last thing handed over to be read out
        self.said_at = 0.0
        self.echo_refused = None  # the words last refused as an echo, and when
        self.echo_refused_at = 0.0


class Turn:
    def __init__(self, message):
        self.message = message
        self.key = uuid.uuid4().hex
        self.first_asked = None   # set when this is an earlier question again
        self.started = time.time()
        self.finished = None
        self.done = threading.Event()
        self.state = "pending"
        self.say = ""
        self.delivered = False
        self.handed = 0           # requests the answer was sent to
        self.waiters = 0


def title_of(call):
    """What CALL's Hermes session is called in the chat list: what it is,
    and when the bridge first heard of it by this host's clock. To the
    second, because Hermes refuses a title that another session holds and
    two calls can start in one minute. None of the caller's words."""
    at = time.localtime(call.first_seen)
    kind = "Voice line test" if TEST_RUN_RE.match(call.run) else "Voice call"
    return "%s, %s %d %s" % (kind, time.strftime("%b", at), at.tm_mday,
                             time.strftime("%H:%M:%S", at))


class Hermes:
    """The client side of Hermes' API server, for one question at a time
    per call."""

    def __init__(self, url, env_path):
        parts = urllib.parse.urlsplit(url)
        if parts.scheme != "http" or not parts.hostname:
            raise ValueError(f"--hermes: {url!r} is not an http:// address")
        self.host, self.port = parts.hostname, parts.port or 80
        self.prefix = parts.path.rstrip("/")
        self.env_path = env_path
        self.key = read_hermes_key(env_path)

    def request(self, method, path, timeout, headers=None, body=None):
        """(status, body, whole): WHOLE is False when the body is shorter
        than Hermes said it would be or longer than MAX_REPLY. TIMEOUT
        bounds the wait for the reply's head and, as a whole, the reading
        of its body; a head that arrives a byte at a time is not bounded
        beyond each read."""
        deadline = time.time() + timeout
        connection = http.client.HTTPConnection(self.host, self.port, timeout=timeout)
        try:
            connection.request(method, self.prefix + path, body=body, headers=headers or {})
            # Kept here: the connection lets go of its socket once the
            # reply's head is in, and the reads below still need timing.
            sock = connection.sock
            response = connection.getresponse()
            chunks, size = [], 0
            # The response closes itself, and with it the socket, once its
            # last byte has been read.
            while size <= MAX_REPLY and not response.isclosed():
                left = deadline - time.time()
                if left <= 0:
                    raise TimeoutError("the reply did not finish in time")
                sock.settimeout(left)
                chunk = response.read1(65536)
                if not chunk:
                    break
                chunks.append(chunk)
                size += len(chunk)
            expected = response.getheader("Content-Length")
            whole = size <= MAX_REPLY and (expected is None or not expected.isdigit()
                                           or int(expected) == size)
            return response.status, b"".join(chunks), whole
        finally:
            connection.close()

    def check(self, patience=0):
        """(ok, what to say about it): is Hermes up, and does it take the
        key. A Hermes that is not there yet is waited for up to PATIENCE
        seconds: its port is closed for half a minute after a restart."""
        until = time.time() + patience
        while True:
            try:
                status, _, _ = self.request("GET", "/health", 5)
                if status != 200:
                    return False, f"Hermes answered /health with HTTP {status}"
                status, _, _ = self.request("GET", "/health/detailed", 5,
                                            {"Authorization": "Bearer " + self.key})
                break
            except (OSError, http.client.HTTPException) as exc:
                if time.time() >= until:
                    return False, f"Hermes is not reachable ({type(exc).__name__})"
                time.sleep(3)
        if status == 200:
            return True, "Hermes reachable, key accepted"
        if status == 401:
            return False, "Hermes reachable, but it refuses the key"
        return False, f"Hermes answered the key check with HTTP {status}"

    @staticmethod
    def error_code(data):
        """The `error.code` of a refusal, if it is a plain word; else ''."""
        try:
            code = json.loads(data)["error"]["code"]
        except (ValueError, LookupError, TypeError):
            return ""
        return code if isinstance(code, str) and re.fullmatch(r"[a-z_]{1,40}", code) else ""

    @staticmethod
    def read_answer(data, limit=MAX_SAY):
        """What to say for a 200 reply, in at most LIMIT characters, or
        Failed."""
        try:
            body = json.loads(data)
            choice = body["choices"][0]
            content = choice["message"].get("content")
            reason = choice.get("finish_reason")
            details = body.get("hermes")
        except (ValueError, LookupError, TypeError, AttributeError):
            raise Failed(TURN_FAILED, "the reply could not be read") from None
        if reason == "error":       # the text is a diagnostic, not an answer
            raise Failed(TURN_FAILED, "finish_reason error")
        if reason == "cancelled":
            raise Failed(STOPPED, "finish_reason cancelled")
        content = content if isinstance(content, str) else ""
        if reason == "length" and isinstance(details, dict) \
                and details.get("error_code") == "output_truncated":
            # One closing sentence, and room for it.
            say = spoken(content, limit - len(CUT_SHORT), more="")
            return say if say in (NOTHING, NOT_FOR_THE_EAR) else say + CUT_SHORT
        return spoken(content, limit)

    def answer(self, turn, call):
        """Ask Hermes TURN's question for CALL and return what to say."""
        if call.stuck:
            raise Failed(STUCK, "the session was refused earlier in this call")
        deadline = min(turn.started + TURN_DEADLINE,
                       call.first_seen + CALL_LIMIT - CALL_MARGIN)
        if deadline - time.time() < 1:
            # Nothing is sent: the call would be over before the answer.
            raise Failed(NO_TIME, "the call is nearly over; not sent to Hermes")
        if call.session is None:
            # Dots out: Hermes refuses a session id with ".." in it.
            call.session = "voice-%s-%s" % (time.strftime("%Y%m%d"),
                                            call.run.replace(".", "-")[:40])
        payload = json.dumps({"stream": False, "messages": [
            {"role": "system", "content": VOICE_NOTE},
            {"role": "user", "content": turn.message}]}).encode()
        # Until Hermes says how it ended, the same words asked again go
        # under the same key, so that they are not done twice. The keys
        # are in this process only: after a restart of the bridge a
        # question still running in Hermes is a new one if asked again.
        # A message with no words in it is never "the same words".
        words = tuple(bare_words(turn.message))
        new_here = bool(words) and words not in call.unsettled
        if words:
            call.unsettled.setdefault(words, (turn.key, turn.message, turn.started))
        # Whether Hermes may have taken the question. If every attempt was
        # turned away before that (nothing listening, too busy), nothing is
        # running and there is nothing for the same words to rejoin.
        maybe_taken = False
        down_since = busy_since = None      # one clock for "not there", one for "too busy"
        key_reread = queued = False

        def settled():
            call.unsettled.pop(words, None)

        def given_up(say, reason):
            if new_here and not maybe_taken:
                settled()
            if queued:      # Hermes has it and will run it: say that, not "ask again"
                return Failed(QUEUED, reason + ", after admission_queued")
            return Failed(say, reason)

        while True:
            left = deadline - time.time()
            if left < 1:
                maybe_taken = maybe_taken or queued
                raise given_up(TIMED_OUT, "the deadline passed")
            began = time.time()
            try:
                status, data, whole = self.request(
                    "POST", "/v1/chat/completions", left, body=payload, headers={
                        "Authorization": "Bearer " + self.key,
                        "Content-Type": "application/json",
                        "X-Hermes-Session-Id": call.session,
                        "Idempotency-Key": turn.key})
                if not whole and len(data) <= MAX_REPLY:
                    raise ConnectionError("the reply was cut off")
            except TimeoutError:
                # Held open to the deadline: Hermes has it and is at work.
                raise Failed(TIMED_OUT, "the deadline passed") from None
            except (OSError, http.client.HTTPException) as exc:
                now = time.time()
                if not isinstance(exc, ConnectionRefusedError):
                    maybe_taken = True      # it was sent, or may have been
                if now - began > 2 * RETRY_EVERY:
                    down_since = None       # it held for a while: a new outage
                down_since = down_since or now
                busy_since = None
                if now - down_since >= DOWN_WINDOW:
                    raise given_up(HERMES_DOWN, type(exc).__name__) from None
                time.sleep(max(0, min(RETRY_EVERY, deadline - now)))
                continue
            code = self.error_code(data)
            if status == 200:
                # Hermes has said how the turn ended, whichever way.
                settled()
                if not whole:
                    raise Failed(TOO_LARGE, "the reply is over the size the bridge reads")
                # Every answer is read with room for the prefix, which may
                # be put on later: an answer nobody collected is marked
                # when it is handed over, and cutting it then would cut
                # off its closing notices.
                say = self.read_answer(data, MAX_SAY - len(FIRST_ASKED))
                replayed = bool(turn.first_asked) and time.time() - turn.first_asked > FRESH_FOR
                return FIRST_ASKED + say if replayed else say
            if status == 401:
                fresh = read_hermes_key(self.env_path)
                if fresh and fresh != self.key and not key_reread:
                    self.key, key_reread = fresh, True
                    continue
                settled()
                raise Failed(KEY_REFUSED, "401")
            if status == 503 and code == "admission_queued":
                # Hermes is restarting and has saved the question: it runs
                # once, when Hermes is back, and this key finds it again.
                queued = maybe_taken = True
                down_since = busy_since = None
                time.sleep(max(0, min(QUEUED_RETRY, deadline - time.time())))
                continue
            if status == 503:
                # Draining, or its store is away: it may have the question.
                now = time.time()
                maybe_taken = True
                if now - began > 2 * RETRY_EVERY:
                    down_since = None
                down_since = down_since or now
                busy_since = None
                if now - down_since >= DOWN_WINDOW:
                    raise given_up(HERMES_DOWN, f"503 {code}")
                time.sleep(max(0, min(RETRY_EVERY, deadline - now)))
                continue
            if status == 429 or (status == 409 and code == "queue_full"):
                now = time.time()
                busy_since = busy_since or now
                down_since = None
                if now - busy_since >= BUSY_WINDOW:
                    raise given_up(HERMES_BUSY, f"{status} {code}")
                time.sleep(max(0, min(RETRY_EVERY, deadline - now)))
                continue
            if status == 409:
                # unknown_execution, not_found, permission_denied,
                # admission_conflict: nothing more will get through on
                # this session.
                settled()
                call.stuck = True
                raise Failed(STUCK, f"409 {code}")
            if status < 500 or (status == 502 and code == "agent_incomplete"):
                # Refused, or it ran and failed: Hermes has said so, and
                # the same words asked again are a new question.
                settled()
                raise Failed(TURN_FAILED, f"{status} {code}")
            # Any other 5xx can come after the question was taken: the key
            # is kept, so the same words find that turn again.
            maybe_taken = True
            raise given_up(TURN_FAILED, f"{status} {code}")

    def title_session(self, call):
        """Give CALL's session its title and, when the call is a test,
        archive it. Returns what the log should say of it: statuses, no
        words. Three requests at most, each given TITLE_TIMEOUT: the
        title, the title with the call id after it if Hermes says the
        first is taken, and for a test the archiving alone if it says
        that of both."""
        test = bool(TEST_RUN_RE.match(call.run))
        title = title_of(call)
        changes = [{"title": title}, {"title": f"{title} ({call.run})"}]
        if test:
            changes = [dict(change, archived=True) for change in changes] + [{"archived": True}]
        failed = "not titled or archived: " if test else "not titled: "
        path = "/api/sessions/" + urllib.parse.quote(call.session, safe="")
        for tries, change in enumerate(changes, start=1):
            try:
                status, data, _ = self.request(
                    "PATCH", path, TITLE_TIMEOUT, body=json.dumps(change).encode(), headers={
                        "Authorization": "Bearer " + self.key,
                        "Content-Type": "application/json"})
            except (OSError, http.client.HTTPException) as exc:
                return failed + type(exc).__name__
            code = self.error_code(data)
            # Hermes says this of a title it will not take; it changes
            # nothing else in a request it refuses that way.
            if status != 400 or code != "invalid_title":
                break
        if status != 200:
            return failed + f"{status} {code}".rstrip()
        how = ("titled", "titled with the call id, the title alone being taken",
               "not titled (400 invalid_title)")[tries - 1]
        return how + (", archived as a test" if test else "")


class Bridge:
    def __init__(self, token, answer, log_text, fresh_for=None, title_session=None):
        """ANSWER(turn, call) returns what to say, or raises Failed.
        LOG_TEXT: whether words go into the log. FRESH_FOR: how long
        what nobody collected is given as it is to the same question
        asked again. After that an answer gets FIRST_ASKED before it,
        for which ANSWER leaves room, and a failure is not given: the
        question is asked again. (None: as it is, for as long as it is
        remembered.) TITLE_SESSION(call), if there is one, is run once
        after a call's first answer and returns what to log about it."""
        self.token = ("Bearer " + token).encode()
        self.answer = answer
        self.log_text = log_text
        self.fresh_for = fresh_for
        self.title_session = title_session
        self.turns = {}
        self.calls = {}
        self.lock = threading.Lock()
        self.refused = 0
        self.refusal_logged = 0.0
        self.refusal_timer = None

    def log(self, line):
        try:
            print(time.strftime("%Y-%m-%d %H:%M:%S"), line, flush=True)
        except (OSError, ValueError):
            pass  # a log line that cannot be written must not lose a turn

    def shown(self, text):
        return repr(text[:200]) if self.log_text else f"{len(text)} chars"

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

    def in_flight(self):
        """How many questions are with Hermes (or the stub) right now."""
        with self.lock:
            return sum(1 for turn in self.turns.values() if not turn.done.is_set())

    def _work(self, run, turn, call):
        try:
            turn.say = self.answer(turn, call)
            turn.state = "answered"
            why = ""
        except Failed as failed:
            turn.say, turn.state, why = failed.say, "failed", f": {failed.reason}"
        except Exception as exc:  # the caller must hear something either way
            turn.say, turn.state, why = NO_ANSWER, "failed", f": {type(exc).__name__}"
        with self.lock:
            turn.finished = time.time()
            alone = turn.waiters == 0
        turn.done.set()
        where = f" (session {call.session})" if call.session else ""
        # With nobody waiting, this line is the record that there was an
        # answer: the call may be over, and nothing else will say so.
        self.log(f"run={run} {turn.state} after {turn.finished - turn.started:.0f}s{why}, "
                 f"say {self.shown(turn.say)}" + (", nobody waiting" if alone else "") + where)
        # The answer is out of this thread's hands, so what follows keeps
        # nobody waiting. Once a call, whatever comes of it.
        if self.title_session is None or turn.state != "answered":
            return
        with self.lock:
            first, call.titled = not call.titled, True
        if not first:
            return
        try:
            outcome = self.title_session(call)
        except Exception as exc:
            outcome = f"not titled: {type(exc).__name__}"
        self.log(f"run={run} session {call.session} {outcome}")

    def _prune(self, now):
        for key in [k for k, t in self.turns.items()
                    if t.finished and now - t.finished > KEEP]:
            if not self.turns[key].delivered:
                self.log(f"run={key} an answer was never collected; forgotten")
            del self.turns[key]
        for key in [k for k, c in self.calls.items()
                    if now - c.last_used > KEEP and k not in self.turns]:
            del self.calls[key]

    def _is_echo(self, call, message, now):
        """Whether MESSAGE is the bridge's own voice coming back: the last
        thing read out, while it is being read and a little after, or one
        of the fixed sentences. Asked a second time in the same words it
        is not: an echo does not repeat itself, a caller does."""
        reading = len(call.said) / SAY_RATE + ECHO_AFTER
        heard_itself = (call.said and now - call.said_at <= reading
                        and is_echo(message, call.said)) \
            or any(is_echo(message, sentence) for sentence in FIXED_SAYS)
        if not heard_itself:
            return False
        if call.echo_refused and same_question(call.echo_refused, message) \
                and now - call.echo_refused_at <= reading + 60:
            call.echo_refused = None
            return False
        return True

    def ask(self, run, message):
        """(turn, None) to wait on a turn for this question, or (None,
        reply) when the question is not passed on: the call is busy with a
        different one, or the "question" is the bridge's own voice coming
        back. A turn returned counts the asker as waiting for it."""
        now = time.time()
        with self.lock:
            self._prune(now)
            call = self.calls.setdefault(run, Call(run))
            call.last_used = now
            turn = self.turns.get(run)
            if turn is not None and not turn.done.is_set():
                if same_question(turn.message, message):
                    self.log(f"run={run} the same question again: waiting on the first")
                    turn.waiters += 1
                    return turn, None
                if any(is_echo(message, sentence) for sentence in FIXED_SAYS):
                    # A filler coming back while Hermes works: nothing to
                    # say about it. Still "busy" and not "echo", so that
                    # the answer to the question in flight is collected.
                    self.log(f"run={run} the bridge's own voice came back while a "
                             f"question is running: not passed on")
                    return None, {"state": "busy", "say": ""}
                self.log(f"run={run} a different question while one is running: "
                         f"not passed on")
                return None, BUSY
            if self._is_echo(call, message, now):
                # Said once; a second echo straight after gets silence, or
                # the sentence itself would keep coming back.
                again = call.echo_refused is not None and now - call.echo_refused_at <= 30
                call.echo_refused, call.echo_refused_at = message, now
                # Silence the second time breaks the loop, at a price: with
                # nothing said after a tool call, Dograh ends the call if
                # the caller says nothing for 35 seconds.
                self.log(f"run={run} the bridge's own voice came back as a question "
                         f"({self.shown(message)}): not passed on"
                         + (", and answered with silence this time" if again else ""))
                return None, {"state": "echo", "say": "" if again else HEARD_MYSELF}
            if turn is not None and not turn.delivered \
                    and same_question(turn.message, message):
                stale = self.fresh_for is not None and now - turn.finished > self.fresh_for
                if stale and turn.state != "answered":
                    # An old failure says nothing about now, and asking
                    # again does nothing twice: where Hermes may still
                    # have the question, its key was kept and is used
                    # again below.
                    self.log(f"run={run} the same question again: it failed "
                             f"{now - turn.finished:.0f}s ago and is asked anew")
                else:
                    # The answer that was never collected is given, and
                    # said to be from the first asking if it has been
                    # lying there a while. Asking anew at this point would
                    # do an instruction a second time; asked once more
                    # after this, it is new.
                    if stale and not turn.say.startswith(FIRST_ASKED):
                        turn.say = FIRST_ASKED + turn.say
                        self.log(f"run={run} the same question again: its answer has waited "
                                 f"{now - turn.finished:.0f}s and is given as the earlier one")
                    else:
                        self.log(f"run={run} the same question again: its answer was waiting")
                    turn.waiters += 1
                    return turn, None
            elif turn is not None and not turn.delivered:
                self.log(f"run={run} an answer was never collected; dropped")
            turn = self.turns[run] = Turn(message)
            turn.waiters = 1
            words = tuple(bare_words(message))
            earlier = call.unsettled.get(words) if words else None
            if earlier:
                # Asked before and never settled: the same key and the same
                # words, so that Hermes joins that turn and does not run a
                # second one.
                turn.key, turn.message, turn.first_asked = earlier
                self.log(f"run={run} asked before and not settled: same key again")
            try:
                threading.Thread(target=self._work, args=(run, turn, call),
                                 daemon=True).start()
            except RuntimeError:
                # No worker, so nothing would ever finish this turn.
                turn.state, turn.say = "failed", NO_ANSWER
                turn.finished = time.time()
                turn.done.set()
        self.log(f"run={run} turn: {self.shown(message)}")
        return turn, None

    def waiting(self, run):
        """The turn /result should wait on: one that is running, or one
        whose answer has not been handed over yet. Counts the asker as
        waiting for it."""
        with self.lock:
            self._prune(time.time())
            turn = self.turns.get(run)
            if turn is None or turn.delivered:
                return None
            turn.waiters += 1
            return turn

    def reply(self, run, path, turn):
        """(body, turn-or-None): what to send, and the turn that was
        marked as handed over in giving it (to be un-marked if the send
        fails). The state sent is logged: at the long-poll limit it is the
        only record of which way it went."""
        what = path.lstrip("/")
        if turn is None:
            self.log(f"run={run} {what} -> failed: nothing waiting")
            return {"state": "failed", "say": NOTHING_WAITING}, None
        turn.done.wait(LONG_POLL)
        with self.lock:
            turn.waiters -= 1
            done = turn.done.is_set()
            if done:
                # Handed over here, under the lock, so that a request
                # arriving while this one is being sent finds nothing
                # waiting. What is read out is kept for a while, to know
                # it again if it comes back through the microphone.
                turn.delivered = True
                call = self.calls.get(run)
                if call is not None:
                    call.said, call.said_at = turn.say, time.time()
        if done:
            self.log(f"run={run} {what} -> {turn.state}")
            return {"state": turn.state, "say": turn.say}, turn
        self.log(f"run={run} {what} -> pending after {time.time() - turn.started:.0f}s")
        return {"state": "pending", "say": STILL_WORKING}, None

    def sent(self, turn):
        """The answer reached a request, so it is handed over, whatever
        not_sent() made of it for another request a moment before."""
        with self.lock:
            turn.handed += 1
            turn.delivered = True

    def not_sent(self, run, turn):
        """The answer could not be sent to this request. If it reached no
        other either, it is still waiting."""
        with self.lock:
            if turn.handed == 0:
                turn.delivered = False
        self.log(f"run={run} the answer could not be sent: the asker had gone")


BUSY = {"state": "busy",
        "say": "I did not pass that on, because Hermes has not finished your last question."}
UNREACHABLE = "Hermes could not be reached."
# Every sentence the bridge itself has read out, whatever Hermes said:
# any of them coming back as a "question" is the microphone.
FIXED_SAYS = (HERMES_DOWN, KEY_REFUSED, TURN_FAILED, TIMED_OUT, HERMES_BUSY, STUCK, STOPPED,
              NOTHING, NOT_FOR_THE_EAR, TOO_LARGE, QUEUED, NO_TIME, NO_ANSWER,
              NOTHING_WAITING, STILL_WORKING, HEARD_MYSELF, TOO_LONG, NO_CALL_ID,
              NO_QUESTION, GREETING, BUSY["say"], UNREACHABLE)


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
                self.send(200, {"ok": True, "mode": mode, "in_flight": bridge.in_flight()})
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
                self.failed(413, TOO_LONG)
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
                self.failed(400, NO_CALL_ID)
                return
            if self.path == "/result":
                bridge.log(f"run={run} result")
                turn = bridge.waiting(run)
            else:
                message = body.get("message")
                if not isinstance(message, str) or not message.strip():
                    self.failed(400, NO_QUESTION, run=run)
                    return
                turn, at_once = bridge.ask(run, message.strip()[:MAX_MESSAGE])
                if turn is None:
                    bridge.log(f"run={run} turn -> {at_once['state']}")
                    self.send(200, at_once)
                    return
            reply, handed_over = bridge.reply(run, self.path, turn)
            try:
                self.send(200, reply)
            except OSError:
                if handed_over is not None:
                    bridge.not_sent(run, handed_over)
                raise
            if handed_over is not None:
                bridge.sent(handed_over)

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


def network_ranges(name, patience=20):
    """The address ranges of the Docker network NAME, as Docker reports them."""
    out = subprocess.run(
        ["docker", "network", "inspect", name, "--format",
         "{{range .IPAM.Config}}{{.Subnet}} {{end}}"],
        capture_output=True, text=True, timeout=patience, check=True).stdout
    ranges = [ipaddress.ip_network(cidr) for cidr in out.split()]
    if not ranges:
        raise ValueError(f"Docker network {name} has no address range")
    return ranges


class Server(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 64

    def __init__(self, address, handler, bridge, allow, network=None):
        super().__init__(address, handler)
        self.bridge = bridge
        self.allow = allow
        self.network = network        # the Docker network ALLOW was read from
        self.network_read = time.time()
        self.slots = threading.BoundedSemaphore(MAX_CLIENTS)

    def allowed(self, address):
        try:
            peer = ipaddress.ip_address(address)
        except ValueError:
            return False
        return any(peer in network for network in self.allow) or is_this_host(address)

    def verify_request(self, request, client_address):
        address = client_address[0]
        if self.allowed(address):
            return True
        # The network can have been made again with another range since
        # the bridge started. Looked at again, at most twice a minute.
        if self.network and time.time() - self.network_read >= 30:
            self.network_read = time.time()
            try:
                # Briefly: this is the loop that accepts connections.
                self.allow = network_ranges(self.network, patience=3)
            except (OSError, ValueError, subprocess.SubprocessError):
                pass
            if self.allowed(address):
                return True
        self.bridge.log_refusal(f"connection from {address}, not this host and not "
                                + (f"on {self.network}" if self.network else "in --allow"))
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


def misconfigured(message):
    """Stop with the status that tells systemd a restart would not help."""
    print(message, file=sys.stderr)
    sys.exit(EX_CONFIG)


def bridge_token():
    """The bridge's own token, or stop: it is needed in every serving mode."""
    try:
        mode = SECRETS.stat().st_mode
    except OSError:
        misconfigured(f"no {SECRETS}; run with --init-secrets first")
    if mode & 0o077:
        misconfigured(f"{SECRETS} can be read by other users; chmod 600 it first")
    token = read_secret("BRIDGE_TOKEN")
    if len(token) < MIN_TOKEN:
        misconfigured(f"no BRIDGE_TOKEN of at least {MIN_TOKEN} characters in {SECRETS}; "
                      f"run with --init-secrets first")
    return token


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--init-secrets", action="store_true",
                        help="create the secrets file with a fresh BRIDGE_TOKEN and exit")
    parser.add_argument("--live", action="store_true", help="ask Hermes")
    parser.add_argument("--stub", action="store_true",
                        help="answer from a timer, not from Hermes")
    parser.add_argument("--check-config", action="store_true",
                        help="exit 0 if the bridge could start (with --live: in live "
                             "mode), else 78 with the reason; prints nothing secret")
    parser.add_argument("--check-hermes", action="store_true",
                        help="say whether Hermes is up and takes the key, and exit")
    parser.add_argument("--hermes", default=HERMES_URL, metavar="URL",
                        help=f"Hermes' API server (default {HERMES_URL})")
    parser.add_argument("--hermes-env", type=Path, default=HERMES_ENV, metavar="PATH",
                        help="the file whose API_SERVER_KEY line is the key to Hermes")
    parser.add_argument("--log-text", action="store_true",
                        help="live mode: log the first 200 characters of each "
                             "question and answer")
    parser.add_argument("--bind", default=BIND)
    parser.add_argument("--port", type=int, default=PORT)
    parser.add_argument("--allow", action="append", metavar="CIDR",
                        help=f"take connections from this range as well as from "
                             f"this host; repeatable. Default: {', '.join(ALLOW)}")
    parser.add_argument("--allow-network", metavar="NAME",
                        help="take connections from the Docker network NAME, and from "
                             "this host, and from nowhere else")
    args = parser.parse_args()

    if args.init_secrets:
        return init_secrets()
    if args.live and args.stub:
        parser.error("--live and --stub are two different bridges")
    if args.allow and args.allow_network:
        parser.error("--allow and --allow-network are two ways to say the same thing")

    hermes = None
    if args.live or args.check_hermes:
        try:
            hermes = Hermes(args.hermes, args.hermes_env)
        except ValueError as exc:
            misconfigured(str(exc))
        if not hermes.key:
            misconfigured(f"no API_SERVER_KEY line of at least {MIN_HERMES_KEY} "
                          f"characters in {args.hermes_env}: that is the key to Hermes")
    if args.check_hermes:
        ok, text = hermes.check(patience=45)
        print(text)
        return 0 if ok else 1
    try:
        allow = [ipaddress.ip_network(cidr) for cidr in args.allow or ALLOW]
    except ValueError as exc:
        misconfigured(f"--allow: {exc}")
    if args.check_config:
        bridge_token()
        return 0
    if not (args.live or args.stub):
        parser.error("say which bridge to run: --live or --stub")

    token = bridge_token()
    if args.allow_network:
        # Docker may not be up yet at boot: a plain failure, so that the
        # unit is started again.
        try:
            allow = network_ranges(args.allow_network)
        except (OSError, ValueError, subprocess.SubprocessError) as exc:
            sys.exit(f"--allow-network {args.allow_network}: {type(exc).__name__}")

    # A caller's words may go into the log; none of them may stop a line
    # from being written.
    sys.stdout.reconfigure(errors="backslashreplace")
    if args.live:
        bridge = Bridge(token, hermes.answer, log_text=args.log_text, fresh_for=FRESH_FOR,
                        title_session=hermes.title_session)
        mode = "live"
    else:
        bridge = Bridge(token, lambda turn, call: stub_answer(turn.message), log_text=True)
        mode = "stub"
    server = Server((args.bind, args.port), handler_for(bridge, mode), bridge, allow,
                    args.allow_network)
    bridge.log(f"{mode} bridge listening on {args.bind}:{args.port}, taking connections "
               f"from this host and {', '.join(str(n) for n in allow)}")
    if args.live:
        bridge.log(hermes.check()[1])
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
