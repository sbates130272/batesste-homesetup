"""Shorten the title Hermes' title model gives a session, a little.

Hermes names a session in two steps: at once, a placeholder cut from the
opening message (title_source `derived`), and then, from one call to the
title model, a title of 3 to 7 words (`llm`). This plugin acts on the
second and on nothing else. A model title of at most MAX_WORDS words and
MAX_CHARS characters is left exactly as Hermes wrote it. A longer one is
cut at a word boundary and written with `hermes sessions rename`; a
number is added only when another session already holds the cut title.

It never touches the placeholder, a title somebody typed (`user`) or a
session that is not a conversation (EXCLUDED_SOURCES).

Hermes has no hook for "a title was stored". post_auxiliary_call fires
when the title model has answered, with the id of the session whose turn
asked, a moment before Hermes stores the title. So the plugin then reads
the session's row for up to WAIT_SECONDS. If no model title shows up in
that time (Hermes turned the answer down: it read as a reply, or as a
greeting with no topic yet) the session keeps what it has, and the next
try Hermes makes, on the second or third message, fires the hook again.

A rename is stored as `user`, the only kind a rename can write, so the
store cannot tell this plugin's titles from the owner's. The ids it
renamed are kept in <home>/session-title-clamp.json.
"""

import json
import os
import re
import sqlite3
import subprocess
import threading
import time
from pathlib import Path

MAX_WORDS = 5
MAX_CHARS = 40
# A cut title that ends on one of these reads as a sentence that stops
# halfway.
SMALL_WORDS = frozenset("a an the and or of for in on at by to from with".split())
PUNCTUATION = " ,;:.!?-\u2013\u2014/\\&+([{"
# Not conversations. Hermes names cron, subagent and kanban sessions
# without the title model and gives a one-shot no title at all; the
# voice line (api_server) is named by its bridge.
EXCLUDED_SOURCES = frozenset(
    {"cron", "subagent", "api_server", "webhook", "kanban", "acp", "oneshot", "tool"}
)
# How long to look for the title after the title model has answered.
# Storing it is the next thing Hermes does once the hook returns; half a
# minute is room for a store that is busy.
WAIT_SECONDS = 30
POLL_SECONDS = 0.5
RENAME_TRIES = 4
RENAME_TIMEOUT = 120
# Hermes' own mark for a title another session holds: "<title> #2".
NUMBER_RE = re.compile(r"^(.*?) #(\d+)$")


def hermes_home() -> Path:
    """The home of the agent profile this call is running for.

    Each profile has its own state.db, config.yaml and logs -- the default
    agent under ~/.hermes, the others under ~/.hermes/profiles/<name> -- and
    one gateway process serves all of them, so the home is not a constant.
    Hermes keeps it in a context-local that a new thread does not inherit:
    read it in the hook and hand it to the worker.
    """
    try:
        from hermes_constants import get_hermes_home
        return Path(get_hermes_home())
    except Exception:
        return Path(os.environ.get("HERMES_HOME") or Path.home() / ".hermes")


def profile_args(home: Path) -> list:
    """What `hermes` needs to act on this home: `-p <name>` for a named
    profile, `-p default` for the default agent. Always explicit: a bare
    `hermes` follows whatever profile was last made sticky with
    `hermes profile use`, and would look for the session in that one."""
    return ["-p", home.name if home.parent.name == "profiles" else "default"]


def _log(home: Path, message: str):
    try:
        with open(home / "logs" / "session-title-clamp-debug.log", "a") as f:
            f.write(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] {message}\n")
    except Exception:
        pass


# Sessions this plugin renamed, per home. Only added to on success: a
# session that got no model title in time, or whose rename failed, is
# looked at again at Hermes' next try.
_clamped = {}
# (home, session id) pairs a thread is working on now.
in_flight = set()


def _clamped_file(home: Path) -> Path:
    return home / "session-title-clamp.json"


def clamped_sessions(home: Path) -> set:
    key = str(home)
    if key not in _clamped:
        try:
            _clamped[key] = set(json.loads(_clamped_file(home).read_text()))
        except Exception:
            _clamped[key] = set()
    return _clamped[key]


def _save_clamped(home: Path):
    try:
        _clamped_file(home).write_text(json.dumps(sorted(clamped_sessions(home))[-500:]))
    except Exception:
        pass


def fits(title: str) -> bool:
    """A title to leave alone. Hermes' own " #N" is not counted as a word."""
    numbered = NUMBER_RE.match(title)
    words = (numbered.group(1) if numbered else title).split()
    return len(title) <= MAX_CHARS and len(words) <= MAX_WORDS


def shorten(title: str, limit: int = MAX_CHARS):
    """The first words of title: at most MAX_WORDS of them and limit
    characters, not ending on a small word or on punctuation. None when
    fewer than two words would be left: "Fix" says less than the long
    title it was cut from, so that one is left as Hermes wrote it."""
    words = title.split()[:MAX_WORDS]
    while len(words) > 1:
        last = words[-1].strip(PUNCTUATION)
        if len(" ".join(words)) <= limit and last and last.lower() not in SMALL_WORDS:
            break
        words.pop()
    # No dash at the start: `hermes sessions rename` reads a title that
    # begins with one (the model answered with a bullet) as an option.
    short = " ".join(words).rstrip(PUNCTUATION).lstrip("- ")
    return short if len(short.split()) > 1 else None


def _query(home: Path, sql: str, args: tuple) -> list:
    conn = sqlite3.connect(f"file:{home / 'state.db'}?mode=ro", uri=True)
    try:
        return conn.execute(sql, args).fetchall()
    finally:
        conn.close()


def next_number(home: Path, title: str) -> int:
    """The number for one more session of this title, counted the way
    Hermes counts: one past the highest " #N" in use, the bare title
    being #1."""
    like = title.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
    rows = _query(home, "SELECT title FROM sessions WHERE title LIKE ? ESCAPE '\\'",
                  (f"{like} #%",))
    used = [int(m.group(2)) for m in (NUMBER_RE.match(r[0]) for r in rows)
            if m and m.group(1) == title]
    return max([1, *used]) + 1


def rename(home: Path, session_id: str, title: str) -> str:
    """Run `hermes sessions rename`: "ok", "taken" when another session
    holds the title (titles are unique in a store), or "failed"."""
    done = subprocess.run(
        ["hermes", *profile_args(home), "sessions", "rename", session_id, title],
        check=False, capture_output=True, text=True, timeout=RENAME_TIMEOUT,
    )
    if done.returncode == 0:
        return "ok"
    said = f"{done.stdout}{done.stderr}"
    return "taken" if "already in use" in said else "failed"


def shorten_when_titled(session_id: str, home: Path = None):
    """Wait for Hermes to store the model's title, then shorten a long one."""
    home = home or hermes_home()
    try:
        title = None
        for _ in range(int(WAIT_SECONDS / POLL_SECONDS)):
            rows = _query(home, "SELECT title, title_source, source FROM sessions WHERE id = ?",
                          (session_id,))
            if rows:
                found, title_source, source = rows[0]
                if source in EXCLUDED_SOURCES:
                    return
                if found and title_source == "llm":
                    title = found
                    break
                # Titled and neither the placeholder nor the model's: typed
                # by somebody. Hermes ranks a title with no source that way
                # too.
                if found and title_source != "derived":
                    return
            time.sleep(POLL_SECONDS)
        if not title:
            _log(home, f"{session_id}: no model title within {WAIT_SECONDS}s of the "
                       f"title call, left as it is")
            return
        if fits(title):
            return
        candidate = short = shorten(title)
        for _ in range(RENAME_TRIES):
            if not candidate:
                break
            outcome = rename(home, session_id, candidate)
            if outcome == "ok":
                clamped_sessions(home).add(session_id)
                _save_clamped(home)
                _log(home, f"{session_id}: title of {len(title)} characters cut to "
                           f"{len(candidate)}")
                return
            if outcome != "taken":
                break
            # Another session holds it: add a number. Where the number
            # would run past the limit, a shorter cut is tried first, and
            # gets a number only if that one is taken too.
            mark = f" #{next_number(home, short)}"
            if len(short) + len(mark) <= MAX_CHARS:
                candidate = short + mark
            else:
                candidate = short = shorten(short, MAX_CHARS - len(mark))
        _log(home, f"{session_id}: title of {len(title)} characters not shortened, "
                   f"left as Hermes wrote it")
    except Exception as e:
        # A worker thread has nobody to raise to; say why and stop.
        _log(home, f"Exception while shortening {session_id}: {e}")
    finally:
        in_flight.discard((str(home), session_id))


# Homes whose "no session id" line is already in the log.
_unnamed_logged = set()


def on_title_call(aux_task=None, session_id=None, error=None, **kwargs):
    """post_auxiliary_call: a side-call to a model has returned. Only the
    title model's answer matters here, and only one that came back."""
    if aux_task != "title_generation" or error:
        return
    # Read here, not in the thread: see hermes_home().
    home = hermes_home()
    if not session_id:
        # A title call made outside a turn (`hermes sessions
        # retitle-skills`) carries no session. Said once, because a
        # Hermes that stopped sending the id would make this plugin do
        # nothing at all.
        if str(home) not in _unnamed_logged:
            _unnamed_logged.add(str(home))
            _log(home, "a title call came back without a session id, nothing to look at")
        return
    key = (str(home), session_id)
    if session_id in clamped_sessions(home) or key in in_flight:
        return
    in_flight.add(key)
    threading.Thread(
        target=shorten_when_titled, args=(session_id, home), daemon=True
    ).start()


def register(ctx):
    """Register the hook with Hermes."""
    ctx.register_hook("post_auxiliary_call", on_title_call)
