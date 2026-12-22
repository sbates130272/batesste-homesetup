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
# The plugin's one pure function, with the LLM call stubbed out. HOME is
# the scratch directory so nothing under ~/.hermes is read or written.
HOME="$T" python3 -B - "$HERMES/plugins/session-title-clamp/main.py" <<'PY' > "$T/clamp.out" 2>&1 || true
import importlib.util, sys, types
sys.modules.setdefault("requests", types.ModuleType("requests"))
spec = importlib.util.spec_from_file_location("clamp", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
long_words = "infrastructure reconciliation troubleshooting"
cases = {
    "three long words": long_words,
    "short words": "zot retention policy",
    "one very long word": "x" * 60,
    "llm gave nothing": None,
    "llm answered with a bullet": "- zot retention policy",
}
results = {}
for name, answer in cases.items():
    m.get_llm_title = lambda title, home=None, answer=answer: answer
    results[name] = m.clamp_title("Can you take a look at the " + long_words + " problem")

# Every agent has its own home, and Hermes says which one a call is for.
# The hook has to ask, and act on that home, not on ~/.hermes.
import pathlib
root = pathlib.Path("/srv/hermes-home")
fake = types.ModuleType("hermes_constants")
fake.get_hermes_home = lambda: root / "profiles" / "coder"
sys.modules["hermes_constants"] = fake
in_profile = m.hermes_home()
fake.get_hermes_home = lambda: root
in_default = m.hermes_home()
checks = {
    "the hook asks Hermes which agent's home it is in":
        in_profile == root / "profiles" / "coder" and in_default == root,
    "a profile's sessions are renamed with -p <name>":
        m.profile_args(in_profile) == ["-p", "coder"],
    "the default agent's are renamed with -p default, never a bare hermes":
        m.profile_args(in_default) == ["-p", "default"],
    "each agent keeps its own record of clamped sessions":
        m.clamped_sessions(in_profile) is not m.clamped_sessions(in_default),
}
for name, passed in checks.items():
    print(("ok    " if passed else "FAIL  ") + name)

# The whole hook, against a scratch profile home: a session with a long
# title in that profile's own state.db, the rename command captured.
import json, os, sqlite3
home = pathlib.Path(os.environ["HOME"]) / "fleet" / "profiles" / "coder"
(home / "logs").mkdir(parents=True)
db = sqlite3.connect(home / "state.db")
db.execute("create table sessions (id text primary key, title text)")
db.execute("insert into sessions values ('s1', 'Review the repository code and explain the deploy')")
db.commit(); db.close()
# Hermes keeps the home in a context-local, and so does this stand-in: a
# thread started with threading.Thread begins in a fresh context and sees
# the default agent's home, exactly as it would in the gateway. A hook
# that asked for the home from inside its worker would get the wrong one.
import contextvars
bound = contextvars.ContextVar("hermes_home", default=root)
fake.get_hermes_home = lambda: bound.get()

def start_as(agent_home, **kw):
    ctx = contextvars.copy_context()
    ctx.run(bound.set, agent_home)
    ctx.run(m.on_session_start, **kw)

ran, llm_homes = [], []
m.subprocess.run = lambda cmd, **kw: (ran.append(cmd), types.SimpleNamespace(returncode=0))[1]
m.time.sleep = lambda s: None
m.get_llm_title = lambda title, home=None: (llm_homes.append(home), "repository deploy review")[1]
threads = []
real_thread = m.threading.Thread
m.threading.Thread = lambda **kw: (threads.append(real_thread(**kw)), threads[-1])[1]
start_as(home, session_id="s1", model="x", platform="gateway")
for t in threads:
    t.join(10)
start_as(home, session_id="s1")                # a second start of a clamped session does nothing
# An agent whose state.db cannot be read: the worker gives up quietly.
start_as(home.parent / "nowhere", session_id="s2")
for t in threads:
    t.join(10)
cmd = ran[0] if ran else []
checks = {
    "the title is read from that agent's own state.db, and renamed there":
        cmd[:5] == ["hermes", "-p", "coder", "sessions", "rename"] and cmd[5] == "s1",
    "the worker carries that agent's home to the model call": llm_homes == [home],
    "the new title is the clamped one":
        len(cmd) == 7 and cmd[6].startswith("repository-deploy-review-") and len(cmd[6]) <= 28,
    "the session is recorded as done in that agent's home":
        json.loads((home / "session-title-clamp.json").read_text()) == ["s1"],
    "a clamped session is not renamed twice": len(ran) == 1 and len(threads) == 2,
    "an unreadable state.db renames nothing and leaves nothing in flight":
        len(ran) == 1 and not m.in_flight,
    "every clamped title fits 28 characters": all(len(r) <= 28 for r in results.values()),
    "every clamped title carries the suffix": all(m.CLAMPED_RE.match(r) for r in results.values()),
    "no clamped title starts with a dash": not any(r.startswith("-") for r in results.values()),
    "three short words are all kept": results["short words"].startswith("zot-retention-policy-"),
    "long words are dropped from the end": results["three long words"].startswith("infrastructure-"),
    "a clamped title is recognised": m.is_clamped(results["short words"]),
    "an ordinary title is not": not m.is_clamped("Daily Homelab Health Check"),
}
for name, passed in checks.items():
    print(("ok    " if passed else "FAIL  ") + name)
PY
cat "$T/clamp.out"
grep -q '^FAIL\|Traceback' "$T/clamp.out" && FAILED=1
[ -s "$T/clamp.out" ] || fail "title clamp assertions ran"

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
}
for name, passed in checks.items():
    print(("ok    " if passed else "FAIL  ") + name)
PY
cat "$T/fassert.out"
grep -q '^FAIL\|Traceback' "$T/fassert.out" && FAILED=1
[ -s "$T/fassert.out" ] || fail "fleet assertions ran"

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

echo "== check-env.sh"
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
printf 'FIREFLY_API_TOKEN=x\nAPI_SERVER_KEY=x\nWHATSAPP_HOME_CHANNEL=x\n' >> "$T/agent"
sed -i '/^HERMES_CUSTOM_/d' "$T/agent"
HERMES_ENV="$T/agent" "$HERMES/check-env.sh" > "$T/env2.out" 2>&1 \
    && ok "complete file passes" || { fail "complete file passes"; sed 's/^/        /' "$T/env2.out"; }

echo
if [ "$FAILED" -ne 0 ]; then echo "tests: FAILED"; exit 1; fi
echo "tests: OK"
