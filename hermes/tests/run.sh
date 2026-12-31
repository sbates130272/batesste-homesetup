#!/usr/bin/env bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Offline tests for the deploy scripts, run by CI and by hand. Everything
# happens in a scratch directory against the fixtures beside this file;
# nothing here reads ~/.hermes or the dotfiles, and no credential is real.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HERMES="$(dirname "$HERE")"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
FAILED=0

ok()   { echo "ok    $*"; }
fail() { echo "FAIL  $*"; FAILED=1; }
expect() {  # expect <description> <pattern> <file>
    if grep -qE -- "$2" "$3"; then ok "$1"; else fail "$1"; sed 's/^/        /' "$3"; fi
}

echo "== apply-model-config.py"
cp "$HERE/config.fixture.yaml" "$T/config.yaml"
apply() { "$HERMES/apply-model-config.py" --config "$T/config.yaml" --profiles "$T/profiles" "$@"; }

apply --dry-run > "$T/dry.out"
expect "dry run shows a diff"                '^\+\+\+ config.yaml \(merged\)' "$T/dry.out"
cmp -s "$HERE/config.fixture.yaml" "$T/config.yaml" \
    && ok "dry run wrote nothing" || fail "dry run wrote nothing"
if grep -q 'fixture-secret-do-not-print' "$T/dry.out"; then
    fail "diff redacts inline credentials"
else
    ok "diff redacts inline credentials"
fi

cp "$T/config.yaml" "$T/before-apply.yaml"
apply > "$T/apply.out"
backup="$(find "$T/backups/config" -name 'config.yaml.deploy.*' 2>/dev/null | sort | tail -n 1)"
if [ -n "$backup" ] && cmp -s "$backup" "$T/before-apply.yaml" \
        && [ "$(stat -c %a "$backup")" = 600 ] && [ "$(stat -c %a "$T/config.yaml")" = 600 ]; then
    ok "the backup is the file as it was, and both are private"
else
    fail "the backup is the file as it was, and both are private"
fi
if [ -e "$T/backups/config/.config.yaml.pending" ] || [ -e "$T/config.yaml.tmp" ]; then
    fail "no work file is left behind"
else
    ok "no work file is left behind"
fi
apply > "$T/again.out"
expect "second apply is a no-op"             'already matches the overlays' "$T/again.out"

python3 - "$T/config.yaml" <<'PY' > "$T/assert.out" 2>&1 || true
import sys, yaml
c = yaml.safe_load(open(sys.argv[1]))
checks = {
    "model routed to the named provider": c["model"].get("provider") == "snoc-strix"
        and "base_url" not in c["model"] and "api_key" not in c["model"],
    "fallback chain restored": [
        (e.get("provider"), e.get("model"))
        for e in (c.get("fallback_providers") or [])
    ] == [
        ("snoc-strix", "qwen3.5-4b-FLM"),
        ("amd-laptop", "Qwen4-35B-A3B-UD-Q4_K_XL-Loom"),
        ("snoc-gaming", "MiniCPM5-15B-A2.5B-GGUF-Q4_K_M"),
    ],
    "stale mcp server removed": "stale-npx" not in c["mcp_servers"] and "github" in c["mcp_servers"],
    "legacy custom_providers removed": "custom_providers" not in c,
    "dead keys removed": "hooks[0]" not in c["skills"] and "whatsapp" not in c["display"]
        and "request_timeout_seconds" not in c["providers"]["snoc-strix"],
    "installer keys untouched": c["display"]["skin"] == "daylight" and c["timezone"] == "America/Edmonton",
    "kanban dispatcher switched back on, its other keys kept": c["kanban"]["dispatch_in_gateway"] is True
        and c["kanban"]["failure_limit"] == 2 and c["kanban"]["default_assignee"] == "default",
    "plugins appended, defaults kept": c["plugins"]["enabled"][:2] == ["google", "qqbot"]
        and "hermes-talk" in c["plugins"]["enabled"],
    "webapp asserted": c["webapp"]["port"] == 9119 and c["webapp"]["host"] == "127.0.0.1",
    "bridge port asserted": c["platforms"]["whatsapp"]["extra"]["bridge_port"] == 3020,
    "dashboard credentials untouched": c["dashboard"]["basic_auth"]["password_hash"] == "fixture-secret-do-not-print",
}
for name, passed in checks.items():
    print(("ok    " if passed else "FAIL  ") + name)
PY
cat "$T/assert.out"
grep -q '^FAIL\|Traceback' "$T/assert.out" && FAILED=1
[ -s "$T/assert.out" ] || fail "config assertions ran"

backups=$(find "$T/backups/config" -name 'config.yaml.deploy.*' | wc -l)
[ "$backups" -eq 1 ] && ok "one backup for one change" || fail "one backup for one change (found $backups)"
[ -z "$(find "$T" -maxdepth 1 -name 'config.yaml.bak*')" ] \
    && ok "no backup beside the config" || fail "no backup beside the config"

# sessions.yaml: delete-by-age goes off and stays off, and the apply
# writes no other sessions key. auto_archive is the one the dashboard's
# "Archive after" control writes; an apply that carried it would undo
# that control on every deploy.
python3 - "$T/config.yaml" "$HERE/config.fixture.yaml" "$HERMES/sessions.yaml" "$T/pruning.yaml" \
    <<'PY' > "$T/sessions.out" 2>&1 || true
import sys, yaml
after, before, declared = (yaml.safe_load(open(p)) for p in sys.argv[1:4])
rest = lambda c: {k: v for k, v in c["sessions"].items() if k != "auto_prune"}
checks = {
    "sessions.yaml declares auto_prune false and no other key":
        declared == {"sessions": {"auto_prune": False}},
    "delete-by-age, on in the fixture, is switched off":
        before["sessions"]["auto_prune"] is True and after["sessions"]["auto_prune"] is False,
    "the other sessions keys are left as they were": bool(rest(before)) and rest(after) == rest(before),
    "auto_archive is not written": "auto_archive" not in after["sessions"],
}
for name, passed in checks.items():
    print(("ok    " if passed else "FAIL  ") + name)
# The applied config with the key flipped back, for the dry run below.
after["sessions"]["auto_prune"] = True
yaml.safe_dump(after, open(sys.argv[4], "w"), sort_keys=False)
PY
cat "$T/sessions.out"
grep -q '^FAIL\|Traceback' "$T/sessions.out" && FAILED=1
[ -s "$T/sessions.out" ] || fail "sessions assertions ran"
"$HERMES/apply-model-config.py" --config "$T/pruning.yaml" --profiles "$T/profiles" --dry-run \
    > "$T/pruning.out" 2>&1 || true
changed="$(grep -E '^[-+] ' "$T/pruning.out" | tr -s ' ' | sort | tr '\n' '|' || true)"
if [ "$changed" = "+ auto_prune: false|- auto_prune: true|" ]; then
    ok "switched back on, a dry run shows that one key going back and no other line"
else
    fail "switched back on, a dry run shows that one key going back and no other line"
    sed 's/^/        /' "$T/pruning.out"
fi

# A live config caught empty (Hermes mid-rewrite, a crash) or broken must
# be left exactly as found: merging into nothing would write back a file
# holding this repo's keys and none of Hermes' own.
: > "$T/empty.yaml"
if "$HERMES/apply-model-config.py" --config "$T/empty.yaml" --profiles "$T/profiles" \
        > "$T/empty.out" 2>&1; then
    fail "an empty live config is refused"
else
    ok "an empty live config is refused"
fi
[ -s "$T/empty.yaml" ] && fail "an empty live config is left alone" || ok "an empty live config is left alone"
printf 'model:\n  default: x\n bad-indent: y\n' > "$T/broken.yaml"
cp "$T/broken.yaml" "$T/broken.orig"
if "$HERMES/apply-model-config.py" --config "$T/broken.yaml" --profiles "$T/profiles" \
        > "$T/broken.out" 2>&1; then
    fail "an unparseable live config is refused"
else
    ok "an unparseable live config is refused"
fi
cmp -s "$T/broken.yaml" "$T/broken.orig" \
    && ok "an unparseable live config is left alone" || fail "an unparseable live config is left alone"

# The same key twice is what a block appended twice by a bad edit looks
# like. PyYAML would keep the second copy and the apply would write the
# file back without the first; Hermes calls such a file corrupt.
printf 'model:\n  default: x\nplugins:\n  enabled: [kept]\nplugins:\n  enabled: []\n' > "$T/dup.yaml"
cp "$T/dup.yaml" "$T/dup.orig"
if "$HERMES/apply-model-config.py" --config "$T/dup.yaml" --profiles "$T/profiles" \
        > "$T/dup.out" 2>&1; then
    fail "a live config with a duplicate key is refused"
else
    ok "a live config with a duplicate key is refused"
fi
cmp -s "$T/dup.yaml" "$T/dup.orig" \
    && ok "a live config with a duplicate key is left alone" || fail "a live config with a duplicate key is left alone"

# plugins.enabled emptied to nothing is the state plugins.yaml exists to
# repair, whether the list is empty or the key holds no value at all.
for shape in 'plugins:\n  enabled:\n' 'plugins:\n'; do
    # shellcheck disable=SC2059  # the shapes are format strings on purpose
    printf "model:\n  default: x\n${shape}" > "$T/null.yaml"
    if "$HERMES/apply-model-config.py" --config "$T/null.yaml" --profiles "$T/profiles" \
            > "$T/null.out" 2>&1 \
            && python3 -c "
import sys, yaml
sys.exit(0 if 'hermes-talk' in yaml.safe_load(open(sys.argv[1]))['plugins']['enabled'] else 1)" "$T/null.yaml"; then
        ok "plugins are restored into an emptied section"
    else
        fail "plugins are restored into an emptied section"; sed 's/^/        /' "$T/null.out" | tail -5
    fi
done

# Any other shape there is one Hermes refuses to read and the apply cannot
# merge into: it says so in one line and writes nothing.
for shape in 'plugins: abc\n' 'plugins:\n  enabled: {a: 1}\n' 'plugins:\n  enabled: [a, {b: 1}]\n'; do
    # shellcheck disable=SC2059  # the shapes are format strings on purpose
    printf "model:\n  default: x\n${shape}" > "$T/shape.yaml"
    cp "$T/shape.yaml" "$T/shape.orig"
    if "$HERMES/apply-model-config.py" --config "$T/shape.yaml" --profiles "$T/profiles" \
            > "$T/shape.out" 2>&1 || grep -q Traceback "$T/shape.out"; then
        fail "a plugins section of the wrong shape is refused in one line"
        sed 's/^/        /' "$T/shape.out" | tail -5
    elif cmp -s "$T/shape.yaml" "$T/shape.orig" && grep -q 'nothing written' "$T/shape.out"; then
        ok "a plugins section of the wrong shape is refused in one line"
    else
        fail "a plugins section of the wrong shape is refused in one line"
    fi
done

echo "== session-title-clamp"
# The plugin against scratch agent homes, each with a state.db of its
# own. Nothing calls a model. `hermes sessions rename` is a stand-in that
# keeps Hermes' two rules: a rename is stored as a user title, and a
# title another session holds is refused. HOME is the scratch directory
# so nothing under ~/.hermes is read or written.
HOME="$T" python3 -B - "$HERMES/plugins/session-title-clamp/main.py" <<'PY' > "$T/clamp.out" 2>&1 || true
import contextvars, importlib.util, json, os, pathlib, sqlite3, sys, types
spec = importlib.util.spec_from_file_location("clamp", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

def report(checks):
    for name, passed in checks.items():
        print(("ok    " if passed else "FAIL  ") + name)

# The cut, on its own.
LONG = "Review the repository code and explain the deploy"
MODEL_TITLES = [
    LONG,
    "Debug the gateway restart loop after the update",
    "Check gateway, bridge, relay, and the voice line",
    "Summarize quarterly results, risks & next steps",
    "Reconcile household budget spreadsheets quarterly",
    "Default models on lemonade server nodes",
]
FITS = ["Postgres connection pool exhaustion", "Fix login button on mobile",
        "Fix login button on mobile #2", "Friendly greeting"]
NAMED_SMALL = ["to", "the", "and", "of", "for", "in", "a", "with"]

def whole_words(short, title):
    """short is the first words of title, the last one whole."""
    got, was = short.split(), title.split()
    return (got[:-1] == was[:len(got) - 1] and was[len(got) - 1].startswith(got[-1])
            and not was[len(got) - 1][len(got[-1]):].strip(m.PUNCTUATION))

cuts = {t: m.shorten(t) for t in MODEL_TITLES}
dangling = {w: m.shorten(f"Alpha beta gamma delta {w} epsilon zeta") for w in NAMED_SMALL}
report({
    "the limits are 5 words and 40 characters": (m.MAX_WORDS, m.MAX_CHARS) == (5, 40),
    "a title within both limits is one to leave alone": all(m.fits(t) for t in FITS),
    "one over either limit is not": not any(m.fits(t) for t in MODEL_TITLES),
    "a long title is cut to whole words from its start":
        all(c and whole_words(c, t) for t, c in cuts.items()),
    "the cut is within both limits":
        all(c and len(c) <= 40 and len(c.split()) <= 5 for c in cuts.values()),
    "the cut keeps Hermes' own words and capitals, with spaces":
        cuts[LONG] == "Review the repository code",
    "no small word is left dangling at the end":
        all(c == "Alpha beta gamma delta" for c in dangling.values())
        and m.shorten("Alpha beta gamma of the delta epsilon") == "Alpha beta gamma",
    "no punctuation is left at the end":
        cuts[MODEL_TITLES[2]] == "Check gateway, bridge, relay"
        and cuts[MODEL_TITLES[3]] == "Summarize quarterly results, risks",
    "a title that starts with a dash is cut to one that does not":
        m.shorten("- Plan weekly meal prep for the whole month") == "Plan weekly meal prep",
    "a title with no clean cut is not cut at all":
        m.shorten("Fix /home/someone/projects/app/config/settings.yaml parse error") is None
        and m.shorten("x" * 60) is None
        and m.shorten("- Fix /home/someone/projects/app/config/settings.yaml parse error") is None,
})

# Every agent has its own home, and Hermes says which one a call is for.
# The hook has to ask, and act on that home, not on ~/.hermes. Hermes
# keeps the home in a context-local, and so does this stand-in: a thread
# started with threading.Thread begins in a fresh context and sees the
# default agent's home, exactly as it would in the gateway. A hook that
# asked for the home from inside its worker would get the wrong one.
root = pathlib.Path(os.environ["HOME"]) / "fleet"
coder = root / "profiles" / "coder"
bound = contextvars.ContextVar("hermes_home", default=root)
fake = types.ModuleType("hermes_constants")
fake.get_hermes_home = lambda: bound.get()
sys.modules["hermes_constants"] = fake

PLACEHOLDER = "Can you take a look at why the deploy keeps…"
EXCLUDED = ["cron", "subagent", "api_server", "webhook", "kanban", "acp", "oneshot", "tool"]

def make_home(home, rows):
    (home / "logs").mkdir(parents=True)
    db = sqlite3.connect(home / "state.db")
    db.execute("create table sessions (id text primary key, source text not null,"
               " title text, title_source text)")
    db.execute("create unique index idx_sessions_title_unique on sessions(title)"
               " where title is not null")
    db.executemany("insert into sessions values (?, ?, ?, ?)", rows)
    db.commit(); db.close()

make_home(coder, [
    ("fits", "local", FITS[0], "llm"),
    ("long", "local", LONG, "llm"),
    ("slow", "local", PLACEHOLDER, "derived"),
    ("stuck", "local", "hi there…", "derived"),
    ("untitled", "local", None, None),
    ("typed", "local", "A name the owner typed in by hand for this chat", "user"),
    ("unsourced", "local", "A title from before Hermes recorded where one came from", None),
    ("holder", "local", "Debug the gateway restart loop", "llm"),
    ("clash", "local", MODEL_TITLES[1], "llm"),
    ("clash-again", "local", "Debug the gateway restart loop and the stale socket", "llm"),
    ("tight-holder", "local", "Reconcile household budget spreadsheets", "user"),
    ("tight", "local", MODEL_TITLES[4], "llm"),
    ("no-cut", "local", "Fix /home/someone/projects/app/config/settings.yaml parse error", "llm"),
    ("broken", "local", "Investigate the store that refuses every rename today", "llm"),
    ("numbered", "local", "Set up Home Assistant heating schedule automation #2", "llm"),
] + [(f"x-{s}", s, f"Summarize every open task on the board for the {s} run", "llm")
     for s in EXCLUDED])
make_home(root, [("long", "local", MODEL_TITLES[5], "llm")])

def row(home, sid):
    db = sqlite3.connect(home / "state.db")
    try:
        return db.execute("select title, title_source from sessions where id = ?", (sid,)).fetchone()
    finally:
        db.close()

def store(home, sid, title, source):
    db = sqlite3.connect(home / "state.db")
    db.execute("update sessions set title = ?, title_source = ? where id = ?", (title, source, sid))
    db.commit(); db.close()

def log_lines(home):
    log = home / "logs" / "session-title-clamp-debug.log"
    return log.read_text().splitlines() if log.exists() else []

def record(home):
    path = home / "session-title-clamp.json"
    return json.loads(path.read_text()) if path.exists() else []

ran = []
def fake_hermes(cmd, **kw):
    """hermes -p <agent> sessions rename <id> <title>, with Hermes' rules."""
    ran.append(cmd)
    done = lambda code, said: types.SimpleNamespace(returncode=code, stdout=said, stderr="")
    home = root if cmd[2] == "default" else root / "profiles" / cmd[2]
    sid, title = cmd[5], cmd[6]
    if sid == "broken":
        return done(1, "Error: database is locked\n")
    db = sqlite3.connect(home / "state.db")
    try:
        held = db.execute("select id from sessions where title = ? and id != ?", (title, sid)).fetchone()
        if held:
            return done(1, f"Error: Title '{title}' is already in use by session {held[0]}\n")
        db.execute("update sessions set title = ?, title_source = 'user' where id = ?", (title, sid))
        db.commit()
        return done(0, f"Session '{sid}' renamed to: {title}\n")
    finally:
        db.close()
m.subprocess.run = fake_hermes

# Sleeping is where the plugin waits for Hermes. Here it costs nothing,
# is counted, and can stand in for Hermes storing a title meanwhile.
sleeps, while_asleep = [], {}
def fake_sleep(seconds):
    sleeps.append(seconds)
    act = while_asleep.pop(len(sleeps), None)
    if act:
        act()
m.time.sleep = fake_sleep

threads = []
real_thread = m.threading.Thread
m.threading.Thread = lambda **kw: (threads.append(real_thread(**kw)), threads[-1])[1]

def fire(home, session_id, aux_task="title_generation", error=None):
    """The title model has answered for this session: Hermes' hook, in
    that agent's context. Returns how many workers it started."""
    del sleeps[:]
    before = len(threads)
    ctx = contextvars.copy_context()
    ctx.run(bound.set, home)
    ctx.run(m.on_title_call, aux_task=aux_task, session_id=session_id, error=error,
            platform="gateway", provider="snoc-strix", model="x", turn_id="t")
    for t in threads[before:]:
        t.join(20)
    return len(threads) - before

def untouched(home, sid, fired=1):
    """Firing for this session renames nothing and writes nothing."""
    was, commands, lines, kept = row(home, sid), len(ran), len(log_lines(home)), record(home)
    started = fire(home, sid)
    return (started == fired and row(home, sid) == was and len(ran) == commands
            and len(log_lines(home)) == lines and record(home) == kept)

hooks = []
m.register(types.SimpleNamespace(register_hook=lambda name, fn: hooks.append((name, fn))))
polls = int(m.WAIT_SECONDS / m.POLL_SECONDS)

checks = {}
checks["a model title that fits is left exactly as Hermes wrote it, with no rename"] = (
    untouched(coder, "fits") and row(coder, "fits") == (FITS[0], "llm"))

fire(coder, "long")
checks["a long model title is renamed to its cut, in that agent's own store"] = (
    ran == [["hermes", "-p", "coder", "sessions", "rename", "long", "Review the repository code"]]
    and row(coder, "long") == ("Review the repository code", "user"))
checks["the session is recorded as renamed, in that agent's home"] = (
    record(coder) == ["long"] and len(log_lines(coder)) == 1)
checks["a second firing for a session it renamed does nothing"] = untouched(coder, "long", fired=0)
m.in_flight.add((str(coder), "fits"))
checks["nor does one for a session a worker is still looking at"] = untouched(coder, "fits", fired=0)
m.in_flight.clear()
(coder / "session-title-clamp.json").unlink(missing_ok=True)
m._clamped.clear()
checks["nor does one after the record is lost: the title is a user title now, and fits"] = (
    untouched(coder, "long"))

store(coder, "long", "What the owner calls this chat", "user")
checks["a firing after a hand rename does nothing"] = untouched(coder, "long")
checks["a prompt rebuild cannot reach the plugin: it hooks the title call and nothing else"] = (
    hooks == [("post_auxiliary_call", m.on_title_call)] and not hasattr(m, "on_session_start"))
checks["a title typed by hand is never touched"] = untouched(coder, "typed")
checks["nor a title with no source, which Hermes treats as typed"] = untouched(coder, "unsourced")

# Hermes stores the model's title while the plugin is on its third wait.
seen = {}
def hermes_stores_title():
    seen["commands"], seen["title"] = len(ran), row(coder, "slow")
    store(coder, "slow", "Find out why the deploy keeps restarting the gateway", "llm")
while_asleep[3] = hermes_stores_title
commands = len(ran)
fire(coder, "slow")
checks["the placeholder is not touched while the model's title is waited for"] = (
    seen == {"commands": commands, "title": (PLACEHOLDER, "derived")} and len(sleeps) == 3)
checks["and the model's title is what gets cut when it arrives"] = (
    row(coder, "slow") == ("Find out why the deploy", "user"))

for sid in ("stuck", "untitled"):
    was, commands, lines = row(coder, sid), len(ran), len(log_lines(coder))
    fire(coder, sid)
    checks[f"the wait runs out on a session left {'untitled' if sid == 'untitled' else 'with its placeholder'}:"
           " nothing written, one log line"] = (
        row(coder, sid) == was and len(ran) == commands and sid not in record(coder)
        and len(sleeps) == polls and len(log_lines(coder)) == lines + 1
        and f"within {m.WAIT_SECONDS}s" in log_lines(coder)[-1] and not m.in_flight)
checks["the wait is half a minute of half-second looks"] = (
    (m.WAIT_SECONDS, m.POLL_SECONDS, polls) == (30, 0.5, 60))

for s in EXCLUDED:
    checks[f"a session whose source is {s} is never touched"] = (
        untouched(coder, f"x-{s}") and not sleeps)
checks["every source that is not a conversation is on the list"] = (
    m.EXCLUDED_SOURCES == set(EXCLUDED))

commands = len(ran)
fire(coder, "clash")
checks["a cut another session holds gets one number, and stays within the limit"] = (
    [c[6] for c in ran[commands:]] == ["Debug the gateway restart loop",
                                       "Debug the gateway restart loop #2"]
    and row(coder, "clash") == ("Debug the gateway restart loop #2", "user")
    and row(coder, "holder") == ("Debug the gateway restart loop", "llm"))
fire(coder, "clash-again")
checks["the number is one past the highest in use"] = (
    row(coder, "clash-again") == ("Debug the gateway restart loop #3", "user"))
commands = len(ran)
fire(coder, "tight")
checks["where a number would not fit, a shorter cut is tried before a number"] = (
    [c[6] for c in ran[commands:]] == ["Reconcile household budget spreadsheets",
                                       "Reconcile household budget"]
    and row(coder, "tight") == ("Reconcile household budget", "user"))
checks["every title the plugin wrote is within both limits"] = all(
    len(c[6]) <= 40 and len(m.NUMBER_RE.sub(r"\1", c[6]).split()) <= 5 for c in ran)

for sid, which in (("no-cut", "with no clean cut"), ("broken", "whose rename fails")):
    was, commands, lines = row(coder, sid), len(ran), len(log_lines(coder))
    fire(coder, sid)
    checks[f"a title {which} is left as Hermes wrote it, with one log line"] = (
        row(coder, sid) == was and sid not in record(coder)
        and len(ran) == commands + (sid == "broken") and len(log_lines(coder)) == lines + 1)
fire(coder, "numbered")
checks["a number Hermes added is dropped with the words past the cut"] = (
    row(coder, "numbered") == ("Set up Home Assistant heating", "user"))

# The same session id in two agents: one that Coder has on its record
# is still the default agent's to look at.
m.clamped_sessions(coder).add("long")
kept = record(coder)
fire(root, "long")
checks["the default agent's session is renamed with -p default, in its own store"] = (
    ran[-1][:6] == ["hermes", "-p", "default", "sessions", "rename", "long"]
    and row(root, "long") == ("Default models on lemonade server", "user")
    and row(coder, "long") == ("What the owner calls this chat", "user"))
checks["each agent keeps its own record"] = record(root) == ["long"] and record(coder) == kept

commands, lines = len(ran), len(log_lines(coder))
started = [fire(coder, "fits", aux_task="compression"),
           fire(coder, "typed", error="TimeoutError: the title model did not answer"),
           fire(coder, None), fire(coder, "")]
checks["another side-call, a failed title call and one with no session start nothing"] = (
    started == [0, 0, 0, 0] and len(ran) == commands)
checks["a title call with no session is said once in the log"] = (
    len(log_lines(coder)) == lines + 1 and "without a session id" in log_lines(coder)[-1])
checks["nothing is left in flight"] = not m.in_flight
report(checks)
PY
cat "$T/clamp.out"
grep -q '^FAIL\|Traceback' "$T/clamp.out" && FAILED=1
[ -s "$T/clamp.out" ] || fail "title shortening assertions ran"

echo "== check-plugins.py"
# A scratch Hermes home with a default agent and one profile, a
# models.yaml that declares that profile, and a small manifest: `core` for
# the default agent, `everywhere` (source: local) for every agent, `known`
# ignored.
P="$T/plugins-home"
M="$T/plugins-manifest"
mkdir -p "$P/plugins/core" "$P/plugins/everywhere" "$P/profiles/bot/plugins/everywhere" \
         "$M/plugins/everywhere"
cat > "$M/plugins.yaml" <<'EOF'
plugins:
  core:
    catalog: hermes-core
    tier: official
    reviewed: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    state: enabled
  everywhere:
    source: local
    state: enabled
    profiles: all
  known:
    catalog: known
    state: ignored
EOF
echo 'name: core' > "$P/plugins/core/plugin.yaml"
for d in "$M/plugins/everywhere" "$P/plugins/everywhere" "$P/profiles/bot/plugins/everywhere"; do
    echo 'name: everywhere' > "$d/plugin.yaml"; echo 'pass' > "$d/main.py"
done
echo '{"core": {"catalog": {"name": "hermes-core", "sha": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}}' \
    > "$P/plugins/.install-metadata.json"
printf 'plugins:\n  enabled: [core, everywhere, known]\n  disabled: []\n' > "$P/config.yaml"
printf 'plugins:\n  enabled: [everywhere, known]\n' > "$P/profiles/bot/config.yaml"
printf 'profile_overrides:\n  bot: {}\n' > "$M/models.yaml"
plugcheck() { "$HERMES/check-plugins.py" --home "$P" --manifest "$M/plugins.yaml" \
    --models "$M/models.yaml" "$@"; }

plugcheck > "$T/pc-ok.out" 2>&1 && ok "a healthy home passes" || { fail "a healthy home passes"; sed 's/^/        /' "$T/pc-ok.out"; }
expect "every agent is checked"              'bot: 1 of 1 needed plugins' "$T/pc-ok.out"
expect "the ok line names what it counted"   '\[ ok \] default: 2 of 2 needed plugins installed and enabled: core, everywhere' "$T/pc-ok.out"
if grep -q 'known' "$T/pc-ok.out"; then fail "an ignored plugin is never reported"; else ok "an ignored plugin is never reported"; fi

# The 2026-12-20 failure: plugins.enabled emptied, the files intact.
printf 'plugins:\n  enabled: []\n' > "$P/config.yaml"
plugcheck > "$T/pc-lost.out" 2>&1 && fail "an emptied plugins.enabled fails" || ok "an emptied plugins.enabled fails"
expect "the lost plugin is named"            'default: core is not in plugins.enabled' "$T/pc-lost.out"
expect "another agent is unaffected"         '\[ ok \] bot:' "$T/pc-lost.out"

# Disabled wins over enabled, so a name in both lists is off.
printf 'plugins:\n  enabled: [core, everywhere]\n  disabled: [core]\n' > "$P/config.yaml"
plugcheck > "$T/pc-dis.out" 2>&1 && fail "a plugin in plugins.disabled fails" || ok "a plugin in plugins.disabled fails"
expect "the remedy is the enable command, by name" 'hermes -p default plugins enable core' "$T/pc-dis.out"
if grep -q 'a Hermes update switched it off' "$T/pc-dis.out"; then
    fail "an update is not blamed when there is no record of one"
else
    ok "an update is not blamed when there is no record of one"
fi
printf 'plugins:\n  enabled: [core, everywhere]\n  disabled: core\n' > "$P/config.yaml"
plugcheck > "$T/pc-disstr.out" 2>&1 && fail "a plugins.disabled that is not a list fails" || ok "a plugins.disabled that is not a list fails"
expect "and is named"                        'default: plugins.disabled is not a list of names' "$T/pc-disstr.out"
printf 'plugins:\n  enabled: [everywhere]\n  disabled: [everywhere]\n' > "$P/profiles/bot/config.yaml"
plugcheck > "$T/pc-botdis.out" 2>&1 || true
expect "a profile's remedy names the profile" 'hermes -p bot plugins enable everywhere' "$T/pc-botdis.out"
printf 'plugins:\n  enabled: [everywhere, known]\n' > "$P/profiles/bot/config.yaml"

# A profile that lost the plugin's files: the remedy names the profile.
printf 'plugins:\n  enabled: [core, everywhere, extra]\n  "enabled[3]": everywhere\n' > "$P/config.yaml"
mv "$P/profiles/bot/plugins/everywhere" "$T/everywhere.gone"
plugcheck > "$T/pc-miss.out" 2>&1 && fail "a missing plugin directory fails" || ok "a missing plugin directory fails"
expect "the profile is named"                'bot: everywhere is not installed' "$T/pc-miss.out"
expect "an undeclared plugin is reported"    'WARN.*default: extra is enabled but not in plugins.yaml' "$T/pc-miss.out"
expect "a stray key is reported"             "WARN.*stray key 'enabled\[3\]'" "$T/pc-miss.out"
mv "$T/everywhere.gone" "$P/profiles/bot/plugins/everywhere"

# Things that are worth saying but are not failures.
printf 'plugins:\n  enabled: [core, everywhere]\n' > "$P/config.yaml"
echo '{"core": {"catalog": {"name": "hermes-core", "sha": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}}' \
    > "$P/plugins/.install-metadata.json"
echo 'changed on the box' > "$P/plugins/everywhere/main.py"
plugcheck > "$T/pc-note.out" 2>&1 && ok "a moved revision and a local edit do not fail" || fail "a moved revision and a local edit do not fail"
expect "the moved revision is noted"         'note.*core is at bbbbbbbb; this repo last reviewed aaaaaaaa' "$T/pc-note.out"
expect "the local edit is reported"          'WARN.*everywhere differs from the copy in this repo' "$T/pc-note.out"

# What Hermes itself reports outranks the files.
echo '[{"name": "core", "status": "disabled", "removed": null}, {"name": "everywhere", "status": "enabled", "removed": null}]' > "$T/list.json"
plugcheck --list-json "$T/list.json" > "$T/pc-list.out" 2>&1 && fail "a plugin Hermes reports disabled fails" || ok "a plugin Hermes reports disabled fails"
expect "what Hermes reported is quoted"      'Hermes itself reports core as disabled' "$T/pc-list.out"

# A config Hermes would call corrupt is not read past.
printf 'plugins:\n  enabled: [core]\nplugins:\n  enabled: []\n' > "$P/config.yaml"
plugcheck > "$T/pc-dup.out" 2>&1 && fail "a config with a duplicate key fails" || ok "a config with a duplicate key fails"
expect "the duplicate key is named"          "duplicate key 'plugins'" "$T/pc-dup.out"

# A YAML merge key is not a duplicate key, and neither is a key that
# overrides a merged one, wherever the mapping is used again. Two merge
# keys in one mapping are a duplicate, as Hermes has it.
printf 'base: &base\n  a: 1\nother:\n  <<: *base\n  a: 2\nplugins:\n  enabled: [core, everywhere]\n' > "$P/config.yaml"
plugcheck > "$T/pc-merge.out" 2>&1 && ok "a config with a YAML merge key is read" \
    || { fail "a config with a YAML merge key is read"; sed 's/^/        /' "$T/pc-merge.out"; }
printf 'base: &a {k: 1}\nx:\n  inner: &b {<<: *a, k: 2}\ny: {<<: *b}\nplugins:\n  enabled: [core, everywhere]\n' > "$P/config.yaml"
plugcheck > "$T/pc-merge2.out" 2>&1 && ok "an overridden merged key used twice is not a duplicate" \
    || { fail "an overridden merged key used twice is not a duplicate"; sed 's/^/        /' "$T/pc-merge2.out"; }
printf 'o: {=: 1, y: 2}\nplugins:\n  enabled: [core, everywhere]\n' > "$P/config.yaml"
plugcheck > "$T/pc-value.out" 2>&1 && ok "a config with a YAML value key is read" \
    || { fail "a config with a YAML value key is read"; sed 's/^/        /' "$T/pc-value.out"; }
printf 'base: &a {k: 1}\nx:\n  <<: *a\n  <<: *a\nplugins:\n  enabled: [core, everywhere]\n' > "$P/config.yaml"
plugcheck > "$T/pc-merge3.out" 2>&1 && fail "two merge keys in one mapping are a duplicate" \
    || expect "two merge keys in one mapping are a duplicate" "duplicate key" "$T/pc-merge3.out"
# A plain `=` key and a quoted "=" are the same key.
printf 'o: {=: 1, "=": 2}\nplugins:\n  enabled: [core, everywhere]\n' > "$P/config.yaml"
plugcheck > "$T/pc-value2.out" 2>&1 && fail "a value key and a quoted equals sign are a duplicate" \
    || expect "a value key and a quoted equals sign are a duplicate" "duplicate key" "$T/pc-value2.out"

plugcheck --local-targets > "$T/pc-targets.out"
[ "$(wc -l < "$T/pc-targets.out")" -eq 2 ] && ok "local plugins are targeted at every agent that needs them" \
    || { fail "local plugins are targeted at every agent that needs them"; sed 's/^/        /' "$T/pc-targets.out"; }

# Which directories are agents: the default one and the profiles
# models.yaml declares. Anything else under profiles/ is reported once,
# and is neither checked nor copied into.
printf 'plugins:\n  enabled: [core, everywhere]\n' > "$P/config.yaml"
mkdir -p "$P/profiles/stray" "$P/profiles/ghost"
printf 'plugins:\n  enabled: []\n' > "$P/profiles/stray/config.yaml"
printf 'profile_overrides:\n  _default: &route {model: m}\n  default: {}\n  bot: *route\n  ghost: {}\n  absent: {}\n' > "$M/models.yaml"
plugcheck > "$T/pc-agents.out" 2>&1 && ok "an undeclared profile does not fail the check" \
    || { fail "an undeclared profile does not fail the check"; sed 's/^/        /' "$T/pc-agents.out"; }
expect "an undeclared profile is reported"   'WARN.*stray: not declared in models.yaml' "$T/pc-agents.out"
expect "a declared profile with no config is reported" 'WARN.*ghost: .*has no config.yaml' "$T/pc-agents.out"
expect "a declared profile that is not provisioned is noted" 'note.*absent: declared in models.yaml but not provisioned' "$T/pc-agents.out"
mkdir -p "$P/profiles/default"
printf 'plugins:\n  enabled: []\n' > "$P/profiles/default/config.yaml"
plugcheck > "$T/pc-default.out" 2>&1 || true
expect "a profiles/default directory is not mistaken for the default agent" \
    'WARN.*profiles/default: Hermes never reads this directory' "$T/pc-default.out"
mv "$P/profiles/default" "$T/default.gone"
printf 'profile_overrides:\n  bot: {}\n  Bot: {}\n' > "$M/models.yaml"
plugcheck > "$T/pc-badid.out" 2>&1 && fail "a profile name that is not a profile id is refused" \
    || expect "a profile name that is not a profile id is refused" "'Bot' is not a profile id" "$T/pc-badid.out"
printf 'model:\n  default: x\n' > "$T/badid.yaml"
printf 'profile_overrides:\n  ../escape: {model: m}\n' > "$T/badid-models.yaml"
if "$HERMES/apply-model-config.py" --config "$T/badid.yaml" --profiles "$T/profiles" \
        --models "$T/badid-models.yaml" > "$T/badid.out" 2>&1 || grep -q Traceback "$T/badid.out"; then
    fail "the apply refuses the same names before it writes"; sed 's/^/        /' "$T/badid.out" | tail -3
else
    expect "the apply refuses the same names before it writes" "is not a profile id.*nothing written" "$T/badid.out"
fi
printf 'profile_overrides:\n  _default: &route {model: m}\n  default: {}\n  bot: *route\n  ghost: {}\n  absent: {}\n' > "$M/models.yaml"
[ "$(plugcheck --agents | tr '\n' ' ')" = "default bot " ] \
    && ok "the agents are the default one and each declared, provisioned profile" \
    || fail "the agents are the default one and each declared, provisioned profile"
if plugcheck --local-targets | grep -q 'stray\|ghost'; then
    fail "an undeclared profile is not copied into"
else
    ok "an undeclared profile is not copied into"
fi
mv "$P/profiles/stray" "$P/profiles/ghost" "$T/"
printf 'profile_overrides:\n  bot: {}\n' > "$M/models.yaml"

# A plugin enabled on an agent that plugins.yaml gives to other agents
# only: nothing would bring it back there.
printf 'plugins:\n  enabled: [everywhere, core]\n' > "$P/profiles/bot/config.yaml"
plugcheck > "$T/pc-scope.out" 2>&1 || true
expect "a plugin declared for other agents only is reported" \
    'WARN.*bot: core is enabled here but plugins.yaml gives it to other agents only' "$T/pc-scope.out"
printf 'plugins:\n  enabled: [everywhere, known]\n' > "$P/profiles/bot/config.yaml"

# A manifest that would quietly give a plugin to nobody is refused.
mkdir -p "$T/bad/plugins/everywhere"
cp "$M/plugins/everywhere/plugin.yaml" "$T/bad/plugins/everywhere/"
badcheck() { "$HERMES/check-plugins.py" --home "$P" --manifest "$T/bad/plugins.yaml" \
    --models "$M/models.yaml"; }
refused() {  # refused <description> <pattern> <one more line for the entry>
    printf 'plugins:\n  everywhere:\n    source: local\n    state: enabled\n    %s\n' "$3" \
        > "$T/bad/plugins.yaml"
    if badcheck > "$T/bad.out" 2>&1 || grep -q Traceback "$T/bad.out"; then
        fail "$1"; sed 's/^/        /' "$T/bad.out"
    else
        expect "$1" "$2" "$T/bad.out"
    fi
}
refused "profiles: [all] is refused"            "everywhere: profiles must be absent, 'all' or a list" 'profiles: [all]'
refused "an empty profiles list is refused"     "everywhere: profiles must be absent, 'all' or a list" 'profiles: []'
refused "a capitalised profile name is refused" "everywhere: profiles must be absent, 'all' or a list" 'profiles: [Bot]'
refused "an unknown key is refused"             'everywhere: unknown key profile' 'profile: all'
refused "a revision that is not a string is refused" 'everywhere: reviewed must be a string' 'reviewed: 1234567'
printf 'plugins:\n  everywhere:\n    source: local\n    state: enabled\n    profiles: [default, nobody]\n' \
    > "$T/bad/plugins.yaml"
badcheck > "$T/bad.out" 2>&1 || true
expect "a profile models.yaml does not declare is reported" \
    'WARN.*gives everywhere to profile nobody, which models.yaml does not declare' "$T/bad.out"

# Shapes Hermes rejects are one clear failure, not a traceback, and do
# not hide the agents after it.
printf 'plugins:\n  enabled: [core, {name: everywhere}]\n' > "$P/config.yaml"
plugcheck > "$T/pc-shape.out" 2>&1 && fail "a mapping inside plugins.enabled fails" || ok "a mapping inside plugins.enabled fails"
expect "the bad list is named"               'default: plugins.enabled is not a list of names' "$T/pc-shape.out"
printf '\377\376' > "$P/config.yaml"
plugcheck > "$T/pc-bytes.out" 2>&1 && fail "a config that is not text fails" || ok "a config that is not text fails"
expect "it is reported as a failure"         '\[FAIL\] default: .*cannot be read or has a duplicate key' "$T/pc-bytes.out"
expect "the agent after it is still checked" '\[ ok \] bot:' "$T/pc-bytes.out"
if grep -q Traceback "$T/pc-shape.out" "$T/pc-bytes.out"; then
    fail "neither prints a traceback"
else
    ok "neither prints a traceback"
fi

# plugins.disabled_by_update is Hermes' record of an eviction, not a
# switch: only plugins.disabled turns a plugin off.
printf 'plugins:\n  enabled: [core, everywhere]\n  disabled_by_update: {core: {enabled: true}}\n' > "$P/config.yaml"
plugcheck > "$T/pc-rec.out" 2>&1 && ok "a leftover update record alone does not fail" \
    || { fail "a leftover update record alone does not fail"; sed 's/^/        /' "$T/pc-rec.out"; }
printf 'plugins:\n  enabled: [core, everywhere]\n  disabled: [core]\n  disabled_by_update: {core: {enabled: true}}\n' > "$P/config.yaml"
plugcheck > "$T/pc-evict.out" 2>&1 && fail "a plugin an update switched off fails" || ok "a plugin an update switched off fails"
expect "the update is given as the reason"   'core is in plugins.disabled.*a Hermes update switched it off' "$T/pc-evict.out"

# More of what Hermes itself reports.
printf 'plugins:\n  enabled: [core, everywhere]\n' > "$P/config.yaml"
echo '[{"name": "core", "status": "enabled", "removed": {"reason": "recalled"}}, {"name": "everywhere", "status": "enabled", "removed": null}]' > "$T/list.json"
plugcheck --list-json "default=$T/list.json" > "$T/pc-recall.out" 2>&1 && fail "a plugin recalled from the catalog fails" || ok "a plugin recalled from the catalog fails"
expect "the recall is named"                 'Hermes reports core as recalled from the catalog' "$T/pc-recall.out"
if grep -q 'everywhere as recalled' "$T/pc-recall.out"; then
    fail "a row whose removed is null is not a recall"
else
    ok "a row whose removed is null is not a recall"
fi
echo '{"error": "not a listing"}' > "$T/list.json"
plugcheck --list-json "$T/list.json" > "$T/pc-nolist.out" 2>&1 && ok "a listing that is not a list does not fail" \
    || { fail "a listing that is not a list does not fail"; sed 's/^/        /' "$T/pc-nolist.out"; }
expect "and is reported as unreadable"       'WARN.*default: Hermes. own plugin listing could not be read' "$T/pc-nolist.out"
echo '[]' > "$T/list.json"
plugcheck --list-json "nobody=$T/list.json" > "$T/pc-who.out" 2>&1 || true
expect "a listing for no agent is reported"  'WARN.*nobody: a plugin listing was given' "$T/pc-who.out"
# Each agent is held to its own listing, which is how deploy.sh calls it.
echo '[{"name": "core", "status": "enabled", "removed": null}, {"name": "everywhere", "status": "enabled", "removed": null}]' > "$T/list.json"
echo '[{"name": "everywhere", "status": "disabled", "removed": null}]' > "$T/list-bot.json"
plugcheck --list-json "default=$T/list.json" --list-json "bot=$T/list-bot.json" > "$T/pc-botlist.out" 2>&1 \
    && fail "a profile is checked against its own listing" || ok "a profile is checked against its own listing"
expect "the profile's listing is the one quoted" 'bot: Hermes itself reports everywhere as disabled' "$T/pc-botlist.out"
expect "and the default agent passes on its own" '\[ ok \] default:' "$T/pc-botlist.out"
# A path with "=" in it and no profile id before it is a file, not a profile.
mkdir -p "$T/A=b"
cp "$T/list.json" "$T/A=b/list.json"
plugcheck --list-json "$T/A=b/list.json" > "$T/pc-eqpath.out" 2>&1 \
    && ok "a listing path holding an equals sign is read as the default agent's" \
    || { fail "a listing path holding an equals sign is read as the default agent's"; sed 's/^/        /' "$T/pc-eqpath.out"; }
if grep -q 'could not be read\|listing was given' "$T/pc-eqpath.out"; then
    fail "and is not mistaken for a profile"
else
    ok "and is not mistaken for a profile"
fi

# What counts as installed, and the remedy when a directory is in the way.
mv "$P/plugins/core/plugin.yaml" "$P/plugins/core/plugin.json"
plugcheck > "$T/pc-json.out" 2>&1 && ok "a plugin with only a plugin.json is installed" \
    || { fail "a plugin with only a plugin.json is installed"; sed 's/^/        /' "$T/pc-json.out"; }
mv "$P/plugins/core/plugin.json" "$P/plugins/core/plugin.yml"
plugcheck > "$T/pc-yml.out" 2>&1 && ok "a plugin with only a plugin.yml is installed" \
    || { fail "a plugin with only a plugin.yml is installed"; sed 's/^/        /' "$T/pc-yml.out"; }
mv "$P/plugins/core/plugin.yml" "$T/core.manifest"
plugcheck > "$T/pc-force.out" 2>&1 && fail "a plugin directory with no manifest fails" || ok "a plugin directory with no manifest fails"
expect "the remedy forces the install over it" 'plugins install hermes-core --force --enable' "$T/pc-force.out"
mv "$P/plugins/core" "$T/core.dir"
plugcheck > "$T/pc-nodir.out" 2>&1 || true
if grep -q 'plugins install hermes-core --enable' "$T/pc-nodir.out"; then
    ok "with no directory in the way the install is not forced"
else
    fail "with no directory in the way the install is not forced"; sed 's/^/        /' "$T/pc-nodir.out"
fi
ln -s "$T/nowhere" "$P/plugins/core"
plugcheck > "$T/pc-link.out" 2>&1 || true
expect "a link in the way has to be deleted first" 'core is not installed: .* is a link -- delete the link' "$T/pc-link.out"
unlink "$P/plugins/core"
mv "$T/core.dir" "$P/plugins/core"
mv "$T/core.manifest" "$P/plugins/core/plugin.yaml"

# The apply reads the same manifest. (What a profile gets is checked with
# the fleet, below.)
python3 - "$T/config.yaml" "$HERMES/plugins.yaml" <<'PY' > "$T/pc-apply.out" 2>&1 || true
import sys, yaml
c = yaml.safe_load(open(sys.argv[1]))
manifest = yaml.safe_load(open(sys.argv[2]))["plugins"]
enabled = c["plugins"]["enabled"]
# Read straight from plugins.yaml, not through check-plugins.py, so this
# does not agree with the apply merely by sharing its code.
for_default = [k for k, e in manifest.items() if e["state"] == "enabled"
               and (e.get("profiles") in (None, "all") or "default" in e["profiles"])]
ignored = [k for k, e in manifest.items() if e["state"] == "ignored"]
added = set(enabled) - {"google", "qqbot"}      # those two were in the fixture already
checks = {
    "the default agent gets every plugin declared for it":
        bool(for_default) and set(for_default) <= set(enabled),
    "an ignored plugin is not added": bool(ignored) and not (set(ignored) & added),
    "what was enabled before stays enabled": enabled[:2] == ["google", "qqbot"],
}
for name, passed in checks.items():
    print(("ok    " if passed else "FAIL  ") + name)
PY
cat "$T/pc-apply.out"
grep -q '^FAIL\|Traceback' "$T/pc-apply.out" && FAILED=1
[ -s "$T/pc-apply.out" ] || fail "plugin apply assertions ran"

echo "== profile fleet"
# The fleet in models.yaml is coder/homelab/life (`default` is the
# reserved main agent, routed by the model block). A plain apply skips
# profiles that were never provisioned; a provisioned one comes out
# routed to its OWN model and provider -- not the main agent's -- with
# its fallback and the shared keys pushed down. The repo's own overlays
# are comment-only, so the tests point at a private overlay directory.
mkdir -p "$T/overlays" "$T/profiles/coder" "$T/profiles/life"
printf 'model:\n  default: SomeOtherModel\n  provider: custom\n' > "$T/profiles/coder/config.yaml"
printf 'model:\n  default: SomeOtherModel\n  provider: custom\n' > "$T/profiles/life/config.yaml"

fleet_apply() { "$HERMES/apply-model-config.py" --config "$T/config.yaml" \
    --profiles "$T/profiles" --profile-overlays "$T/overlays" "$@"; }

fleet_apply > "$T/f1.out"
expect "unprovisioned profiles are skipped" 'profiles/homelab: no config\.yaml' "$T/f1.out"
expect "a provisioned profile is applied"   'profiles/coder/config\.yaml \(merged\)' "$T/f1.out"

python3 - "$T/profiles" "$HERMES/plugins.yaml" <<'PY' > "$T/fassert.out" 2>&1 || true
import sys, yaml
from pathlib import Path
profiles = Path(sys.argv[1])
coder = yaml.safe_load((profiles / "coder" / "config.yaml").read_text())
life = yaml.safe_load((profiles / "life" / "config.yaml").read_text())
manifest = yaml.safe_load(open(sys.argv[2]))["plugins"]
wanted = {k: e for k, e in manifest.items() if e["state"] == "enabled"}
for_all = [k for k, e in wanted.items() if e.get("profiles") == "all"]
default_only = [k for k, e in wanted.items() if e.get("profiles") is None]
checks = {
    "coder routes to its own model and provider":
        coder["model"]["default"] == "MiniCPM5-15B-A2.5B-GGUF-Q4_K_M"
        and coder["model"]["provider"] == "snoc-gaming"
        and coder["model"]["supports_vision"] is False,
    "coder carries its own fallback":
        coder.get("fallback_providers")
        == [{"provider": "snoc-strix", "model": "qwen3.5-4b-FLM"}],
    "life routes through snoc-strix, no fallback of its own":
        life["model"]["provider"] == "snoc-strix"
        and "fallback_providers" not in life,
    "shared keys pushed down":
        "snoc-strix" in coder.get("providers", {})
        and coder.get("agent", {}).get("minimum_context_length") == 32768,
    "a profile gets the plugins declared for every agent, and only those":
        bool(for_all) and bool(default_only)
        and (coder.get("plugins") or {}).get("enabled") == for_all,
    # One dispatcher, in the gateway, reads the main config and no other.
    "the kanban block is not pushed down to a profile":
        "kanban" not in coder and "kanban" not in life,
}
for name, passed in checks.items():
    print(("ok    " if passed else "FAIL  ") + name)
PY
cat "$T/fassert.out"
grep -q '^FAIL\|Traceback' "$T/fassert.out" && FAILED=1
[ -s "$T/fassert.out" ] || fail "fleet assertions ran"

# sessions.yaml is the default agent's. A profile has no sessions block,
# Hermes deletes nothing from a store without one, and the apply gives
# it none.
if grep -q '^sessions:' "$T/profiles/coder/config.yaml" "$T/profiles/life/config.yaml"; then
    fail "the sessions block is not pushed down to a profile"
else
    ok "the sessions block is not pushed down to a profile"
fi

# The filter limits the loop to one profile. The overlay has the last
# word on everything but routing: a model named in it loses to
# models.yaml, so an overlay can never silently reroute a profile.
mkdir -p "$T/overlays/life"
printf 'agent:\n  minimum_context_length: 65536\nmodel:\n  default: EVIL-MODEL\n' \
    > "$T/overlays/life/overlay.yaml"
fleet_apply --profile life > "$T/f2.out"
expect "the filter applies one profile" 'profiles/life/config\.yaml \(merged\)' "$T/f2.out"
if grep -q 'profiles/coder/config.yaml (merged)' "$T/f2.out"; then
    fail "the filter leaves other profiles alone"
else
    ok "the filter leaves other profiles alone"
fi

python3 - "$T/profiles" <<'PY' > "$T/fassert2.out" 2>&1 || true
import sys, yaml
from pathlib import Path
profiles = Path(sys.argv[1])
life = yaml.safe_load((profiles / "life" / "config.yaml").read_text())
coder = yaml.safe_load((profiles / "coder" / "config.yaml").read_text())
checks = {
    "overlay wins over the shared keys":
        life["agent"]["minimum_context_length"] == 65536,
    "overlay cannot reroute a profile":
        life["model"]["default"] == "qwen3.5-4b-FLM"
        and life["model"]["provider"] == "snoc-strix",
    "a filtered-out profile is untouched":
        coder["agent"]["minimum_context_length"] == 32768,
}
for name, passed in checks.items():
    print(("ok    " if passed else "FAIL  ") + name)
PY
cat "$T/fassert2.out"
grep -q '^FAIL\|Traceback' "$T/fassert2.out" && FAILED=1
[ -s "$T/fassert2.out" ] || fail "fleet overlay assertions ran"

fleet_apply --profile life > "$T/f3.out"
expect "second apply of one profile is a no-op" 'profiles/life/config\.yaml already matches' "$T/f3.out"

echo "== apply-agents.py"
# A scratch Hermes home: a default agent whose look was set in an app and
# whose profile.yaml carries another plugin's data, a profile `bot` with
# no profile.yaml yet, and a profile `absent` that models.yaml declares
# and nobody provisioned. The manifest and its pictures are fixtures; the
# repo's own agents.yaml is checked at the end.
A="$T/agents-home"
AM="$T/agents-manifest"
mkdir -p "$A/profiles/bot" "$AM/icons"
: > "$A/profiles/bot/config.yaml"
printf 'profile_overrides:\n  bot: {}\n  absent: {}\n' > "$AM/models.yaml"
png() {  # png <width> <height> <file> [bytes of padding after the image]
    python3 - "$@" <<'PY'
import struct, sys, zlib
width, height, pad = int(sys.argv[1]), int(sys.argv[2]), int((sys.argv[4:] or [0])[0])
def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
rows = (b"\x00" + bytes([width % 256, 128, 64]) * width) * height
with open(sys.argv[3], "wb") as f:
    f.write(b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"") + bytes(pad))
PY
}
png 256 256 "$AM/icons/a.png"
png 64 64 "$AM/icons/b.png"
png 160 160 "$AM/icons/face.png"
png 8 8 "$AM/icons/big.png" 2000000
cat > "$AM/agents.yaml" <<'EOF'
agents:
  default:
    description: The main agent. Small jobs go to bot.
    color: '#f59e0b'
    icon: icons/a.png
  bot:
    display_name: Bot
    description: 'Small jobs: lookups.'
    color: '#3b82f6'
    icon: icons/b.png
  absent:
    display_name: Absent
    description: Declared and never provisioned.
    color: '#22c55e'
    icon: icons/b.png
EOF
cat > "$A/profile.yaml" <<'EOF'
description: Typed in an app long ago.
description_auto: true
previous_names: [old-name]
ui_meta:
  hermes-bots:
    imageKind: shape
    title: Hermes
    shape: triangle
    custom: true
    expression: attentive
    pinned: true
    color: '#f59e0b'
  shared-room:
    log: fixture-room-log-do-not-print
_ui_meta_revisions:
  hermes-bots: 4
  shared-room: 7
EOF
chmod 640 "$A/profile.yaml"
cp "$A/profile.yaml" "$T/ag-original.yaml"
agents() { "$HERMES/apply-agents.py" --home "$A" --agents "$AM/agents.yaml" \
    --models "$AM/models.yaml" "$@"; }
# Every path under a home with its mode, and every file's contents.
snapshot() { (cd "$1" && find . -printf '%m %p\n' | sort -k2 \
    && find . -type f -exec sha256sum {} + | sort -k2); }
unchanged() {  # unchanged <home> <snapshot taken earlier>
    snapshot "$1" | cmp -s - "$2"
}

snapshot "$A" > "$T/ag-before.snap"
agents --dry-run > "$T/ag-dry.out" 2>&1 || true
expect "dry run names each change, old value and new" \
    '^default\.description: "Typed in an app long ago\." -> "The main agent\. Small jobs go to bot\."$' "$T/ag-dry.out"
expect "and what it would do to a look"      '^bot\.look\.picture: \(none\) -> icons/b\.png$' "$T/ag-dry.out"
unchanged "$A" "$T/ag-before.snap" && ok "dry run wrote nothing" || fail "dry run wrote nothing"

agents > "$T/ag-apply.out" 2>&1 || true
python3 - "$A" "$AM" <<'PY' > "$T/ag-assert.out" 2>&1 || true
import sys, yaml
from pathlib import Path
home, manifest = Path(sys.argv[1]), Path(sys.argv[2])
def load(path):
    return yaml.safe_load(path.read_text()) if path.is_file() else {}
def at(node, *keys):
    for key in keys:
        node = node.get(key) if isinstance(node, dict) else None
    return node
d, b = load(home / "profile.yaml"), load(home / "profiles/bot/profile.yaml")
avatar = home / "profiles/bot/assets/avatar.png"
checks = {
    "the description is written, and marked as written by hand":
        d.get("description") == "The main agent. Small jobs go to bot."
        and d.get("description_auto") is False,
    "the default agent is never given a display name": "display_name" not in d,
    "a plain apply leaves a look that was set in an app alone":
        at(d, "ui_meta", "hermes-bots") == {
            "imageKind": "shape", "title": "Hermes", "shape": "triangle", "custom": True,
            "expression": "attentive", "pinned": True, "color": "#f59e0b"}
        and at(d, "_ui_meta_revisions", "hermes-bots") == 4
        and not (home / "assets").exists(),
    "keys this folder does not declare survive":
        d.get("previous_names") == ["old-name"]
        and at(d, "ui_meta", "shared-room") == {"log": "fixture-room-log-do-not-print"}
        and at(d, "_ui_meta_revisions", "shared-room") == 7,
    "a missing profile.yaml is created, with the display name":
        b.get("description") == "Small jobs: lookups." and b.get("description_auto") is False
        and b.get("display_name") == "Bot",
    "an agent with no look of its own is given the declared one":
        b.get("ui_meta") == {"hermes-bots": {"imageKind": "photo", "custom": True,
                                             "color": "#3b82f6"}},
    "and its revision starts at one": b.get("_ui_meta_revisions") == {"hermes-bots": 1},
    "the picture is copied byte for byte":
        avatar.is_file() and avatar.read_bytes() == (manifest / "icons/b.png").read_bytes(),
    "the default agent's file is the home's own, never profiles/default":
        bool(d) and not (home / "profiles/default").exists(),
    "a profile that is not provisioned is not created":
        not (home / "profiles/absent").exists(),
}
for name, passed in checks.items():
    print(("ok    " if passed else "FAIL  ") + name)
PY
cat "$T/ag-assert.out"
grep -q '^FAIL\|Traceback' "$T/ag-assert.out" && FAILED=1
[ -s "$T/ag-assert.out" ] || fail "agent assertions ran"
expect "the look left alone is reported"     '^default\.look: .*set in an app.* left alone' "$T/ag-apply.out"
[ "$(grep -c '^default\.look' "$T/ag-apply.out")" -eq 1 ] \
    && ok "in one line" || fail "in one line"
expect "a profile that is not provisioned is skipped, and said so" \
    '^absent: declared in models.yaml but not provisioned here .*(skipped)' "$T/ag-apply.out"
[ "$(stat -c %a "$A/profile.yaml")" = 640 ] \
    && ok "a rewritten file keeps its mode" || fail "a rewritten file keeps its mode"
kept="$(find "$A/backups/config" -name 'profile.yaml.deploy.*' 2>/dev/null || true)"
if [ "$(wc -l <<<"$kept")" -eq 1 ] && cmp -s "$kept" "$T/ag-original.yaml" \
        && [ "$(stat -c %a "$kept")" = 600 ]; then
    ok "one backup for the changed file, and it is the file as it was"
else
    fail "one backup for the changed file, and it is the file as it was"
fi
[ -z "$(find "$A/profiles/bot" -name '*.deploy.*')" ] \
    && ok "a file that was created has nothing to back up" || fail "a file that was created has nothing to back up"
[ -z "$(find "$A" -name '.*.tmp' -o -name '.*.pending')" ] \
    && ok "no work file is left behind" || fail "no work file is left behind"
if grep -q 'fixture-room-log-do-not-print\|shared-room' "$T/ag-dry.out" "$T/ag-apply.out"; then
    fail "the output never quotes another plugin's ui_meta"
else
    ok "the output never quotes another plugin's ui_meta"
fi

snapshot "$A" > "$T/ag-applied.snap"
agents > "$T/ag-again.out" 2>&1 || true
expect "second apply says there is nothing to do" '^bot: already matches agents\.yaml -- nothing to do$' "$T/ag-again.out"
unchanged "$A" "$T/ag-applied.snap" && ok "and changes nothing" || fail "and changes nothing"
agents --check > "$T/ag-check.out" 2>&1 \
    && ok "a home that matches passes the check" || { fail "a home that matches passes the check"; sed 's/^/        /' "$T/ag-check.out"; }
expect "the check notes the look it would not touch" '^\[note\] default\.look: .*left alone' "$T/ag-check.out"

# Forced, the declared look replaces the one set in an app. Only the three
# keys of the look and the picture change, and the revision moves once.
agents --icons force > "$T/ag-force.out" 2>&1 || true
agents --icons force > "$T/ag-force2.out" 2>&1 || true
python3 - "$A" "$AM" "$T/ag-original.yaml" <<'PY' > "$T/ag-force-assert.out" 2>&1 || true
import sys, yaml
from pathlib import Path
home, manifest = Path(sys.argv[1]), Path(sys.argv[2])
def load(path):
    return yaml.safe_load(path.read_text()) if path.is_file() else {}
def at(node, *keys):
    for key in keys:
        node = node.get(key) if isinstance(node, dict) else None
    return node
d, b = load(home / "profile.yaml"), load(home / "profiles/bot/profile.yaml")
avatar = home / "assets/avatar.png"
backups = sorted((home / "backups/config").glob("profile.yaml.deploy.*"))
checks = {
    "--icons force replaces a look set in an app, and keeps the block's other keys":
        at(d, "ui_meta", "hermes-bots") == {
            "imageKind": "photo", "title": "Hermes", "shape": "triangle", "custom": True,
            "expression": "attentive", "pinned": True, "color": "#f59e0b"},
    "the picture goes to the default agent's own assets":
        avatar.is_file() and avatar.read_bytes() == (manifest / "icons/a.png").read_bytes(),
    "the revision goes up by one when the look is written, and only then":
        at(d, "_ui_meta_revisions", "hermes-bots") == 5
        and at(b, "_ui_meta_revisions", "hermes-bots") == 1,
    "another plugin's data and revision are untouched by a forced look":
        at(d, "ui_meta", "shared-room") == {"log": "fixture-room-log-do-not-print"}
        and at(d, "_ui_meta_revisions", "shared-room") == 7,
    "a second change keeps its own backup beside the first":
        len(backups) == 2 and backups[0].read_bytes() == Path(sys.argv[3]).read_bytes(),
}
for name, passed in checks.items():
    print(("ok    " if passed else "FAIL  ") + name)
PY
cat "$T/ag-force-assert.out"
grep -q '^FAIL\|Traceback' "$T/ag-force-assert.out" && FAILED=1
[ -s "$T/ag-force-assert.out" ] || fail "forced look assertions ran"
expect "a forced look that already matches is a no-op" '^default: already matches agents\.yaml -- nothing to do$' "$T/ag-force2.out"

# What happens on the box afterwards. A look changed in an app is noted
# and left; a description changed there fails the check and is put back.
edit_bot() {  # edit_bot <python statement changing the profile.yaml mapping d>
    python3 - "$A/profiles/bot/profile.yaml" "$1" <<'PY' || fail "the profile's look is there to edit"
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
bots = d["ui_meta"]["hermes-bots"]
exec(sys.argv[2])
yaml.safe_dump(d, open(sys.argv[1], "w"), sort_keys=False)
PY
}
edit_bot 'bots["color"] = "#000000"'
agents --check > "$T/ag-look.out" 2>&1 \
    && ok "a look changed in an app does not fail the check" || fail "a look changed in an app does not fail the check"
expect "and is noted"                        '^\[note\] bot\.look: not the one in agents\.yaml' "$T/ag-look.out"
edit_bot 'd["description"] = "Changed on the box."'
snapshot "$A" > "$T/ag-drift.snap"
agents --check > "$T/ag-drift.out" 2>&1 \
    && fail "a description changed on the box fails the check" || ok "a description changed on the box fails the check"
expect "and both values are named" \
    '^\[FAIL\] bot\.description: "Changed on the box\." on the box, "Small jobs: lookups\." in agents\.yaml' "$T/ag-drift.out"
unchanged "$A" "$T/ag-drift.snap" && ok "the check writes nothing" || fail "the check writes nothing"
edit_bot 'd["description_auto"] = True; d["description"] = "Small jobs: lookups."'
agents --check > "$T/ag-auto.out" 2>&1 \
    && fail "a description marked as generated fails the check" || ok "a description marked as generated fails the check"
edit_bot 'd["description"] = "Changed on the box."'
agents > "$T/ag-back.out" 2>&1 || true
python3 - "$A/profiles/bot/profile.yaml" <<'PY' > "$T/ag-back-assert.out" 2>&1 || true
import sys, yaml
b = yaml.safe_load(open(sys.argv[1]))
checks = {
    "the next apply puts the description back":
        b.get("description") == "Small jobs: lookups." and b.get("description_auto") is False,
    "without touching the look set in an app, or its revision":
        b["ui_meta"]["hermes-bots"]["color"] == "#000000"
        and b["_ui_meta_revisions"]["hermes-bots"] == 1,
}
for name, passed in checks.items():
    print(("ok    " if passed else "FAIL  ") + name)
PY
cat "$T/ag-back-assert.out"
grep -q '^FAIL\|Traceback' "$T/ag-back-assert.out" && FAILED=1
[ -s "$T/ag-back-assert.out" ] || fail "put-back assertions ran"
# The loader counts the roster line with the name it knows. A long title
# given in an app is only on the box, and is worth a line.
edit_bot 'bots["title"] = "T" * 140'
agents --check > "$T/ag-title.out" 2>&1 || true
expect "a title set in an app that pushes the roster line past the cut is noted" \
    '^\[note\] bot: with the title set in an app the roster line is 163 characters' "$T/ag-title.out"

# A second home, for what counts as a look of its own. --icons skip writes
# none; a 160x160 PNG is the Webapp's placeholder and not a look; a
# picture of any other kind is one.
A2="$T/agents-home2"
mkdir -p "$A2/profiles/bot/assets" "$A2/assets"
: > "$A2/profiles/bot/config.yaml"
agents2() { "$HERMES/apply-agents.py" --home "$A2" --agents "$AM/agents.yaml" \
    --models "$AM/models.yaml" "$@"; }
agents2 --icons skip > "$T/ag-skip.out" 2>&1 || true
if grep -q '^description: ' "$A2/profile.yaml" 2>/dev/null \
        && grep -q '^display_name: Bot$' "$A2/profiles/bot/profile.yaml" 2>/dev/null \
        && ! grep -q 'ui_meta\|imageKind' "$A2/profile.yaml" "$A2/profiles/bot/profile.yaml" \
        && [ -z "$(find "$A2" -name 'avatar.*')" ] && ! grep -q '\.look' "$T/ag-skip.out"; then
    ok "--icons skip writes the descriptions and leaves looks out"
else
    fail "--icons skip writes the descriptions and leaves looks out"
fi
cp "$AM/icons/face.png" "$A2/assets/avatar.png"
printf 'not really a jpeg' > "$A2/profiles/bot/assets/avatar.jpg"
agents2 > "$T/ag-seed2.out" 2>&1 || true
kept="$(find "$A2/backups/config" -name 'avatar.png.deploy.*' 2>/dev/null || true)"
if cmp -s "$A2/assets/avatar.png" "$AM/icons/a.png" && grep -q 'imageKind: photo' "$A2/profile.yaml"; then
    ok "a 160x160 placeholder is not a look of its own: the agent is seeded"
else
    fail "a 160x160 placeholder is not a look of its own: the agent is seeded"
fi
[ -n "$kept" ] && cmp -s "$kept" "$AM/icons/face.png" \
    && ok "the picture that was replaced is kept" || fail "the picture that was replaced is kept"
if [ ! -e "$A2/profiles/bot/assets/avatar.png" ] && ! grep -q 'ui_meta' "$A2/profiles/bot/profile.yaml" \
        && grep -q '^bot\.look: .*left alone' "$T/ag-seed2.out"; then
    ok "a picture uploaded from an app is a look of its own: the agent is left alone"
else
    fail "a picture uploaded from an app is a look of its own: the agent is left alone"
fi

# A profile.yaml this cannot read safely stops the run before any agent
# is written: here the default agent has no profile.yaml yet and would get
# one, and must not.
A3="$T/agents-home3"
mkdir -p "$A3/profiles/bot"
: > "$A3/profiles/bot/config.yaml"
live_refused() {  # live_refused <description> <the profile's profile.yaml, as a printf format>
    # shellcheck disable=SC2059  # the files are format strings on purpose
    printf -- "$2" > "$A3/profiles/bot/profile.yaml"
    snapshot "$A3" > "$T/ag-bad.snap"
    if "$HERMES/apply-agents.py" --home "$A3" --agents "$AM/agents.yaml" --models "$AM/models.yaml" \
            > "$T/ag-bad.out" 2>&1 || grep -q Traceback "$T/ag-bad.out"; then
        fail "$1"; sed 's/^/        /' "$T/ag-bad.out" | tail -5
    elif unchanged "$A3" "$T/ag-bad.snap" && grep -q 'nothing written' "$T/ag-bad.out"; then
        ok "$1"
    else
        fail "$1"
    fi
}
live_refused "an unparseable profile.yaml is refused, and no agent is written" \
    'description: x\n bad-indent: y\n'
live_refused "a profile.yaml with a duplicate key is refused, and no agent is written" \
    'description: a\nui_meta: {}\ndescription: b\n'
live_refused "a profile.yaml whose ui_meta is not a mapping is refused, and no agent is written" \
    'description: a\nui_meta: [1]\n'
live_refused "a profile.yaml that is not a mapping is refused, and no agent is written" \
    '- a\n- b\n'

# An apply that stopped between an agent's two files leaves the repo's
# picture and no look keys. The next ordinary run has to finish it, not
# take the picture for a look set in an app.
A4="$T/agents-home4"
mkdir -p "$A4/profiles/bot/assets"
: > "$A4/profiles/bot/config.yaml"
cp "$AM/icons/b.png" "$A4/profiles/bot/assets/avatar.png"
"$HERMES/apply-agents.py" --home "$A4" --agents "$AM/agents.yaml" --models "$AM/models.yaml" \
    > "$T/ag-half.out" 2>&1 || true
if grep -q 'imageKind: photo' "$A4/profiles/bot/profile.yaml" 2>/dev/null \
        && ! grep -q '^bot\.look: .*left alone' "$T/ag-half.out"; then
    ok "a seed run finishes a look whose picture was written and whose keys were not"
else
    fail "a seed run finishes a look whose picture was written and whose keys were not"
fi

# A file error ends in one line that names what was finished, not in a
# traceback: here the second agent's directory cannot be written to.
if [ "$(id -u)" -ne 0 ]; then
    A5="$T/agents-home5"
    mkdir -p "$A5/profiles/bot"
    : > "$A5/profiles/bot/config.yaml"
    chmod 555 "$A5/profiles/bot"
    if "$HERMES/apply-agents.py" --home "$A5" --agents "$AM/agents.yaml" --models "$AM/models.yaml" \
            > "$T/ag-oserr.out" 2>&1; then
        fail "a directory that cannot be written to stops the run"
    elif ! grep -q Traceback "$T/ag-oserr.out" \
            && grep -q 'stopped at bot; finished before it: default' "$T/ag-oserr.out"; then
        ok "a directory that cannot be written to stops the run in one line naming what was finished"
    else
        fail "a directory that cannot be written to stops the run in one line naming what was finished"
        sed 's/^/        /' "$T/ag-oserr.out" | tail -5
    fi
    chmod 755 "$A5/profiles/bot"
    A6="$T/agents-home6"
    mkdir -p "$A6/profiles/bot"
    : > "$A6/profiles/bot/config.yaml"
    printf 'description: x\n' > "$A6/profiles/bot/profile.yaml"
    chmod 000 "$A6/profiles/bot/profile.yaml"
    if "$HERMES/apply-agents.py" --home "$A6" --agents "$AM/agents.yaml" --models "$AM/models.yaml" \
            > "$T/ag-oserr2.out" 2>&1; then
        fail "a profile.yaml that cannot be read stops the run before anything is written"
    elif ! grep -q Traceback "$T/ag-oserr2.out" && grep -q 'nothing written' "$T/ag-oserr2.out" \
            && [ ! -e "$A6/profile.yaml" ]; then
        ok "a profile.yaml that cannot be read stops the run before anything is written"
    else
        fail "a profile.yaml that cannot be read stops the run before anything is written"
        sed 's/^/        /' "$T/ag-oserr2.out" | tail -5
    fi
    chmod 644 "$A6/profiles/bot/profile.yaml"
fi

# A profile directory with no config.yaml is not one `hermes profile
# create` can provision, and the advice has to say so.
A7="$T/agents-home7"
mkdir -p "$A7/profiles/absent"
"$HERMES/apply-agents.py" --home "$A7" --agents "$AM/agents.yaml" --models "$AM/models.yaml" \
    --dry-run > "$T/ag-noconf.out" 2>&1 || true
expect "a profile directory with no config.yaml gets the advice that fits it" \
    '^absent: .*has no config.yaml -- restore it' "$T/ag-noconf.out"

# What the writer does that a run of the script cannot show: a file that
# changed after it was read, two changes inside one second, and more
# backups than are kept.
python3 -B - "$HERMES/apply-agents.py" "$T/ag-race" <<'PY' > "$T/ag-race.out" 2>&1 || true
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("apply_agents", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
tmp = pathlib.Path(sys.argv[2])
tmp.mkdir()
target, backups = tmp / "profile.yaml", tmp / "backups"
target.write_text("saved by an app a moment ago\n")
try:
    m.replace_file(target, b"merged from what was read\n", b"what was read\n", backups)
    refused = False
except SystemExit:
    refused = True
left = sorted(p.name for p in tmp.rglob("*") if p.is_file())
checks = {
    "a file that changed after it was read is not overwritten, and nothing is left behind":
        refused and target.read_text() == "saved by an app a moment ago\n"
        and left == ["profile.yaml"],
}
def kept():
    return [p.read_bytes() for p in sorted(backups.glob("profile.yaml.deploy.*"))]
m.time.strftime = lambda fmt: "20261222-120000"
target.write_bytes(b"0")
m.replace_file(target, b"1", b"0", backups)
m.replace_file(target, b"2", b"1", backups)
checks["two changes inside one second keep a backup each"] = kept() == [b"0", b"1"]
for n in range(2, 9):
    m.time.strftime = lambda fmt, n=n: f"20261222-12000{n}"
    m.replace_file(target, str(n + 1).encode(), str(n).encode(), backups)
checks["only the five newest backups are kept"] = kept() == [b"4", b"5", b"6", b"7", b"8"]
for name, passed in checks.items():
    print(("ok    " if passed else "FAIL  ") + name)
PY
cat "$T/ag-race.out"
grep -q '^FAIL\|Traceback' "$T/ag-race.out" && FAILED=1
[ -s "$T/ag-race.out" ] || fail "changed-file assertion ran"

# What the loader refuses, each in one line and before anything is written.
refused_manifest() {  # refused_manifest <description> <pattern> <python statement changing the agents mapping a>
    python3 - "$AM/agents.yaml" "$AM/bad.yaml" "$3" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
a = d["agents"]
exec(sys.argv[3])
yaml.safe_dump(d, open(sys.argv[2], "w"), allow_unicode=True)
PY
    snapshot "$A3" > "$T/ag-bad.snap"
    if "$HERMES/apply-agents.py" --home "$A3" --agents "$AM/bad.yaml" --models "$AM/models.yaml" \
            > "$T/ag-bad.out" 2>&1 || grep -q Traceback "$T/ag-bad.out" \
            || ! unchanged "$A3" "$T/ag-bad.snap"; then
        fail "$1"; sed 's/^/        /' "$T/ag-bad.out" | tail -5
    else
        expect "$1" "$2" "$T/ag-bad.out"
    fi
}
rm "$A3/profiles/bot/profile.yaml"
refused_manifest "an agent models.yaml does not declare is refused" \
    'stranger: not an agent' 'a["stranger"] = dict(a["bot"])'
refused_manifest "a declared agent with no entry is refused" \
    'no entry for absent' 'del a["absent"]'
refused_manifest "an unknown key is refused" \
    'bot: unknown key shape' 'a["bot"]["shape"] = "hexagon"'
refused_manifest "a description the roster line would cut is refused, counted with the name in front" \
    'bot: the description makes a roster line of 161 characters' 'a["bot"]["description"] = "x" * 155'
refused_manifest "an @ in a value is refused" \
    'bot: description holds an "@" or an em dash' 'a["bot"]["description"] = "Ask @default first."'
refused_manifest "an em dash in a value is refused" \
    'bot: display_name holds an "@" or an em dash' 'a["bot"]["display_name"] = "Bot \u2014 two"'
refused_manifest "a colour that is not #rrggbb is refused" \
    "bot: color must be '#rrggbb'" 'a["bot"]["color"] = "blue"'
refused_manifest "a colour YAML read as a comment is refused" \
    'bot: color is missing or is not a string -- quote it' 'a["bot"]["color"] = None'
refused_manifest "an icon that is missing is refused" \
    'bot: icon .*nowhere\.png cannot be read' 'a["bot"]["icon"] = "icons/nowhere.png"'
refused_manifest "an icon that is not a PNG is refused" \
    'bot: icon .* is not a PNG' 'a["bot"]["icon"] = "agents.yaml"'
refused_manifest "an icon over 2 MB is refused" \
    'bot: icon .*big\.png is 20[0-9]* bytes' 'a["bot"]["icon"] = "icons/big.png"'
refused_manifest "a 160x160 icon is refused" \
    'bot: icon .*face\.png is 160x160' 'a["bot"]["icon"] = "icons/face.png"'
refused_manifest "a display name for the default agent is refused" \
    'default: display_name is not for the default agent' 'a["default"]["display_name"] = "Hermes"'
refused_manifest "a display name longer than Hermes allows is refused" \
    'bot: display_name is 65 characters' 'a["bot"]["display_name"] = "B" * 65'

# The repo's own files. Read straight from the YAML, not through
# apply-agents.py, so that these do not pass merely by sharing its code.
python3 - "$HERMES" <<'PY' > "$T/ag-repo.out" 2>&1 || true
import struct, sys, yaml
from pathlib import Path
hermes = Path(sys.argv[1])
agents = yaml.safe_load((hermes / "agents.yaml").read_text())["agents"]
models = yaml.safe_load((hermes / "models.yaml").read_text())
declared = [name for name in models["profile_overrides"] if name not in ("_default", "default")]
routes = {route["name"]: route["description"]
          for route in models["delegation"]["backends"]["profile_routes"]["profiles"]}
def size(path):
    data = path.read_bytes()
    return struct.unpack(">II", data[16:24]) if data[:8] == b"\x89PNG\r\n\x1a\n" else None
def roster_line(name, entry):
    # The name an app puts in front, Hermes' separator, the description.
    label = entry.get("display_name") or ("Hermes" if name == "default" else "")
    return " \u2014 ".join(part for part in (label, entry["description"]) if part)
def first_sentence(text):
    return text.split(". ")[0]
icons = [hermes / entry["icon"] for entry in agents.values()]
checks = {
    "agents.yaml names the default agent and every profile models.yaml declares":
        sorted(agents) == sorted(["default", *declared]),
    "every description fits a teammate's roster line, name included":
        all(len(roster_line(name, entry)) <= 160 for name, entry in agents.items()),
    "every committed picture is a 256x256 PNG of a few tens of kilobytes":
        len(set(icons)) == len(agents)
        and all(size(icon) == (256, 256) and icon.stat().st_size < 100_000 for icon in icons),
    "and has the SVG it is rendered from":
        all(icon.with_suffix(".svg").is_file() for icon in icons),
    "each delegation route in models.yaml is the short form of that agent's description":
        bool(routes) and all(
            name in agents
            and first_sentence(text) == first_sentence(agents[name]["description"])
            and text[len(first_sentence(text)):].startswith(". Not ")
            for name, text in routes.items()),
}
for name, passed in checks.items():
    print(("ok    " if passed else "FAIL  ") + name)
PY
cat "$T/ag-repo.out"
grep -q '^FAIL\|Traceback' "$T/ag-repo.out" && FAILED=1
[ -s "$T/ag-repo.out" ] || fail "repo agent assertions ran"
"$HERMES/apply-agents.py" --home "$A3" --dry-run > "$T/ag-real.out" 2>&1 \
    && ok "the apply accepts the repo's own agents.yaml" \
    || { fail "the apply accepts the repo's own agents.yaml"; sed 's/^/        /' "$T/ag-real.out" | tail -5; }

echo "== sync-secrets.sh"
cp "$HERE/dotfiles.fixture" "$T/dotfiles"
cp "$HERE/agent-env.fixture" "$T/agent"
# Both verification endpoints point at a closed port, so the script takes
# its documented "could not reach, syncing without verification" path.
sync() {
    SECRETS_ENV="$T/dotfiles" HERMES_ENV="$T/agent" \
    LEMONADE_URL=http://127.0.0.1:9 GITHUB_API=http://127.0.0.1:9 \
        "$HERMES/sync-secrets.sh" "$@" 2>&1
}

sync --dry-run > "$T/sdry.out"
expect "dry run names what would change"     'would update: .*LEMONADE_API_KEY' "$T/sdry.out"
expect "dry run names the stray it would prune" 'would prune from .*HERMES_CUSTOM_EXAMPLE_API_KEY' "$T/sdry.out"
cmp -s "$HERE/agent-env.fixture" "$T/agent" \
    && ok "dry run wrote nothing" || fail "dry run wrote nothing"
if grep -qE 'fixture-(lemonade|github|ha)-value' "$T/sdry.out"; then
    fail "output never contains a value"
else
    ok "output never contains a value"
fi

sync > "$T/sapply.out"
sync > "$T/sagain.out"
expect "second sync is a no-op"              'already matches' "$T/sagain.out"
expect "values projected"                    '^LEMONADE_API_KEY=fixture-lemonade-value$' "$T/agent"
expect "derived key written"                 '^VOICE_TOOLS_OPENAI_KEY=fixture-lemonade-value$' "$T/agent"
expect "github token renamed"                '^GITHUB_PERSONAL_ACCESS_TOKEN=fixture-github-value$' "$T/agent"
expect "optional token projected"            '^HOMEASSISTANT_TOKEN=fixture-ha-value$' "$T/agent"
expect "absent optional token reported"      'FIREFLY_API_TOKEN is not in' "$T/sapply.out"
expect "API server pinned to loopback"       '^API_SERVER_HOST=127.0.0.1$' "$T/agent"
expect "unrelated lines survive"             '^KEEP_ME=1$' "$T/agent"
expect "commented lines survive"             '^# TELEGRAM_BOT_TOKEN=' "$T/agent"
if grep -q 'ANTHROPIC_API_KEY' "$T/agent"; then
    fail "nothing else is copied from the dotfiles"
else
    ok "nothing else is copied from the dotfiles"
fi
sbackups=$(find "$T/backups/config" -name 'env.deploy.*' | wc -l)
[ "$sbackups" -eq 1 ] && ok "one backup for one change" || fail "one backup for one change (found $sbackups)"
if grep -q '^HERMES_CUSTOM_EXAMPLE_API_KEY' "$T/agent"; then
    fail "the unreferenced generated key is pruned"
else
    ok "the unreferenced generated key is pruned"
fi
expect "... and the run says so"             'pruned from .*HERMES_CUSTOM_EXAMPLE_API_KEY' "$T/sapply.out"

# A generated key some config still names stays put, and says why:
# pruning it would be the September outage with a longer name. The
# name is built from parts so this file never holds a key-looking
# assignment literal.
SR="$T/sync-keep"
mkdir -p "$SR"
_kept='HERMES_CUSTOM_KEPT_API_KEY'
{ cat "$HERE/agent-env.fixture"; printf '%s=x\n' "$_kept"; } > "$SR/agent"
printf 'providers:\n  custom:\n    key_env: %s\n' "$_kept" > "$SR/config.yaml"
SECRETS_ENV="$T/dotfiles" HERMES_ENV="$SR/agent" \
LEMONADE_URL=http://127.0.0.1:9 GITHUB_API=http://127.0.0.1:9 \
    "$HERMES/sync-secrets.sh" > "$T/skeep.out" 2>&1
if grep -q "^${_kept}" "$SR/agent"; then
    ok "a referenced generated key stays"
else
    fail "a referenced generated key stays"; sed 's/^/        /' "$T/skeep.out"
fi
expect "... and the run says why"            'still referenced' "$T/skeep.out"
if grep -q '^HERMES_CUSTOM_EXAMPLE_API_KEY' "$SR/agent"; then
    fail "... while the unreferenced one beside it is pruned"
else
    ok "... while the unreferenced one beside it is pruned"
fi

# A profile's copy carries the strays `hermes profile create` copied in
# with it; the prune reaches those too.
SP="$T/sync-prof"
mkdir -p "$SP/profiles/one"
_prof='HERMES_CUSTOM_PROFILING_API_KEY'
cp "$HERE/agent-env.fixture" "$SP/agent"
{ printf 'KEEP_ME=1\n'; printf '%s=x\n' "$_prof"; } > "$SP/profiles/one/agent"
SECRETS_ENV="$T/dotfiles" HERMES_ENV="$SP/agent" \
LEMONADE_URL=http://127.0.0.1:9 GITHUB_API=http://127.0.0.1:9 \
    "$HERMES/sync-secrets.sh" > "$T/sprof.out" 2>&1
if grep -q "^${_prof}" "$SP/profiles/one/agent"; then
    fail "a stray in a profile's copy is pruned too"
else
    ok "a stray in a profile's copy is pruned too"
fi
expect "... and the profile keeps what is its own" '^KEEP_ME=1$' "$SP/profiles/one/agent"
expect "... with the profile's prune named"        "pruned from .*/profiles/one/agent: $_prof" "$T/sprof.out"

# A home with profile agents and a Firefly token file. Every copy of a
# credential on the box follows the dotfiles, not only the default
# agent's.
SH="$T/sync-home"
mkdir -p "$SH/profiles/one" "$SH/profiles/two" "$SH/profiles/bare" "$SH/secrets"
cp "$HERE/agent-env.fixture" "$SH/agent"
printf 'LEMONADE_API_KEY=old-profile-value\nGITHUB_PERSONAL_ACCESS_TOKEN=old-github-value\nONLY_HERE=1' \
    > "$SH/profiles/one/agent"
printf 'KEEP_ME=1\n' > "$SH/profiles/two/agent"
printf 'old-firefly-value\n' > "$SH/secrets/firefly-api-token.txt"
chmod 644 "$SH/profiles/one/agent" "$SH/secrets/firefly-api-token.txt"
cp "$HERE/dotfiles.fixture" "$T/dotfiles-firefly"
printf 'FIREFLY_API_TOKEN=fixture-firefly-value\n' >> "$T/dotfiles-firefly"
sync_home() {  # sync_home <dotfiles> [option...]
    local dotfiles="$1"
    shift
    SECRETS_ENV="$dotfiles" HERMES_ENV="$SH/agent" \
    LEMONADE_URL=http://127.0.0.1:9 GITHUB_API=http://127.0.0.1:9 \
        "$HERMES/sync-secrets.sh" "$@" 2>&1
}
contents() { (cd "$SH" && find . -type f -exec sha256sum {} + | sort -k2); }

contents > "$T/sh.before"
sync_home "$T/dotfiles-firefly" --dry-run > "$T/shdry.out"
contents | cmp -s - "$T/sh.before" \
    && ok "a dry run writes to no profile and not to the token file" \
    || fail "a dry run writes to no profile and not to the token file"
expect "... and names the variables a profile's copy would get" \
    'would update in .*/profiles/one/agent: .*LEMONADE_API_KEY' "$T/shdry.out"
expect "... and the token file"              'would update: .*/secrets/firefly-api-token.txt' "$T/shdry.out"

sync_home "$T/dotfiles-firefly" > "$T/sh.out"
expect "a profile's copy gets the new value of a variable it carries" \
    '^LEMONADE_API_KEY=fixture-lemonade-value$' "$SH/profiles/one/agent"
expect "... under the name Hermes reads"     '^GITHUB_PERSONAL_ACCESS_TOKEN=fixture-github-value$' "$SH/profiles/one/agent"
expect "... and keeps what is its own, on a line of its own" '^ONLY_HERE=1$' "$SH/profiles/one/agent"
if grep -qE 'HOMEASSISTANT_TOKEN|FIREFLY_API_TOKEN|API_SERVER_HOST|VOICE_TOOLS|NO_PROXY' "$SH/profiles/one/agent" \
        || [ "$(cat "$SH/profiles/two/agent")" != "KEEP_ME=1" ]; then
    fail "a profile is given no variable it does not have"
else
    ok "a profile is given no variable it does not have"
fi
[ -z "$(find "$SH/profiles/bare" -type f)" ] \
    && ok "a profile directory with no file of its own gets none" \
    || fail "a profile directory with no file of its own gets none"
[ "$(cat "$SH/secrets/firefly-api-token.txt")" = "fixture-firefly-value" ] \
    && ok "the Firefly token file follows the dotfiles" || fail "the Firefly token file follows the dotfiles"
[ "$(stat -c %a "$SH/profiles/one/agent")" = 600 ] && [ "$(stat -c %a "$SH/secrets/firefly-api-token.txt")" = 600 ] \
    && ok "what was written is private" || fail "what was written is private"
pbackups=$(find "$SH/profiles/one/backups/config" -name 'env.deploy.*' 2>/dev/null | wc -l || true)
[ "$pbackups" -eq 1 ] && [ ! -e "$SH/profiles/two/backups" ] \
    && ok "a changed profile keeps one backup of its own, an unchanged one none" \
    || fail "a changed profile keeps one backup of its own, an unchanged one none (found $pbackups)"
if grep -qE 'fixture-[a-z]+-value|old-[a-z]+-value' "$T/shdry.out" "$T/sh.out"; then
    fail "no value of any copy is printed"
else
    ok "no value of any copy is printed"
fi
sync_home "$T/dotfiles-firefly" > "$T/shagain.out"
if [ "$(grep -c 'already matches' "$T/shagain.out")" -eq 4 ] && ! grep -q 'updated' "$T/shagain.out"; then
    ok "a second run changes nothing anywhere"
else
    fail "a second run changes nothing anywhere"; sed 's/^/        /' "$T/shagain.out"
fi
# The dotfiles of the first tests have no Firefly token: the file on the
# box is then the only copy and is left as it is.
printf 'hand-placed\n' > "$SH/secrets/firefly-api-token.txt"
sync_home "$T/dotfiles" > "$T/shnone.out"
[ "$(cat "$SH/secrets/firefly-api-token.txt")" = "hand-placed" ] \
    && ok "a token the dotfiles do not have is left alone in its file" \
    || fail "a token the dotfiles do not have is left alone in its file"
rm "$SH/secrets/firefly-api-token.txt"
sync_home "$T/dotfiles-firefly" > "$T/shmade.out"
[ ! -e "$SH/secrets/firefly-api-token.txt" ] \
    && ok "no token file is made where there was none" || fail "no token file is made where there was none"
# A file whose last line has no newline: a variable added to it starts a
# line of its own.
printf 'KEEP_ME=1' > "$SH/agent"
sync_home "$T/dotfiles" > /dev/null
expect "a variable added after an unfinished last line does not join it" '^KEEP_ME=1$' "$SH/agent"

echo "== check-env.sh"
# The sync tests above pruned the fixture's stray endpoint key -- that
# is the behaviour they now assert. The check still has to see one to
# flag it, so put it back.
[ -z "$(tail -c1 "$T/agent")" ] || echo >> "$T/agent"
printf '%s=x\n' 'HERMES_CUSTOM_EXAMPLE_API_KEY' >> "$T/agent"
if HERMES_ENV="$T/agent" "$HERMES/check-env.sh" > "$T/env.out" 2>&1; then
    fail "missing required variable fails the check"
else
    ok "missing required variable fails the check"
fi
expect "the missing name is reported"        'MISSING +FIREFLY_API_TOKEN' "$T/env.out"
expect "a generated key variable is flagged" 'HERMES_CUSTOM_EXAMPLE_API_KEY' "$T/env.out"
if grep -qE 'fixture-[a-z]+-value' "$T/env.out"; then
    fail "check prints names only"
else
    ok "check prints names only"
fi
printf 'FIREFLY_API_TOKEN=x\nTAILSCALE_API_KEY=x\nAPI_SERVER_KEY=x\nWHATSAPP_HOME_CHANNEL=x\n' >> "$T/agent"
sed -i '/^HERMES_CUSTOM_/d' "$T/agent"
HERMES_ENV="$T/agent" "$HERMES/check-env.sh" > "$T/env2.out" 2>&1 \
    && ok "complete file passes" || { fail "complete file passes"; sed 's/^/        /' "$T/env2.out"; }

echo "== kanban_dispatcher_check.sh"
# A home and a /proc made here and read instead of the real ones: a
# gateway (pid 4242) with the dispatcher lock on one of its descriptors,
# the way the kernel shows it, and a lock of its own on another file;
# and a chat (pid 4300) with "kanban daemon" in its prompt, which is no
# daemon.
K="$T/kanban-home"
P="$T/kanban-proc"
mkdir -p "$K/kanban" "$K/logs"
: > "$K/kanban/.dispatcher.lock"
: > "$K/kanban/other.lock"
lock_inode=$(stat -c %i "$K/kanban/.dispatcher.lock")
launcher='from hermes_cli.main import main'
flock='FLOCK  ADVISORY  WRITE'
opens() {  # opens <pid> <fd> <file> [lock]: a descriptor of a process, and the lock taken on it
    local inode
    inode=$(stat -c %i "$3")
    mkdir -p "$P/$1/fd" "$P/$1/fdinfo"
    ln -sfn "$3" "$P/$1/fd/$2"
    printf 'pos:\t0\nflags:\t02102002\nmnt_id:\t29\nino:\t%s\n' "$inode" > "$P/$1/fdinfo/$2"
    [ -n "${4:-}" ] || return 0
    printf 'lock:\t1: %s %s 08:01:%s 0 EOF\n' "$4" "$1" "$inode" >> "$P/$1/fdinfo/$2"
    printf '1: %s %s 08:01:%s 0 EOF\n' "$4" "$1" "$inode" >> "$P/locks"
}
healthy() {  # the fixture as a box where the dispatcher runs
    rm -rf "$P" "$K/ESTOP" "$K/logs/gateway.log"
    mkdir -p "$P/4242" "$P/4300"
    printf 'kanban:\n  dispatch_in_gateway: true\n' > "$K/config.yaml"
    printf 'python3\0-I\0-c\0%s\0gateway\0run\0' "$launcher" > "$P/4242/cmdline"
    printf 'python3\0-I\0-c\0%s\0chat\0-q\0is hermes kanban daemon --force deprecated\0' "$launcher" > "$P/4300/cmdline"
    printf 'PATH=/usr/bin\0HERMES_HOME=%s\0' "$K" > "$P/4242/environ"
    opens 4242 5 "$K/kanban/other.lock" "$flock"
    opens 4242 7 "$K/kanban/.dispatcher.lock" "$flock"
}
unlocked() {  # the same gateway without the dispatcher lock
    rm -f "$P/4242/fd/7" "$P/4242/fdinfo/7"
    sed -i "/:$lock_inode /d" "$P/locks"
}
logline() {  # logline <when> <level> <message>: a line of the gateway's log, <when> from now
    printf '%s,000 %s gateway.run: %s\n' "$(date -d "$1" '+%F %T')" "$2" "$3" >> "$K/logs/gateway.log"
}
dispatcher() {
    HERMES_HOME="$K" HERMES_CONFIG="$K/config.yaml" PROC_ROOT="$P" GATEWAY_PID="${GATEWAY_PID:-4242}" \
        GATEWAY_STARTED="${GATEWAY_STARTED:-}" \
        "$HERMES/scripts/kanban_dispatcher_check.sh" "$@" > "$T/kd.out" 2>&1
}
passes() {  # passes <description> <pattern> [option...]: exit 0 and one line
    if dispatcher "${@:3}" && [ "$(wc -l < "$T/kd.out")" -eq 1 ]; then
        expect "$1" "$2" "$T/kd.out"
    else
        fail "$1"; sed 's/^/        /' "$T/kd.out"
    fi
}
fails() {  # fails <description> <pattern> [option...]
    if dispatcher "${@:3}"; then
        fail "$1"; sed 's/^/        /' "$T/kd.out"
    else
        expect "$1" "$2" "$T/kd.out"
    fi
}

nothing_more='^kanban dispatcher: the gateway \(pid 4242\) holds the dispatcher lock$'
healthy
passes "a gateway holding the lock passes, in one line that says what was seen" "$nothing_more"
HERMES_HOME="$K/profiles/life" HERMES_CONFIG='' PROC_ROOT="$P" GATEWAY_PID=4242 \
    "$HERMES/scripts/kanban_dispatcher_check.sh" > "$T/kd-profile.out" 2>&1 \
    && ok "run from a profile's shell it still reads the root home" \
    || { fail "run from a profile's shell it still reads the root home"; sed 's/^/        /' "$T/kd-profile.out"; }
printf 'model:\n  default: x\n' > "$K/config.yaml"
passes "a config without the key means on, and says so" 'dispatch_in_gateway is not in the config'

# The config is what the next start reads, so off there fails even while
# the gateway that is up still holds the lock.
printf 'kanban:\n  dispatch_in_gateway: false\n' > "$K/config.yaml"
fails "off in the config fails" 'kanban\.dispatch_in_gateway is false'
printf 'kanban: [\n' > "$K/config.yaml"
fails "a config that does not parse fails" 'could not read the kanban settings'

# Off by the environment, both ways it can get there. In the unit, it is
# in the process's environment. Loaded by Hermes from its .env, it is
# not, and the gateway's log is the one place that says so.
healthy
unlocked
printf 'PATH=/usr/bin\0HERMES_KANBAN_DISPATCH_IN_GATEWAY=False\0' > "$P/4242/environ"
fails "off by the gateway's environment names the variable" \
    'started with HERMES_KANBAN_DISPATCH_IN_GATEWAY=false'
for off in 0 no off; do
    printf 'PATH=/usr/bin\0HERMES_KANBAN_DISPATCH_IN_GATEWAY=%s\0' "$off" > "$P/4242/environ"
    fails "and so does the value $off" "started with HERMES_KANBAN_DISPATCH_IN_GATEWAY=$off,"
done
healthy
printf 'PATH=/usr/bin\0HERMES_KANBAN_DISPATCH_IN_GATEWAY=1\0' > "$P/4242/environ"
passes "the variable set to on is not a problem" "$nothing_more"
healthy
unlocked
printf '%s\n' \
    '2026-12-01 08:00:00,000 INFO gateway.run: kanban dispatcher: holding singleton dispatcher lock (/x)' \
    '2026-12-02 09:00:00,123 INFO gateway.run: kanban dispatcher: disabled via HERMES_KANBAN_DISPATCH_IN_GATEWAY env' \
    > "$K/logs/gateway.log"
fails "a gateway that does not hold the lock fails" \
    'NOT running in the gateway \(pid 4242 does not hold .*/kanban/\.dispatcher\.lock\)'
expect "and the gateway log's last word on it is shown" \
    'starting it: 2026-12-02 09:00:00 kanban dispatcher: disabled via HERMES_KANBAN_DISPATCH_IN_GATEWAY env$' "$T/kd.out"
GATEWAY_STARTED='2026-12-02 08:59:30' fails "a line written since this gateway started is quoted as it is" \
    'starting it: 2026-12-02 09:00:00 kanban dispatcher: disabled via'
GATEWAY_STARTED='2026-12-03 10:00:00' fails "a line from an earlier start is marked as one" \
    'starting it, before this start: 2026-12-02 09:00:00 kanban dispatcher: disabled via'
# A restarted gateway serves the dashboard before it takes the lock.
healthy
unlocked
( sleep 1; opens 4242 7 "$K/kanban/.dispatcher.lock" "$flock" ) &
passes "a gateway that takes the lock a moment later passes when waited for" "$nothing_more" --wait 20
wait
passes "a wait written 08 is eight seconds" "$nothing_more" --wait 08
fails "an option it does not know is refused" '^usage: ' --wait soon

# The lock, exactly: this file, on a descriptor of the gateway's own, as
# an exclusive flock. /proc/locks alone knows a lock by its inode number,
# which a file on another filesystem can share.
healthy
unlocked
opens 4242 7 "$K/kanban/.dispatcher.lock"
fails "the lock file open and not locked fails" 'NOT running in the gateway'
opens 4242 7 "$K/kanban/.dispatcher.lock" 'POSIX  ADVISORY  WRITE'
fails "a lock on it that is not a flock fails" 'NOT running in the gateway'
healthy
unlocked
opens 4242 7 "$K/kanban/.dispatcher.lock" 'FLOCK  ADVISORY  READ '
fails "a shared flock on it fails" 'NOT running in the gateway'
healthy
unlocked
printf '9: %s 4242 00:2f:%s 0 EOF\n' "$flock" "$lock_inode" >> "$P/locks"
fails "a lock of the gateway's on another file with the same inode number fails" 'NOT running in the gateway'
for other in 4999 42 42424; do
    healthy
    unlocked
    opens "$other" 3 "$K/kanban/.dispatcher.lock" "$flock"
    fails "the lock in the hands of pid $other fails" \
        "pid $other holds the dispatcher lock, not the gateway \(pid 4242\)"
done
healthy
unlocked
printf '9: %s 4999 00:2f:%s 0 EOF\n' "$flock" "$lock_inode" >> "$P/locks"
fails "a process is not named as the holder for an inode number alone" 'NOT running in the gateway'
if grep -q 'pid 4999' "$T/kd.out"; then fail "and it is not named at all"; else ok "and it is not named at all"; fi
healthy
unlocked
GATEWAY_PID=0 fails "no gateway fails" 'the gateway is not running'

# The lock is not the loop: the gateway takes it before the loop starts
# and keeps it when the loop's task dies. Its log, from the line where
# it took the lock, has to show the loop starting and nothing against it.
looping() {  # the fixture with the log of a loop that started two hours ago
    healthy
    logline '-2 hours' INFO 'kanban dispatcher: holding singleton dispatcher lock (/x)'
    logline '-2 hours +5 seconds' INFO 'kanban dispatcher: embedded in gateway (interval=60.0s)'
}
died='Supervised task kanban_dispatcher_watcher died: AttributeError("no attribute strip")'
stuck='kanban dispatcher stuck: ready queue non-empty for 6 consecutive ticks but 0 workers spawned.'
looping
passes "a loop the log shows starting is reported with the time it started" \
    'lock; its log has the loop started at [0-9-]{10} [0-9:]{8}, no dead watcher since, and no stuck or failed tick in the last 10 minutes$'
logline '-1 hour' ERROR "$died"
fails "a task that died after taking the lock fails, with the line" \
    'died and the log has no new start after it, so nothing dispatches: [0-9-]{10} [0-9:]{8} Supervised task kanban_dispatcher_watcher died: AttributeError'
if grep -q 'loop started' "$T/kd.out"; then fail "and the loop is not called started"; else ok "and the loop is not called started"; fi
logline '-59 minutes' INFO 'kanban dispatcher: holding singleton dispatcher lock (/x)'
logline '-59 minutes +5 seconds' INFO 'kanban dispatcher: embedded in gateway (interval=60.0s)'
passes "a task that was started again after it died passes" 'its log has the loop started at '
healthy
logline '-1 hour' ERROR "$died"
fails "a death with the lock line rotated out of the log still fails" 'so nothing dispatches: .* died: AttributeError'
healthy
logline '-1 hour' INFO 'kanban dispatcher: holding singleton dispatcher lock (/x)'
fails "a lock taken an hour ago with no loop after it fails" \
    'the loop did not start: the gateway took the lock at [0-9-]{10} [0-9:]{8} and its log has no "embedded in gateway" line after it'
GATEWAY_STARTED="$(date -d '-10 minutes' '+%F %T')" \
    passes "unless that line is from before this gateway started" "$nothing_more"
healthy
logline 'now' INFO 'kanban dispatcher: holding singleton dispatcher lock (/x)'
passes "a lock taken a moment ago is a loop about to start" \
    'took the lock at [0-9-]{10} [0-9:]{8} and the loop has not logged its start yet$'
( sleep 1; logline 'now' INFO 'kanban dispatcher: embedded in gateway (interval=60.0s)' ) &
passes "and a wait lasts until the loop has started" 'its log has the loop started at ' --wait 20
wait
healthy
logline '-1 hour' INFO 'kanban dispatcher [default]: spawned=1 reclaimed=0 crashed=0 timed_out=0 promoted=0 auto_blocked=0'
passes "a log the lock line has rotated out of adds nothing" "$nothing_more"

looping
logline '-2 minutes' WARNING "$stuck"
fails "a stuck warning in the last minutes fails, with the line" \
    'reports the queue stuck: [0-9-]{10} [0-9:]{8} kanban dispatcher stuck: ready queue non-empty for 6'
if grep -q 'no stuck or failed tick' "$T/kd.out"; then
    fail "and the line above it does not say there was none"
else
    ok "and the line above it does not say there was none"
fi
logline '-1 minute' INFO 'kanban dispatcher [default]: spawned=1 reclaimed=0 crashed=0 timed_out=0 promoted=0 auto_blocked=0'
passes "a tick that spawned after the warning ends it" 'its log has the loop started at '
looping
logline '-3 minutes' ERROR 'kanban dispatcher: tick failed on board default'
logline '-2 minutes' ERROR 'kanban dispatcher: tick failed on board default'
logline '-1 minute' ERROR 'kanban dispatcher: unexpected watcher error'
fails "failed ticks in the last minutes fail, counted, with the last line" \
    'failed ticks in the gateway.s log, 3 in the last 10 minutes, the last: [0-9-]{10} [0-9:]{8} kanban dispatcher: unexpected watcher error$'
looping
logline '-30 minutes' WARNING "$stuck"
logline '-29 minutes' ERROR 'kanban dispatcher: tick failed on board default'
passes "a warning and a failed tick of half an hour ago are history" 'its log has the loop started at '
healthy
logline '-5 minutes' ERROR 'kanban dispatcher: tick failed on board default'
fails "a failed tick counts without the lock line too" 'failed ticks in the gateway.s log, 1 in the last 10 minutes'
GATEWAY_STARTED="$(date -d '-1 minute' '+%F %T')" \
    passes "but not one from before this gateway started" "$nothing_more"

# With no pid named the script asks systemd. Here a stand-in answers:
# no main process for the first second, as in the middle of a restart,
# and a start three hours ago, which makes the lock line older than it.
mkdir -p "$T/kd-bin"
printf '#!/bin/bash\ncase "$*" in\n  *MainPID*) cat "%s" ;;\n  *ExecMainStartTimestamp*--timestamp=unix*) echo "@%s" ;;\nesac\n' \
    "$T/kd-mainpid" "$(date -d '-3 hours' +%s)" > "$T/kd-bin/systemctl"
chmod +x "$T/kd-bin/systemctl"
healthy
logline '-4 hours' INFO 'kanban dispatcher: holding singleton dispatcher lock (/x)'
echo 0 > "$T/kd-mainpid"
( sleep 1; echo 4242 > "$T/kd-mainpid" ) &
if PATH="$T/kd-bin:$PATH" HERMES_HOME="$K" HERMES_CONFIG="$K/config.yaml" PROC_ROOT="$P" \
        "$HERMES/scripts/kanban_dispatcher_check.sh" --wait 20 > "$T/kd.out" 2>&1; then
    expect "a wait covers a gateway with no main process yet, and systemd's start time is used" \
        "$nothing_more" "$T/kd.out"
else
    fail "a wait covers a gateway with no main process yet, and systemd's start time is used"
    sed 's/^/        /' "$T/kd.out"
fi
wait

healthy
mkdir -p "$P/5000"
printf 'python3\0-I\0-c\0%s\0kanban\0daemon\0--force\0' "$launcher" > "$P/5000/cmdline"
fails "a standalone daemon beside the gateway fails, with its pid" \
    'standalone .hermes kanban daemon. is running \(pid 5000\).*kill 5000'
printf 'python3\0-I\0-c\0%s\0kanban\0--board\0house\0daemon\0--force\0' "$launcher" > "$P/5000/cmdline"
fails "a standalone daemon on a named board is seen too" 'is running \(pid 5000\)'
printf 'python3\0-I\0-c\0%s\0kanban\0--board=house\0daemon\0--interval\0005\0--force\0' "$launcher" > "$P/5000/cmdline"
fails "and with the board written --board=NAME" 'is running \(pid 5000\)'
printf 'python3\0-I\0-c\0%s\0kanban\0daemon\0--forc\0' "$launcher" > "$P/5000/cmdline"
fails "a shortened --force is still --force" 'is running \(pid 5000\)'
# Without --force the command prints its notice and is gone in two
# seconds, having dispatched nothing.
printf 'python3\0-I\0-c\0%s\0kanban\0daemon\0--interval\00060\0' "$launcher" > "$P/5000/cmdline"
passes "a daemon command without --force is on its way out, not a daemon" "$nothing_more"
printf 'python3\0-I\0-c\0%s\0kanban\0watch\0--force\0' "$launcher" > "$P/5000/cmdline"
passes "another kanban command is not a daemon" "$nothing_more"
printf 'vi\0kanban\0daemon\0--force\0' > "$P/5000/cmdline"
passes "nor is a command that is not hermes" "$nothing_more"

# Running, and starting nothing: a list that names nobody claims no
# task, and `hermes pause` or a spawn cap of zero holds every new one
# back.
healthy
printf 'kanban:\n  dispatch_in_gateway: true\n  dispatch_profiles:\n' > "$K/config.yaml"
fails "dispatch_profiles that names nobody fails" 'dispatch_profiles is set .* names no profile'
printf 'kanban:\n  dispatch_in_gateway: true\n  dispatch_profiles: [default, life]\n' > "$K/config.yaml"
passes "dispatch_profiles that names agents is reported" 'claims tasks only for default,life '
printf 'kanban:\n  dispatch_in_gateway: true\n  max_spawn: 0\n' > "$K/config.yaml"
passes "a spawn cap of zero is reported, not failed" 'kanban\.max_spawn is 0, so no task starts'
printf 'kanban:\n  dispatch_in_gateway: true\n  max_spawn: 3\n' > "$K/config.yaml"
passes "and a cap that lets tasks start is not mentioned" "$nothing_more"
healthy
: > "$K/ESTOP"
passes "a paused Hermes is reported, not failed" 'PAUSED by .hermes pause.'

echo "== service_health.sh"
# The heartbeat script whole, on the fixture above. Every command it
# asks about the box is replaced by one that answers "fine", so what is
# left to decide the outcome is the dispatcher check.
B="$T/health-bin"
mkdir -p "$B"
stand_in() {  # stand_in <name> <body>
    printf '#!/bin/bash\n%s\n' "$2" > "$B/$1"
    chmod +x "$B/$1"
}
# Firefly III runs on the host, and its old containers are stopped: a
# script that still asked Docker about them would fail here.
stand_in docker 'echo "[FAIL] docker was asked: $*"; exit 1'
stand_in systemctl 'case "$*" in *NRestarts*) echo 0 ;; esac'
stand_in curl 'case "$*" in *127.0.0.1:1080/health*) printf %s "${FIREFLY_CODE:-200}" ;; *) printf 200 ;; esac'
stand_in df 'printf "Use%%\n 10%%\n"'
stand_in hermes 'exit 0'
stand_in lemonade_health.sh 'exit 0'
stand_in fallback_check.sh 'echo "fallback chain: fine"'
# The iCloud keepalive check reads its state file from HERMES_HOME; a
# healthy one is part of what makes "everything answers" true.
mkdir -p "$K/cache"
printf '{"exit_code": 0, "web_session_exists": true, "web_authenticated": true}\n' \
    > "$K/cache/icloud-keepalive.json"
health() {
    printf 'kanban:\n  dispatch_in_gateway: %s\nmcp_servers:\n  one: {}\n' "$1" > "$K/config.yaml"
    PATH="$B:$PATH" HERMES_HOME="$K" HERMES_CONFIG="$K/config.yaml" PROC_ROOT="$P" GATEWAY_PID=4242 \
        LEMONADE_HEALTH="$B/lemonade_health.sh" FALLBACK_CHECK="$B/fallback_check.sh" \
        "$HERMES/scripts/service_health.sh" > "$T/health.out" 2>&1
}
healthy
if health true; then
    expect "the heartbeat passes on a box where everything answers" '^HEARTBEAT_OK$' "$T/health.out"
    expect "and the dispatcher check is one of its lines" \
        '^\[PASS\] kanban dispatcher: the gateway \(pid 4242\) holds the dispatcher lock$' "$T/health.out"
else
    fail "the heartbeat passes on a box where everything answers"; sed 's/^/        /' "$T/health.out"
fi
if health false; then
    fail "a dispatcher problem fails the heartbeat"; sed 's/^/        /' "$T/health.out"
else
    expect "a dispatcher problem fails the heartbeat" \
        '^\[FAIL\] kanban dispatcher: kanban\.dispatch_in_gateway is false' "$T/health.out"
    expect "and it is the only failure counted" '^Service health: FAIL \(1 issues\)$' "$T/health.out"
fi
if health true; then
    expect "Firefly III is asked for its health on the host" \
        '^\[PASS\] Firefly III answers on 127\.0\.0\.1:1080 ' "$T/health.out"
    if grep -q 'docker was asked' "$T/health.out"; then
        fail "and Docker is not asked about its stopped containers"; sed 's/^/        /' "$T/health.out"
    else
        ok "and Docker is not asked about its stopped containers"
    fi
else
    fail "Firefly III is asked for its health on the host"; sed 's/^/        /' "$T/health.out"
fi
if FIREFLY_CODE=502 health true; then
    fail "a Firefly III that does not answer fails the heartbeat"; sed 's/^/        /' "$T/health.out"
else
    expect "a Firefly III that does not answer fails the heartbeat" \
        '^\[FAIL\] Firefly III on 127\.0\.0\.1:1080 returned HTTP 502 ' "$T/health.out"
    expect "and it is the only failure counted" '^Service health: FAIL \(1 issues\)$' "$T/health.out"
fi
# The heartbeat can land in the half minute a restarted gateway takes
# to reach the dispatcher.
healthy
unlocked
( sleep 1; opens 4242 7 "$K/kanban/.dispatcher.lock" "$flock" ) &
if health true; then
    expect "the heartbeat waits for a gateway that is still starting" '^HEARTBEAT_OK$' "$T/health.out"
else
    fail "the heartbeat waits for a gateway that is still starting"; sed 's/^/        /' "$T/health.out"
fi
wait

# The keepalive check on its own: a state file saying the web session
# is down must fail the heartbeat, name the fix, and be the only
# failure counted.
printf '{"exit_code": 2}\n' > "$K/cache/icloud-keepalive.json"
if health true; then
    fail "the iCloud keepalive check fails on a dead web session"
else
    expect "it names the dead web session" '^\[FAIL\] iCloud keepalive: web session down' "$T/health.out"
    expect "and it is the only failure counted" '^Service health: FAIL \(1 issues\)$' "$T/health.out"
fi
printf '{"exit_code": 0, "web_session_exists": true, "web_authenticated": true}\n' \
    > "$K/cache/icloud-keepalive.json"

echo "== deploy.sh, the kanban dispatcher"
# deploy.sh needs an installed Hermes and does not run here. Its two
# calls of the check are cut out of it and run as they stand, against a
# check that says how it was called and fails when told to.
D="$T/deploy-cut"
mkdir -p "$D/scripts"
printf '#!/bin/bash\necho "kanban dispatcher: called with [$*]"\nexit "${CHECK_EXIT:-0}"\n' \
    > "$D/scripts/kanban_dispatcher_check.sh"
chmod +x "$D/scripts/kanban_dispatcher_check.sh"
verify() {  # verify <RESTART> <the check's exit code>: the verify phase's call, then the STATUS it leaves
    { printf 'set -euo pipefail\nSCRIPT_DIR=%q RESTART=%s STATUS=0\n' "$D" "$1"
      sed -n '/^dispatcher_wait=()$/,/^fi$/p' "$HERMES/deploy.sh"
      printf 'echo "STATUS=${STATUS}"\n'; } > "$D/verify.sh"
    CHECK_EXIT="$2" bash "$D/verify.sh" > "$T/dv.out" 2>&1 || true
}
verify true 0
expect "after a restart the deploy gives the dispatcher 90 seconds" '^    kanban dispatcher: called with \[--wait 90\]$' "$T/dv.out"
expect "and a passing check leaves the deploy's status alone" '^STATUS=0$' "$T/dv.out"
verify false 0
expect "with --no-restart it does not wait" '^    kanban dispatcher: called with \[\]$' "$T/dv.out"
verify true 1
expect "a failing check fails the deploy" '^STATUS=1$' "$T/dv.out"
{ printf 'set -euo pipefail\nSCRIPT_DIR=%q\n' "$D"
  sed -n '/==> Kanban dispatcher, as it is now/,/==> Dry run complete/p' "$HERMES/deploy.sh"; } > "$D/dry-run.sh"
CHECK_EXIT=1 bash "$D/dry-run.sh" > "$T/dd.out" 2>&1 || true
expect "the dry run shows the dispatcher as it is" '^    kanban dispatcher: called with \[\]$' "$T/dd.out"
expect "and goes on to its end when the check fails" '^==> Dry run complete' "$T/dd.out"

echo "== SSH fleet coverage: gateway_fleet_check.sh"
# Stubs stand in for `hermes`; each prints canned `gateway list` output.
A_GW="$T/gw-bin-A"; mkdir -p "$A_GW"
B_GW="$T/gw-bin-B"; mkdir -p "$B_GW"
C_GW="$T/gw-bin-C"; mkdir -p "$C_GW"
D_GW="$T/gw-bin-D"; mkdir -p "$D_GW"
cat > "$A_GW/hermes" <<'EOF'
#!/bin/bash
printf '%s\n' "Gateways:"
printf '%s\n' "  ✓ default (current)        — PID 4242"
printf '%s\n' "  ✓ coder                    — PID 4242"
printf '%s\n' "  ✓ homelab                  — PID 4242"
printf '%s\n' "  ✓ life                     — PID 4242"
EOF
cat > "$B_GW/hermes" <<'EOF'
#!/bin/bash
printf '%s\n' "Gateways:"
printf '%s\n' "  ✓ default (current)        — PID 4242"
printf '%s\n' "  ✓ coder                    — PID 4242"
printf '%s\n' "  ✗ homelab                  — not served"
printf '%s\n' "  ✓ life                     — PID 4242"
EOF
cat > "$C_GW/hermes" <<'EOF'
#!/bin/bash
printf '%s\n' "Gateways:"
printf '%s\n' "  ✓ default (current)        — PID 4242"
printf '%s\n' "  ✓ coder                    — PID 4242"
printf '%s\n' "  ✓ homelab                  — PID 4242"
EOF
cat > "$D_GW/hermes" <<'EOF'
#!/bin/bash
exit 1
EOF
chmod +x "$A_GW/hermes" "$B_GW/hermes" "$C_GW/hermes" "$D_GW/hermes"

run_check() {  # $1 = stub bin dir; prints to $T/gw.out; returns exit code
    PATH="$1:$PATH" "$HERMES/scripts/gateway_fleet_check.sh" default coder homelab life > "$T/gw.out" 2>&1; }

# A: all served -> exit 0, one [PASS] per profile, no [FAIL].
if run_check "$A_GW"; then rc=0; else rc=$?; fi
[ "$rc" -eq 0 ] || fail "A: expected exit 0, got $rc"
expect "A: default passes" '^\[PASS\] gateway serves default' "$T/gw.out"
expect "A: coder passes" '^\[PASS\] gateway serves coder' "$T/gw.out"
expect "A: homelab passes" '^\[PASS\] gateway serves homelab' "$T/gw.out"
expect "A: life passes" '^\[PASS\] gateway serves life' "$T/gw.out"
if grep -q '^\[FAIL\]' "$T/gw.out"; then fail "A: unexpected [FAIL] line"; else ok "A: no [FAIL] lines"; fi

# B: homelab unserved -> exit 1, a [FAIL] naming homelab, the other three pass.
if run_check "$B_GW"; then rc=0; else rc=$?; fi
[ "$rc" -eq 1 ] || fail "B: expected exit 1, got $rc"
expect "B: homelab fails" '^\[FAIL\] homelab: not served by the running gateway -- SSH' "$T/gw.out"
expect "B: default still passes" '^\[PASS\] gateway serves default' "$T/gw.out"
expect "B: coder still passes" '^\[PASS\] gateway serves coder' "$T/gw.out"
expect "B: life still passes" '^\[PASS\] gateway serves life' "$T/gw.out"

# C: life absent -> exit 1, a [FAIL] naming life.
if run_check "$C_GW"; then rc=0; else rc=$?; fi
[ "$rc" -eq 1 ] || fail "C: expected exit 1, got $rc"
expect "C: life fails" '^\[FAIL\] life: not served by the running gateway -- SSH' "$T/gw.out"

# D: the gateway list command itself fails -> exit 1, exactly four [FAIL] lines.
if run_check "$D_GW"; then rc=0; else rc=$?; fi
[ "$rc" -eq 1 ] || fail "D: expected exit 1, got $rc"
n=$(grep -c '^\[FAIL\]' "$T/gw.out" || true)
[ "$n" -eq 4 ] || fail "D: expected 4 [FAIL] lines, got $n"

# Deploy-block extraction (pattern precedent: the dry-run.sh extraction at
# the very end of tests/run.sh). With gw-bin-A on PATH the block yields
# STATUS=0; with gw-bin-B it yields STATUS=1 (fleet_names reads the repo's
# real models.yaml and yields coder/homelab/life -- no stub needed there).
{ printf 'set -euo pipefail\nSCRIPT_DIR=%q\nSTATUS=0\n' "$HERMES"
  sed -n '/^fleet_names()/,/^}/p' "$HERMES/deploy.sh"
  sed -n '/# SSH fleet coverage/,/^fi$/p' "$HERMES/deploy.sh"
  printf 'echo "STATUS=$STATUS"\n'; } > "$T/block.sh"
PATH="$A_GW:$PATH" bash "$T/block.sh" > "$T/block.out" 2>&1 || true
grep -q 'gateway serves the fleet:' "$T/block.out" || fail "block: missing fleet banner"
tail -1 "$T/block.out" | grep -q '^STATUS=0$' || fail "block A: expected STATUS=0, got: $(tail -1 "$T/block.out")"
PATH="$B_GW:$PATH" bash "$T/block.sh" > "$T/block.out" 2>&1 || true
tail -1 "$T/block.out" | grep -q '^STATUS=1$' || fail "block B: expected STATUS=1, got: $(tail -1 "$T/block.out")"

if [ "$FAILED" -ne 0 ]; then echo "tests: FAILED"; exit 1; fi
echo "tests: OK"
