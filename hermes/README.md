# hermes

The [Hermes Agent](https://github.com/NousResearch/hermes-agent) running on
`snoc-beelink`, wired to the Lemonade server on `snoc-strix` for all
text inference, speech-to-text, text-to-speech and image generation.
Nothing on that path leaves the tailnet. The two real-time voice plugins
are the exception, and it is a large one: both send live audio to a
cloud model. See [Real-time voice](#real-time-voice).

Hermes owns its own installation — the installer creates `~/.hermes`,
`hermes update` rewrites `config.yaml`, and it generates its own systemd
units. So this folder is not a copy of the install. It holds the handful
of decisions that would otherwise be lost on the next update:

| File | What it pins |
| --- | --- |
| [`models.yaml`](./models.yaml) | Which models serve which role, and why |
| [`mcp.yaml`](./mcp.yaml) | The whole set of MCP servers, and their credential references |
| [`approvals.yaml`](./approvals.yaml) | The whole permanent approval allowlist |
| [`voice.yaml`](./voice.yaml) | Which STT and TTS providers, and why not the obvious one |
| [`apply-model-config.py`](./apply-model-config.py) | Merges those into `~/.hermes/config.yaml` and any profiles |
| [`sync-secrets.sh`](./sync-secrets.sh) | Projects `LEMONADE_API_KEY` and the GitHub PAT from the dotfiles into `~/.hermes/.env`, and keeps the profiles' copies and the Firefly token file in step |
| [`computer-use.yaml`](./computer-use.yaml) | The `computer_use` toolset and the Bot Screen it acts on |
| [`gateway.yaml`](./gateway.yaml) | The Webapp listener and the WhatsApp bridge port |
| [`sessions.yaml`](./sessions.yaml) | That Hermes does not delete old sessions by age |
| [`plugins.yaml`](./plugins.yaml), [`check-plugins.py`](./check-plugins.py) | Which plugins each agent has to have enabled, and the check that every agent still does |
| [`agents.yaml`](./agents.yaml), [`apply-agents.py`](./apply-agents.py), [`agent-icons/`](./agent-icons/) | What each agent is for and is called, and the picture a new one starts with |
| [`env.manifest`](./env.manifest), [`check-env.sh`](./check-env.sh) | Which variables `~/.hermes/.env` must hold, checked by name |
| [`tests/`](./tests/) | The scripts above run against fixtures, offline; CI runs the same |
| [`scripts/`](./scripts/) | The health checks the agent runs on a schedule |
| [`plugins/session-title-clamp/`](./plugins/session-title-clamp/) | The plugin that shortens a long session title (see [Titles](#titles)); the repo copy is the source of truth, `deploy.sh` installs it for every agent |
| [`deploy.sh`](./deploy.sh) | Re-asserts all of the above, idempotently |

```bash
./deploy.sh --dry-run   # show what would change
./deploy.sh             # apply, restart, verify
```

Run it after `hermes update`, after a Lemonade key rotation, and after
editing `models.yaml` or `mcp.yaml`.

**Do not skip the dry run after an update.** On 2026-12-05 a config
rewrite on the way to schema v56 dropped `mcp_servers`,
`fallback_providers`, the `kanban` profile keys and the context cap from
`~/.hermes/config.yaml` without a word, and nothing noticed for two days
because nothing was run. Everything it dropped was still in this folder.

## What a deploy will not do to `~/.hermes`

The deploy writes into an install it does not own, so it is held to a
few rules, and `tests/run.sh` checks the ones that can be checked
offline:

- **It merges, it does not rebuild.** Only keys an overlay names are
  touched. A live `config.yaml` that is empty or does not parse is left
  exactly as found and the deploy stops: merging into nothing would
  write back a file holding this folder's keys and none of Hermes' own.
- **It drops nothing it does not own.** An apply that would remove a
  top-level key, or a plugin from `plugins.enabled`, refuses to write.
  What it does own, it owns whole: `mcp_servers` is replaced, and so is
  every list an overlay names, because a merge replaces a list rather
  than adding to it: `command_allowlist`, `toolsets`,
  `fallback_providers`, and the delegation chain and routes. A server,
  an "always" approval or a route added on the box and not in this
  folder is gone after the next deploy, and the dry run shows it going.
- **It does not write over a save it did not see.** If `config.yaml`
  changes between the read and the write, nothing is written.
- **Everything it replaces is kept.** `config.yaml` and `.env` go to
  `~/.hermes/backups/config/`; a workspace script or plugin file that
  differs from the repo copy goes to `~/.hermes/backups/deploy/<time>/`
  before it is overwritten.

None of that protects a setting this folder does not carry, and none of
it stops another writer. On 2026-12-20 an agent session running on the
fallback model set out to add a provider to the live config by hand.
Hermes' file tools refused ("Agent cannot modify security-sensitive
configuration with file tools"), so it used shell commands instead, and
within two minutes had cut the file off after the providers block.
Nothing rebuilt what was lost. Hermes kept five copies of the broken
file as `config.yaml.corrupt.*`, and the file that was left had no
`plugins` section and none of sixteen other top-level sections
(`timezone`, `sessions`, `terminal`, `skills` and others). The plugins
this folder declared at the time came back at the next apply. The rest
did not, because nothing here names them. They were put back by hand on
2026-12-21 from the last full copy, which is kept as
`~/.hermes/backups/keep/config.yaml.before-2026-12-20-truncation`.

## Plugins

For a plugin installed from the catalog or from this folder,
`plugins.enabled` in a config file is the only thing that makes it load,
and a name that goes missing from it goes missing silently.
[`plugins.yaml`](./plugins.yaml) is the record of what should be there:
every plugin this deployment depends on, which agents need it, where it
comes from, and why the ones left off are left off.

Each agent has its own plugins. The default agent loads from
`~/.hermes/plugins/` and its own `plugins.enabled`; each fleet profile
loads from `~/.hermes/profiles/<name>/plugins/` and its own list. A plugin
on the default agent is not on Coder, Homelab or Life unless
`plugins.yaml` gives it `profiles: all`, which today is Memory Wiki, the
title hook and the mobile connector.

The agents are the default one and the profiles
[`models.yaml`](./models.yaml) names under `profile_overrides`, once they
are provisioned. Those are the ones the apply writes to, so they are the
ones that get plugins and are checked. A profile directory `models.yaml`
does not name is reported once and otherwise left alone.

The apply adds missing names and never removes one. `deploy.sh` copies
the plugins whose source is in this folder into every agent that needs
them, and then runs [`check-plugins.py`](./check-plugins.py), dry runs
included:

```bash
./check-plugins.py          # read-only, any time
```

For each agent it prints the plugins it found installed and enabled, by
name. It fails when a needed plugin is not installed, is not in
`plugins.enabled`, or is in `plugins.disabled` (which wins over enabled),
and says what puts each right. Run by `deploy.sh`, which hands it each
agent's `hermes plugins list --json`, it also fails when Hermes itself
does not report the plugin as enabled or has recalled it from the
catalog; run by hand it works from the files alone. It warns about a plugin that is enabled on an agent but that
`plugins.yaml` does not give to that agent, because nothing would bring
that one back. A catalog plugin at a different revision than the one
recorded is only noted: Hermes updates catalog plugins by itself.

Two things it cannot see:

- **Whether a page is switched on in the browser.** The web app keeps
  the on/off choice for each of its own plugin pages in that browser's
  storage, and Memory Wiki's page ships switched off. It has to be
  turned on once per browser, in the web app's settings under Plugins.
  No deploy can do that.
- **Plugin settings.** `plugins.entries` is not carried here.

## Sessions

### Titles

Hermes names a session twice. As the first turn starts it writes a
placeholder: the first line of the opening message, cut at 48
characters. Then one call to the title model
(`auxiliary.title_generation`) produces a title of three to seven
words, which replaces the placeholder during that turn or just after
it. Each title is stored with where it came from, `title_source`:
`derived` for the placeholder, `llm` for the model's, `user` for one
somebody typed. The model's title replaces the placeholder, once, and
nothing Hermes writes by itself replaces a `user` title.

The [`session-title-clamp`](./plugins/session-title-clamp/) plugin
shortens the model's title a little, and does nothing else:

- A model title of at most 5 words and 40 characters is left exactly as
  Hermes wrote it. No rename happens at all.
- A longer one is cut to its first words, as many as fit both limits. A
  cut never ends on a small word (`to`, `the`, `and`, `of`, `for`, `in`,
  `a`, `with` and a few more like them) or on punctuation. The words,
  their capitals and the spaces between them are Hermes' own, and no
  model is asked.
- Titles are unique in an agent's store, and Hermes refuses a rename to
  one that is taken (`Title '...' is already in use by session ...`).
  Only then does the plugin add a number, the way Hermes numbers a taken
  title itself: `#2`, or one past the highest in use. Where the number
  would run past 40 characters, a shorter cut is tried first.
- A title with no clean cut is left as Hermes wrote it: one whose
  second word is a path too long to keep, say, where the cut would leave
  a single word.
- A title typed by hand in the few seconds between Hermes storing its
  own and the plugin's rename landing is overwritten by the cut. The
  rename goes through `hermes sessions rename`, which cannot check what
  it replaces. After that one rename the plugin never touches the chat
  again.

It leaves alone:

- **The placeholder.** A rename can only be stored as `user`, and Hermes
  never replaces a `user` title with its own. Until December 2026 this
  plugin renamed whatever title it found within 30 seconds of the first
  turn, which was nearly always the placeholder, to three lowercase
  words and a random number. That shut the model's title out for good,
  and it is where names such as `can-you-look-508` came from.
- **A title typed by hand**, in the dashboard, with `/title` or with
  `hermes sessions rename`.
- **Sessions that are not conversations**, told by the `source` Hermes
  stores for each: `cron`, `subagent`, `api_server` (the voice line,
  which its bridge names), `webhook`, `kanban`, `acp`, `oneshot` and
  `tool`.

Hermes has no hook for "a title was stored". The plugin listens for the
one that fires when the title model has answered, `post_auxiliary_call`,
which carries the id of the session whose turn asked. It then reads
that session's row twice a second, for up to 30 seconds, until the
model's title is there; storing it is the next thing Hermes does. If
none arrives in that time, because Hermes turned the answer down, the
plugin writes one line to
`logs/session-title-clamp-debug.log` in that agent's home and the
session keeps its placeholder. Hermes tries again on the second and
third message of a chat, and each try reaches the plugin the same way.
A prompt rebuild in a continuing chat (a model switch, a changed working
directory) does not reach it at all.

The store cannot tell a title the plugin wrote from one the owner
typed, since both are `user`. So the plugin keeps the ids it renamed in
`session-title-clamp.json` in each agent's home, and its log has a line
for every title it cut.

Titles that were there before this are not rewritten. A session named
`can-you-look-508` keeps that name until somebody renames it.

### Nothing is deleted by age

Hermes can delete old sessions by itself. With `sessions.auto_prune`
true the gateway, about once a day, permanently deletes every ended
session that has been idle for `sessions.retention_days`, archived ones
included. Only a pinned session is kept. The default agent had that on,
at 90 days, until the owner switched it off on 2026-12-22. Memory Wiki's
pages and daily logs are built from session history, so a session that
is deleted is gone from there too.

[`sessions.yaml`](./sessions.yaml) declares `sessions.auto_prune: false`,
so that an apply puts it back after a config rewrite, or anything else,
switches it on. It declares nothing more:

- The other `sessions` keys in the live config do nothing while it is
  off, and are left as they are.
- `sessions.auto_archive` is deliberately not declared. The owner left
  it off, and it is the key the dashboard's "Archive after" control
  writes. A value in this folder would overwrite that control's setting
  on every deploy.
- It is for the default agent only. Coder, Homelab and Life have no
  `sessions` block, off is Hermes' default, and the apply does not push
  the key down to a profile. Hermes asks an agent with no `auto_prune`
  key once, when the disk holding its `state.db` runs low, whether to
  switch it on. Short of an edit to that agent's config, by hand or in
  the dashboard, that question is the only way it comes on for a profile.

With it off a session goes only when somebody deletes it: `hermes
sessions delete`, `hermes sessions prune`, or the dashboard.

The end-to-end check under [Health checks](#health-checks), `hermes -z`,
stores one session for every run, with the source `oneshot`. Hermes
leaves those out of its session lists unless asked for them. The check
is kept as it is, because none that stores nothing sends a turn through
Hermes itself.

## Agents

Each agent has a description, a name and a look. Hermes keeps them in
the agent's own home, in `profile.yaml` and `assets/avatar.png`, and
`hermes profile create` writes neither, so a rebuilt machine came back
with agents that had none of the three.
[`agents.yaml`](./agents.yaml) declares them and
[`apply-agents.py`](./apply-agents.py) writes them, on every deploy and
by hand:

```bash
./apply-agents.py --dry-run   # one line per change, nothing written
./apply-agents.py --check     # read-only, any time
```

It merges, as the config apply does: only the keys `agents.yaml` stands
for are touched, a `profile.yaml` that does not parse stops the run
before anything is written, and the previous version of each file it
replaces goes to `backups/config/` in that agent's home. Hermes reads
`profile.yaml` again when the file's time, size or inode changes, so
none of this needs a restart, and a deploy made only for `agents.yaml`
can use `--no-restart`.

**The descriptions and display names are this folder's.** A description
is prompt text, not a label. The kanban decomposer reads all of it to
choose who gets a task, and every Bot Chat lists each teammate on one
line that is cut at 160 characters. Coder's old description was 295
characters, so that line carried the first half of it. The apply counts
the line the way Hermes builds it and refuses a description that would
be cut. A description or a display name changed in an app is replaced
by the next deploy, and the last check of a deploy fails if one differs.

**The look is only seeded.** It is a tint and a picture, drawn for
these four agents. A picture, because it is the one look that Hermex,
both shells of the Webapp and the desktop app all show (round in one,
a rounded square in another): a shape shows in Hermex and the Classic
shell only, and the artwork that ships with the Webapp not in Hermex.
A deploy writes the look for an agent that has none of its own and
leaves alone one that was changed in an app, in a line that says so.
One command puts this folder's look back over whatever is there:

```bash
./apply-agents.py --icons force
```

The pictures are the SVG files in [`agent-icons/`](./agent-icons/),
each rendered to a 256x256 PNG that is committed, so a deploy needs no
browser. After editing one, render them again and look at the result:

```bash
./agent-icons/render.sh       # needs google-chrome
./apply-agents.py --icons force
```

The second command is needed because a deploy cannot tell the old
picture on the box from one chosen in an app, and leaves it alone.

A Webapp tab fetches a picture it does not have within a few seconds
and keeps one it already has until it is reloaded. Hermex fetches again
when the look's revision number moves, which is why every write of the
look raises it.

Two things in the apps put an old description back, and the check is
what notices:

- **The Kanban panel's "Auto" button** replaces a description with a
  generated one, whatever was there.
- **An Edit-agent dialog left open** in the Webapp or the desktop app
  holds the text it opened with and sends it back when it is saved.
  Hermex's editor does the same if the description was edited there.
  Close them before a deploy that changes a description.

## Installing from nothing

`deploy.sh` assumes an installed Hermes and stops if `~/.hermes` is
missing. What has to exist before it runs, in order:

1. **Hermes itself**, from the upstream installer. It creates
   `~/.hermes`, the launcher in `~/.local/bin`, and the
   `hermes-gateway` user unit. `loginctl enable-linger batesste` once,
   so the unit starts at boot.
2. **Node 22 from NodeSource**, for the WhatsApp bridge. See
   [the trap](#it-needs-node-and-the-install-has-a-trap).
3. **WhatsApp pairing** (`hermes whatsapp`), then the home channel
   ([it is not derived](#the-home-channel-is-not-derived)).
4. **The `firefly` MCP server**: its script and a venv built from its
   `requirements.txt`, under `~/.hermes/workspace/mcp/`.
5. **The catalog plugins** [`plugins.yaml`](./plugins.yaml) declares.
   Enabling is not installing: each one is installed with
   `hermes -p <agent> plugins install <catalog name> --enable --yes-deps`
   (`-p default` for the main agent), once for every agent that needs
   it, and `plugins.yaml` gives the catalog name and the revision last
   reviewed. `./check-plugins.py` prints the exact command for any that
   is missing.

6. **The dashboard login**: `dashboard.basic_auth` in `config.yaml`.
   See [Resetting the dashboard password](#resetting-the-dashboard-password).
7. **The hand-placed credentials** [`env.manifest`](./env.manifest)
   lists, in `~/.hermes/.env`.
8. `./deploy.sh`, which does the rest and says what is still missing.

**That list is not the whole agent, and this is the gap that matters.**
The custom skills under `~/.hermes/skills/custom/`, `SOUL.md`, the
scheduled jobs, the memory files, the `firefly` server's own source and
the scripts the jobs call exist only on this box and in `hermes backup`
archives. They are not here because this repository is public and they
are not: finances, family, calendars. A rebuild is therefore "restore
the latest backup, then `./deploy.sh`", and the weekly off-site backup
is [currently disabled](#backups). Until one of those two changes,
losing this disk loses them.

## MCP servers

`mcp.yaml` is the source of truth for the entire `mcp_servers:` map, and
`apply-model-config.py` **replaces** that key rather than merging into it.
That asymmetry is deliberate: a merge can only ever add a server, which is
why two servers that had never once started survived every apply until
September 2026. Deleting a server here deletes it there.

| Server | Transport | Tools |
| --- | --- | --- |
| `github` | GitHub's hosted endpoint over HTTPS | 8: search, file reads, issue and PR read/write |
| `firefly` | local script, its own venv | 8: Firefly reads, Google Drive, Apple Calendar |
| `homeassistant` | Home Assistant on this host, loopback | whatever its Expose page allows; no include list |
| `lemonade` | Lemonade on snoc-strix, over the tailnet | all of them, no include list |

Credentials are `${VAR}` references resolved from `~/.hermes/.env` at load
time, never inline. An unset variable keeps the literal placeholder and
fails as an auth error, which is louder than running unauthenticated.

`firefly` runs out of its own venv under `~/.hermes/workspace/mcp/`, not
the Hermes venv it used to share. A `hermes update` that moved `mcp` to
2.0 broke it at import — sharing a venv with Hermes makes Hermes'
dependency churn this server's problem. `create_calendar_event` is its
only write, and it is refused without an explicit confirmation argument
— the same rule the `apple-calendar` skill states, so it is guarded in
two places.

**No MCP server here may depend on Node.** The old reason for this rule
— there is no Node on this box — stopped being true on 2026-09-21, when
the WhatsApp bridge forced an install (see [The WhatsApp
bridge](#the-whatsapp-bridge)). The rule stays anyway, on the evidence
that produced it: both retired servers were `command: npx`, and Hermes
parked them at every startup for months without ever failing loudly —
`hermes mcp list` reported them `✓ enabled` throughout, because that
column reflects the config, not a connection. `hermes mcp test <name>` is
the one that actually connects.

Node's arrival makes that failure mode *harder* to spot, not easier: an
`npx` server will now get far enough to look alive. Nothing here has been
reintroduced on that basis.

`service_health.sh` runs `hermes mcp test` against every server in the
live config, so a server that stops connecting fails the daily check
instead of sitting broken behind `✓ enabled`.

This section used to warn that `hermes mcp test` fails on TLS from an
interactive shell because a corporate proxy intercepts there. That is
not true of this box: on 2026-12-10 all four servers tested clean from a
terminal with nothing cleared.

## Approvals

`approvals.yaml` owns `command_allowlist` the same way `mcp.yaml` owns
`mcp_servers` — it is a list, `deep_merge` replaces lists, so the file is
the whole key and deleting an entry here deletes it there.

**An "always" answered at a prompt is now temporary.** It writes the key
into `~/.hermes/config.yaml`, and the next `./deploy.sh` overwrites it.
Add it here as well, or it goes away.

That asymmetry is deliberate and it is the same lesson as the two dead
`npx` MCP servers: `command_allowlist` lives in a file `hermes update`
rewrites, so a grant that only lives there is a grant with an expiry date
nobody wrote down. `cua:click:background` was already in exactly that
state when this file was written.

The bulk of the list is the `computer_use` desktop actions. Hermes gates
every click, keystroke and drag through the same approval path as a
dangerous shell command, and — contrary to what this repo claimed until
September 2026 — cua-driver's `permission_mode` has nothing to do with
it. Those entries were written when the desktop was a container. It is
now the bot's own screen on the host, so each is a standing approval with
nothing behind it; [`approvals.yaml`](./approvals.yaml) says so where the
entries are, and [Computer use](#computer-use) has the rest.

## Processes and ports

Hermes runs as one **user** unit under a lingering session (`Linger=yes`
for `batesste`), not a system unit. It will not show up in a `systemctl
status` sweep and needs `--user` on every command.

| What | Listens on | Reached via |
| --- | --- | --- |
| `hermes-gateway.service`, API server | `127.0.0.1:8642` | this host only, bearer key |
| `hermes-gateway.service`, dashboard | `127.0.0.1:9119` | `svc:hermes` (`https://hermes.fold-leaffish.ts.net`), then `dashboard.basic_auth` |
| Bot Screen (Xvnc + Xfce, child of the gateway) | a Unix socket under `~/.hermes/bot-desktop/` | the dashboard and Hermex only |
| WhatsApp bridge (child of the gateway) | `127.0.0.1:3020` | the gateway only |

The gateway does the messaging-platform work (WhatsApp is the only
platform configured), hosts Hermes's own OpenAI-compatible API server on
8642, enabled by `API_SERVER_*` in `~/.hermes/.env`, and since 2026-12-06
serves the dashboard as well. The API server listened on `0.0.0.0` until
2026-12-10; `sync-secrets.sh` now pins `API_SERVER_HOST=127.0.0.1`, and
that file is where to change it back if something on the LAN turns out
to have been calling it.

That last part was `hermes gateway migrate --backends`. Before it there
was a separate `hermes-dashboard.service` on 9119; the migration moved the
port into the gateway (`webapp.enabled`, `webapp.host`, `webapp.port` in
`config.yaml`), then stopped and disabled the old unit behind a
`hermes-migrated.conf` drop-in. Those three keys are in
[`gateway.yaml`](./gateway.yaml) now. The old unit file and its drop-ins
were deleted on 2026-12-10, so `hermes gateway migrate --backends
--restore` no longer has a unit to go back to; going back means letting
Hermes regenerate one.

What the gateway serves on 9119 is Hermes' "Webapp" (chat, Git review, a
file tree, the Bot Screen), not the older admin-console pages; upstream is
explicit that those are not served at a moved address. That is the
interface this deployment uses now.

**Two things were retired in December 2026**, both superseded by the
above:

- **`hermes-webui`**, the separate project in `~/Projects/hermes-webui`
  on `:8787`. It was kept through November as the only front end with a
  usable chat and a commit button that signed. The Webapp covers the
  first; the second is in [Signing](#signing-and-where-it-does-not-happen).
- **`batesste-cua-driver`**, the containerised desktop. See
  [Computer use](#computer-use).

Neither is deployed by `deploy.sh` any more, and what they left on the
box was removed by hand by 2026-12-10: the unit file, the `tailscale
serve :8787` entry, the `cua-driver-docker` shim and the container
image.

**Telegram was disabled on 2026-09-21** and is no longer in use. There is
no `TELEGRAM_ENABLED` flag — the platform activates purely on a valid
`TELEGRAM_BOT_TOKEN` in `~/.hermes/.env`, so disabling it means
commenting that line out. It is commented rather than deleted, so
re-enabling is removing one `#` and restarting the gateway.
`TELEGRAM_ALLOWED_USERS` was left in place for the same reason.

What `ExecStart` names is a launcher,
`~/.hermes/hermes-agent/.hermes/bin/hermes`, that starts on Hermes' own
managed interpreter, `~/.hermes/tools/python-3.14.x…/`; `~/.local/bin/hermes`
— the command line — goes through the same launcher. The venv in the
checkout is still there and useful for one thing: a one-off script that
imports Hermes modules has to be run with `venv/bin/python` from the
checkout directory, because the managed interpreter invoked by hand does
not have the dependencies on its path.

How the dashboard reaches the tailnet, and why nginx was in that path
twice and is in it no longer, is in
[Appendix A](#appendix-a--the-dashboard-and-port-9119).

### The kanban dispatcher is in the gateway too

The dispatcher is the loop that starts a worker for each `ready` kanban
task. It is not a service of its own: the gateway runs it, one tick a
minute, over the one board (`~/.hermes/kanban.db`) that the default agent
and the three profiles share. One dispatcher serves all four, and there
is nothing to start. `kanban.dispatch_in_gateway` is the switch. It is on
by default, and [`models.yaml`](./models.yaml) declares it so that an
apply turns it back on.

**There is no daemon to start.** `hermes kanban daemon` is the standalone
form of that loop, from before the gateway had one, and it is deprecated.
Run as it stands it prints a notice and exits without dispatching
anything. Run with `--force` it is a second dispatcher racing the
gateway's for claims. A task that sits in `ready` is waiting for the next
tick, a minute at most; `hermes kanban dispatch` runs one pass by hand
for a task that cannot wait.

No Hermes command reports whether the loop is alive, and a gateway with
it off is `active` and serves the dashboard like any other. Two things
show it from outside:

```bash
./scripts/kanban_dispatcher_check.sh
grep 'kanban dispatcher' ~/.hermes/logs/gateway.log | tail -5
```

[`scripts/kanban_dispatcher_check.sh`](./scripts/kanban_dispatcher_check.sh)
looks at two things. The first is the lock a dispatching gateway takes on
`~/.hermes/kanban/.dispatcher.lock` before its first tick and keeps: the
gateway's main process has to hold it, on one of its own open files, as
the kernel shows under `/proc/<pid>/fdinfo`. The lock is not the loop,
though. The gateway takes it before the loop starts and keeps it when the
loop's task dies. So the second is the gateway's log, from the line where
it took the lock: the loop has to have logged its start, its task must
not have died since, and the last ten minutes must have no failed tick
and no `kanban dispatcher stuck` warning that a later spawn has not
ended. The passing line says what was seen, with the time the loop
started. Once the lock line has rotated out of the log, at 5 MB, the
passing line reports the lock and nothing more.

It also fails when the config or `HERMES_KANBAN_DISPATCH_IN_GATEWAY=0` in
the gateway's environment turns the dispatcher off, when
`kanban.dispatch_profiles` is set and names nobody, and when a
`hermes kanban daemon --force` is running beside the gateway, which it
names by process id. A `hermes pause` and a `kanban.max_spawn` of 0 hold
every new task back; it reports them on the passing line. It starts and
stops nothing. `deploy.sh` calls it after its restart and
`service_health.sh` on every heartbeat, both with a `--wait` that covers
the half minute a restarted gateway takes to reach the dispatcher.

One failure can come from a healthy dispatcher. Hermes logs the stuck
warning whenever a ready task has waited six ticks and none was started,
and a full board does that too: eight running tasks is the cap it works
out for this box, and a ninth that waits behind them is reported stuck
until one of them ends.

The log has `embedded in gateway (interval=60.0s)` once for every start
of the loop and a `spawned=` line for every tick that started a task. A
tick with nothing to do logs nothing, so a quiet log does not mean a
stopped dispatcher.

The other two keys in that block decide who gets work that names nobody.
`orchestrator_profile` is the agent that keeps the parent task once the
decomposer has split it into children. `default_assignee` is the agent
given a child the decomposer cannot place, and the one the dispatcher
gives a `ready` task that has no assignee, which it would otherwise skip
on every tick. Both are `default`.

## Front ends

Two, and they are the same server: the dashboard at
`https://hermes.fold-leaffish.ts.net` in a browser, and Hermex on a phone, which talks to that dashboard. Both get chat, the
Git review pane, files and the Bot Screen. Both log in with
`dashboard.basic_auth`.

### Signing, and where it does not happen

Two code paths make commits, and they do not agree:

- **The agent runs `git commit` itself**, through its terminal tool, from
  any front end. Nothing overrides Git's configuration on that path, the
  unit has the session's `HOME` and `XDG_RUNTIME_DIR`, and so
  `~/.gitconfig` signing applies.
- **The dashboard's commit route**, `POST /api/git/review/commit`, used by
  Hermex's Git screen and by the review pane in a browser. It runs Git
  with `GIT_CONFIG_GLOBAL` and `GIT_CONFIG_SYSTEM` pointed at `/dev/null`
  (`hermes_cli/_subprocess_compat.py`), so the signing configuration is
  never read and the commit comes out unsigned. Confirmed on 0.23.2 by
  calling the function against a scratch repository; not re-checked on
  0.23.6.

The practical rule: **ask the agent to commit in chat; do not use the
commit button.** With the WebUI retired there is no button on this box
that signs.

## Connecting Hermex

[Hermex](https://github.com/uzairansaruzi/hermex) is a third-party iOS
client. From 2.0 it talks to the Hermes dashboard directly and treats
hermes-webui as a legacy server type. It does not use the gateway API on
8642 and `API_SERVER_KEY` plays no part.

**Hermes 1.0 needs Hermex 2.5 or later.** Hermes went to 1.0.0 here on
the morning of 2026-12-10 and Hermex 2.5, "Ready for Hermes 1.0",
shipped an hour afterwards; in between, an older Hermex signed in, was
handed a WebSocket, and then failed to open any conversation. Nothing on
the host was wrong. When Hermex says to set `dashboard.public_url` on
the host, that is its text for any HTTP 400, not a finding about this
config.

Everything the server side needs is already in `~/.hermes/config.yaml`:

| Key | What it is |
| --- | --- |
| `dashboard.public_url` | `https://hermes.fold-leaffish.ts.net` — the exact address the phone uses |
| `dashboard.basic_auth.username` | compared exactly, case-sensitively |
| `dashboard.basic_auth.password_hash` | scrypt; the password itself is stored nowhere |
| `dashboard.basic_auth.secret` | signs sessions; leave it alone |

Setting `public_url` is what turns the login on for a loopback bind, and
it is also what lets the dashboard accept the tailnet hostname
(Appendix A). The gateway's listener reads `webapp.public_url`, not this
key; [`gateway.yaml`](./gateway.yaml) keeps the two identical.

In the app, add a server with the `public_url` value exactly: `https`,
the alias, no port and no path. Until 2026-12-21 the address was the
node's own name, `https://snoc-beelink.fold-leaffish.ts.net:9119`; the
dashboard now answers that with `400 Invalid Host header`, so a client
still configured with it has to be moved, not retried.

A failed attempt is recorded in `~/.hermes/logs/dashboard-auth.log` as
`login_failure` with `invalid_credentials`, which does not say which half
was wrong. Ten attempts a minute per client, then `429`.

First connected 2026-11-19, after a password reset: the log shows
`login_success` followed by `ws_ticket_minted`, so sign-in and the
WebSocket ticket both worked through the nginx shim that was in the path
then. The shim is gone and both still work.

### Resetting the dashboard password

There is no command for it, and the interactive prompt Hermes offers on
first run never fires under systemd. Generate a hash:

```bash
cd ~/.hermes/hermes-agent
venv/bin/python -B -c "import getpass; from plugins.dashboard_auth.basic import hash_password; print(hash_password(getpass.getpass('New dashboard password: ')))"
```

Put the result in `dashboard.basic_auth.password_hash` with
`hermes config edit`. It needs no quoting in YAML; the `$` signs in it
only matter if it is passed through a double-quoted shell string. Leave
`password` empty. Then:

```bash
systemctl --user restart hermes-gateway
curl --noproxy '*' -s http://127.0.0.1:9119/api/status   # auth_required: true, auth_providers: ["basic"]
```

The new hash ends every existing dashboard session once the restart loads
it: session keys are derived from it. A restart on its own signs nobody
out while `secret` is set.

## The WhatsApp bridge

WhatsApp runs in **self-chat** mode: there is no second phone number, so
messaging yourself is the interface. Hermes talks to it through a Node
process (`scripts/whatsapp-bridge/bridge.js`, Baileys) that the gateway
spawns as a child. It is not a systemd unit and should not become one —
the adapter already spawns it, health-checks it, adopts an
already-running one, and reclaims its port by sending SIGTERM to any
node process listening on it.
A second supervisor would fight all four. Verified by `kill -9` on the
bridge: the gateway rebuilt it within 45 s unattended.

### It needs Node, and the install has a trap

This is why Node 22 exists on the box at all. Install it from NodeSource,
which is already configured in `/etc/apt/sources.list.d/nodesource.list`:

```bash
sudo apt install -y nodejs     # NOT `apt install npm`
```

**Never `apt install npm` here.** Ubuntu's `npm` (9.2.0, noble/universe)
declares `Conflicts: npm` against the NodeSource package and would drag
in Ubuntu's older `nodejs` alongside it. The NodeSource package already
`Provides: npm`, so the one install covers both.

### Port 3020, because Grafana owns 3000

`bridge.js` defaults to port 3000. **Grafana is already on 3000** — its
own default, serving the dashboards for the whole Prometheus and Loki
stack. The bridge therefore died with `EADDRINUSE` on every single start,
and WhatsApp never once connected, while the QR pairing itself succeeded
and looked fine. The visible symptom was only `✗ whatsapp failed to
connect` plus a bridge that vanished.

The port is moved on the bridge, never on Grafana:

```yaml
platforms:
  whatsapp:
    enabled: true
    extra:
      bridge_port: 3020
```

Any unknown key at the platform level is folded into `extra` by
`PlatformConfig.from_dict`, so `bridge_port:` one level up works too — an
explicit `extra:` wins on a clash.

Grafana was never actually at risk from the bridge's port reclaim:
`_kill_port_process` only signals a process that
`_pid_looks_like_node_bridge` confirms is `node`, and Grafana is a Go
binary. It logs `Not killing PID … process is not a node bridge` and
moves on. That guard is the only
reason a port collision here was merely broken rather than destructive.

### The home channel is not derived

`hermes whatsapp` does not set one, and nothing infers it from the
self-chat number, so `hermes send --to whatsapp` fails with *"No home
channel set"* until it is set by hand. In self-chat mode it is your own
number as a JID:

```bash
hermes config set WHATSAPP_HOME_CHANNEL <number>@s.whatsapp.net
```

Cron delivery reads the same variable (`scheduler_delivery.py`), so a
scheduled job set to `deliver: origin` with no recorded origin lands here.

### Voice notes, and why they needed ffmpeg on another machine

Everything else here routes to Lemonade on `snoc-strix`, so STT was pointed
there too — `stt.provider: openai` with `STT_OPENAI_BASE_URL` overridden to
`https://snoc-strix.fold-leaffish.ts.net:13305/api/v1`. It never once
worked. The route exists (it answers 500, not 404) but the backend cannot
decode what Hermes uploads:

```
Retrying openai STT after transcoding aud_14a8908b6b9d.ogg to m4a
Voice transcription failed: 500 - {'error': 'failed to read audio data'}
```

WhatsApp voice notes are Opus-in-Ogg. Hermes gets exactly one retry, and
`_transcode_audio_for_stt()` hardcodes its target to 16 kHz mono AAC/m4a —
written for OpenAI's hosted models, which reject Ogg. There is no config
key for the container, so **that retry can never succeed against this
endpoint**, and no amount of tuning `stt.openai` would have helped.

The failure is quiet in the worst way. Transcription failing does not fail
the message: the gateway substitutes

```
[voice message could not be transcribed automatically; the audio is available at ...]
```

and the model answers *that*. You get a reply, it is fluent, and it is
about the existence of an audio file rather than a word you said.

So from September to December 2026 `voice.yaml` pinned `stt.provider:
local`, faster-whisper on the beelink, which decodes Opus natively.

**Fixed on strix on 2026-12-07.** Lemonade's `whisper-server` has a
`--convert` flag that transcodes whatever arrives with ffmpeg, and strix
had neither the flag nor ffmpeg. With ffmpeg installed and
`whispercpp.args: --convert --tmp-dir /var/cache/lemonade` in
`/var/lib/lemonade/config.json`, the same clip transcribes as Ogg, m4a
and mp3, in 0.5–1.7 s against 8.9 s for local `base`. `voice.yaml` is
back on `stt.provider: openai`.

Both halves of that fix live on another machine and were made by hand.
If voice notes go quiet again, check that strix still has ffmpeg and the
flag before anything here; `provider: local` is the way back and needs
nothing from strix.

TTS is on `snoc-strix` too: `kokoro-v1`
through Hermes' `openai` TTS provider, since 2026-12-05. It stayed on Edge
until then only because kokoro failed to load server-side, and it runs on
the CPU there, so it costs the GPU nothing. `provider: edge` in
`voice.yaml` is the way back. It is not automatic: replies are text unless the model calls `text_to_speech`, or
the chat is switched with `/voice`, whose modes are `off`, `voice_only` and
`all`. `voice.auto_tts` is the fleet-wide default behind them and is left
`false`.

### Real-time voice

Everything above is turn-based: a voice note in, a transcript to the
model, optionally a synthesised reply out. Two community plugins add
live speech that can be interrupted, and neither uses `snoc-strix`.

| Plugin | Speech model | State on 2026-12-10 |
| --- | --- | --- |
| `hermes-talk` 0.25.0 | OpenAI's real-time API (`gpt-realtime-2.1`) | Installed that day. `hermes talk doctor`: 6 pass, 5 warn, 0 fail. No live call was made. |
| `hermes-whatsapp-voice` 0.2.2 | Gemini Live | Not working. The sidecar binary is installed and has never been started or paired. |

What the `hermes-talk` warnings mean here:

- **It bills a metered key.** With `OPENAI_API_KEY` set, that key wins
  over the OpenAI account sign-in. `TALK_PREFER_CODEX_OAUTH=true` reverses
  that and refuses the fallback.
- **It is not Hermes' own voice.** Hermes 1.0.0 has no hook for a
  real-time voice provider, so Talk runs as its own dashboard tab and
  as `hermes talk`, beside the voice path above and not in place of it.
- **No audio device on this box.** Irrelevant on a headless host: the
  microphone is the browser's.

`hermes talk check` proves the whole path with one billed call. It also
sends the persona, user and memory sections to OpenAI, which is what a
real call does.

To finish `hermes-whatsapp-voice`: a Gemini key the API accepts (the one
present was refused with HTTP 400), `hermes whatsapp-voice pair`, then a
user unit from `hermes whatsapp-voice service`. Pairing adds a second
linked device to the same WhatsApp account the bridge already uses. It
reaches Hermes through the API server on `127.0.0.1:8642`.

**Both leave the tailnet**, which nothing else in this deployment does.
`hermes-talk` has a `TALK_PROVIDER=local` lane for a self-hosted
speech-to-speech server, and a cascade mode that can use any
OpenAI-compatible `/audio/speech`, which is what kokoro on strix is.
Neither has been tried here.

## Model routing

One Lemonade server (`snoc-strix`, a Strix Halo with 120 GiB of GTT)
serves everything, and one model serves every role:

| Role | Model | Why |
| --- | --- | --- |
| Main agent, delegation, every auxiliary task | `Qwen4-35B-A3B-UD-Q4_K_XL-Loom` | Resident anyway; a second resident LLM is GTT this box does not have |
| Fallback, on strix, then `amd-laptop`, then `snoc-gaming` | `qwen3.5-4b-FLM`, then `Qwen4-35B-A3B-UD-Q4_K_XL-Loom`, then `MiniCPM5-15B-A2.5B-GGUF-Q4_K_M` | Different backends (flm, loom, llama.cpp), loaded only when the main model has failed; amd-laptop keeps the full 35B when strix is down |
| Speech-to-text | `Whisper-Large-v3-Turbo` on strix | Needs ffmpeg there; see [Voice notes](#voice-notes-and-why-they-needed-ffmpeg-on-another-machine) |
| Text-to-speech | `kokoro-v1` on strix | CPU-side there |
| Image generation | `SD-Turbo` on strix | Its own slot category, loaded on demand |

The main model is served by `loom-serve`, not llama.cpp. Its model card
claims 87.6–96.3 tok/s decode on a Strix Halo, about twice llama.cpp ROCm
on the same weights. Those are the vendor's numbers; nothing has been
benchmarked here since September, and the models in that table
(`Qwen3.6-35B-A3B-MTP-GGUF`, the 30B coder, `gpt-oss-20b`) are no longer
on the server.

Since 2026-12-21 the default is the `UD-Q4_K_XL` quantization of the same
35B: the plain `Qwen4-35B-A3B-Loom` entry left strix's registry, and the
deploy health check failed on a model nothing serves until `models.yaml`
followed. Same family, same backend, same memory budget.

### The constraint was GTT

Until December 2026 this section was built around Lemonade's
`max_loaded_models: 3` and the cost of naming a fourth model. That was
never what ran out once the main model moved to `loom-serve`.

`loom-serve` crashed at least a dozen times between 2026-12-05 and
12-07. The last one was preceded in the journal by the driver reporting
`RESOURCE_EXHAUSTED`, and for the nine on 6 and 7 December Prometheus has
`amd_gpu_used_gtt` at 60.5–62.8 GiB of 62.8 in the five minutes before
each. (The three on 5 December happened at ~52.8 GiB and are not
explained by this.) `loom-serve` does not degrade when the driver refuses
an allocation. It exits mid-stream and Hermes sees `model is unavailable;
inspect /v1/status`.

**The cause was the kernel's GTT limit.** The BIOS on strix gives Linux
nearly all 128 GiB, but that only decides how much RAM the kernel has;
how much of it the GPU may map is a separate limit, and it had never been
raised. strix runs the `amdgpu-dkms` driver, which uses its own `amdttm`
module rather than the in-tree `ttm`, and
`/sys/module/amdttm/parameters/pages_limit` read 16081364 pages: 61.3
GiB, the default of half of RAM. `loom.args:
--memory_bytes=83000000000`, the model card's figure for this chip, was a
77 GiB budget over a 61 GiB ceiling.

Fixed on 2026-12-07 with a grub drop-in on strix
(`/etc/default/grub.d/60-amd-gtt.cfg`: `amdttm.pages_limit`,
`amdttm.page_pool_size` and the `ttm.*` pair, all 31457280 pages) and a
reboot. GTT is now 122880M. Tested the same day with single prompts of
30k, 92k, 185k, 308k and 462k tokens against one `loom-serve` process:
all answered correctly, GTT peaked at 73.5 GiB, and the journal had no
`RESOURCE_EXHAUSTED`. The drop-in was written by hand and is not yet in
ansible.

With the ceiling out of the way, loom's budget was raised the same day
from the model card's 83 GB to 96 GiB (`loom.args:
--memory_bytes=103079215104`), which leaves about 26 GiB of RAM for the
OS and the other backends. Also by hand; the ansible role does not
manage `loom.args`.

**Loom has a context cap of 131072; the 4B does not.** Lemonade reports
each model's window and Hermes reads it, and loom reports 1,048,576. The
cap is `providers.snoc-strix.models.<model>.context_length`, which
outranks the endpoint probe and the cache. It was raised and removed
with the ceiling, then hand-set to 262144 on 2026-12-23, and set to
131072 here on 2026-12-30: at 262144 three sessions sat at 180k to 215k
tokens, compacting every few minutes beside the main call, and loom-serve
stopped answering. 131072 makes Hermes compress at 98k and equals the
4B's window, so a fallback from loom to the 4B does not start with a
compression. `models.yaml` has the reasoning.

**What is left is loom's own budget, and two bugs.** See
[Known gaps](#known-gaps).

Every auxiliary task goes to the main model (`provider: auto`). That
choice was made for the 61 GiB ceiling, when a resident 4B was 5 GiB the
box did not have. With 120 GiB it is no longer forced, and the 4B could
take the side-calls back for its faster first token; not revisited.

### Fallbacks

Three, in order: the 4B FLM on strix, the same 35B UD quantization on
`amd-laptop`, then MiniCPM5-15B on `snoc-gaming`. The first covers
`loom-serve` failing while strix is healthy, and shares no backend with
it. The second covers losing strix while keeping the full model: the
laptop serves the same UD weights on loom with the full 1M window
(added 2026-12-21; it has no tailnet name that resolves from the
beelink, so the LAN address is written out, as the prometheus
config does). The third is the last resort: gaming is someone's PC,
off much of the time, with 15.2 GB under WSL2; it cannot load the 35B
and holds nothing but that fallback.

One asymmetry to know: the per-model timeout caps live under
`providers.custom` and are global per model name, so the laptop's copy
of the 35B cannot carry a shorter cap without capping the main
model's turns too. A sleeping laptop therefore stalls a fallback turn
up to `request_timeout_seconds` before the chain moves on.

With `fallback_providers` absent there is no implicit chain, and the
daily Homelan check failed outright on 2026-12-07 for exactly that
reason.

### Reasoning is off for the short side-calls

Every Qwen model here is a reasoning model and will think before
answering, including when the question is "write a six-word title for
this conversation". Measured in September 2026 on `Qwen3.5-4B-MTP-GGUF`
with a real title-generation prompt:

| Request | Time | Tokens | Answer |
| --- | --- | --- | --- |
| default | 2.84 s | 300 (capped) | *empty — still thinking* |
| `chat_template_kwargs: {enable_thinking: false}` | 0.27 s | 7 | "Restarting Failed Systemd Unit" |
| `/no_think` in the prompt | 2.98 s | 300 | *empty — the suffix does nothing* |

On Qwen4 under Lemonade 2026.52 (2026-12-23) the default now answers
within the cap but still thinks (2.59 s, 182 tokens); `reasoning_effort:
none` gives 0.29 s and 8 tokens, matching `enable_thinking: false` (0.40 s)
without depending on the chat template. On `qwen3.5-4b-FLM` both forms
take 1.4 s against 11 s by default. `low` still thinks, and `medium` and
`high` hit a 300-token cap with an empty answer, so only `none` is useful.
`models.yaml` sets `auxiliary.<task>.extra_body.reasoning_effort: none`
on the tasks that are lookups or formatting (titles, approvals,
MCP, TTS tags, profile describer) and leaves it on for the ones that are
judgement (triage, kanban decomposition, vision, curator, monitor).
Compression has it too, since 2026-12-30: a 25k to 45k token summary took
200 to 725 s on loom with thinking on.

Delegation runs `max_concurrent_children: 3`: two simultaneous requests
to strix took 1.43 s against 0.79 s for one, so a wider fan-out mostly
queues behind the main model.

### How the provider is named

`providers.snoc-strix`, referenced by its bare key from `model.provider`,
`delegation.provider` and `fallback_providers`. Three things about that
schema are not obvious and each has bitten here:

- **`hermes model` and the dashboard write a different shape**:
  `provider: custom` with a `base_url` and an `api_key` pointing at a
  variable they mint. `apply-model-config.py` deletes those three keys
  from `model:` and re-asserts the named provider. See
  [Credentials](#credentials).
- **Timeouts are not read from the named entry.** Every named endpoint
  resolves to the runtime provider id `custom`, and
  `hermes_cli/timeouts.py` looks up `providers.<runtime id>`. So they
  live under `providers.custom`, and the fallback's shorter ceiling is
  per-model there because per-host cannot be expressed.
- **The legacy `custom_providers:` list is still read** alongside
  `providers:`. `apply-model-config.py` removes it, and the
  `custom:lemonade` keys a hand-merge left in `providers:`, one of which
  had the 35B pointed at `snoc-gaming`.

### Profiles — the five that were deleted

Profiles under `~/.hermes/profiles/` are separate agents with their own
`config.yaml`, inheriting **nothing** from the main config. Today's
profiles are the fleet, `coder`, `homelab` and `life`: see
[Bot Fleet Architecture](#bot-fleet-architecture). This section is the
history that shaped how they are declared.

`assistant`, `finance`, `ops`, `orchestrator` and `research` were created
in June 2026 and deleted on 2026-09-15, because none had ever been used —
zero sessions and zero messages in every `state.db`, empty `cron/`
directories, and `memories/` holding byte-identical copies of the same
two seed files. The ~8 MB each occupied was the bundled skills cache, not
user data.

What they did cost was real: five *"shares its telegram credential with
default"* warnings on every `hermes profile list`, and a fourth model.
Left alone each one pinned `DeepSeek-Qwen3-8B-GGUF`, a model nothing
else used. `profile_overrides` in `models.yaml` is what held them to the
routed models, and it is why a profile has to be declared there before
it is provisioned — it is the thing that stops a *new* profile from
silently becoming a second resident model.

Two config keys name a profile, and both fail soft in ways worth
knowing, which is why `models.yaml` sets each to `default` explicitly
rather than trusting the fallback:

| Key | If it names a missing profile |
| --- | --- |
| `kanban.orchestrator_profile` | Silently falls back to the active profile |
| `kanban.default_assignee` | Resolves to `None`; tasks are left unassigned |

A *task* assigned to a missing profile is worse than either: it lands in
`skipped_nonspawnable` and is never dispatched, with no error raised
anywhere. One task (`t_1f0802de`, a June smoke test) was assigned to
`ops`; it was reassigned to `default` before the deletion, and completed
on its next run.

To add a profile: declare it in `profile_overrides` in `models.yaml`
with its model, then run `./deploy.sh --profile <name>`, which provisions
it and applies the routing. In that order: a profile made with
`hermes profile create` and never declared gets no routing and no
plugins from this folder, only a warning from the plugin check. Note that
`hermes profile delete` is an unrecoverable `rm -rf` — it makes no
backup — though it does clean up the `~/.local/bin/<name>` alias and any
per-profile systemd unit. The `default` profile is special-cased and
cannot be deleted.

## Credentials

`LEMONADE_API_KEY` exists in three places, and all three must agree:

```
snoc-strix (lemond)  →  ~/.secrets.env (git-crypt, stow)  →  ~/.hermes/.env
     issuer                source of truth                    what Hermes reads
```

`sync-secrets.sh` copies **only** that variable (plus the two STT
variables derived from it and a `NO_PROXY` exemption) and
`GH_TOKEN_SBATES130272`, which lands as `GITHUB_PERSONAL_ACCESS_TOKEN`
for the `github` MCP server. `HOMEASSISTANT_TOKEN` and
`FIREFLY_API_TOKEN` are copied under their own names when the dotfiles
have them, and reported as hand-placed when they do not. The units
deliberately do **not** get `EnvironmentFile=-%h/.secrets.env`: that
file holds seventeen credentials, and Hermes has a local shell tool.

`~/.hermes/.env` is not the only copy on the box, and the others follow
the dotfiles too:

- **Each profile agent's own file**, `~/.hermes/profiles/<name>/.env`.
  `hermes profile create` copies the default agent's file into it, and
  a profile reads only that copy. It gets the new value of every
  variable above that it already carries, and no variable it does not
  have.
- **`~/.hermes/secrets/firefly-api-token.txt`**, which the finance
  reports, the SimpleFIN scripts and the agents read. It is rewritten
  when it is there and holds another token; none is made where there
  was none.

Until 2026-12-23 neither was touched. The move of Firefly III to bare
metal on 2026-12-20 made new signing keys, which ended every token
issued before it, and the new token had to reach four files by hand.

It writes only when something differs, says which variables by name,
and keeps its last five backups in `~/.hermes/backups/config/`. It used
to write a backup beside the live file on every run; thirty-one of
those and of `apply-model-config.py`'s, each a full set of keys or a
full config, were deleted on 2026-12-10.

Everything else in `~/.hermes/.env` was put there by hand.
[`env.manifest`](./env.manifest) is the list of what should be there
and why, and [`check-env.sh`](./check-env.sh) reports which names are
present without reading a value. `deploy.sh` runs it and fails on a
missing required one.

**Hermes will make a fourth copy if asked.** Configuring a custom
endpoint through `hermes model` or the dashboard stores the key under a
variable of its own, `HERMES_CUSTOM_<host>_<hash>_API_KEY`, and points
`config.yaml` at that. One appeared in December 2026. It held the right
key that day and nothing rotates it, which is the September outage with a
longer name. `models.yaml` names `LEMONADE_API_KEY`, the apply re-asserts
it, and `sync-secrets.sh` prints a note while such a variable is still in
`~/.hermes/.env`.

Only the personal GitHub token is projected. `GH_TOKEN_STEBATES_AMDENG`
is AMD's and stays out of the agent's reach — `sbates130272` is the only
account Hermes should ever act as.

The script verifies both credentials against their servers *before*
writing either, and prints only a length and a SHA-256 prefix — never a
key. A sync that faithfully copies a dead credential is worse than no
sync, because it looks like it worked.

> **Rotation runbook.** Rotate on `snoc-strix` (or on GitHub), update
> `~/.secrets.env`, commit the dotfiles, then run `./deploy.sh` here.
> Skipping the last step is what caused a twelve-day outage in September
> 2026: every model call returned `HTTP 401` and every scheduled job
> failed silently into Telegram. The GitHub PAT failed the same way and
> was never noticed at all, because nothing on that path had a health
> check — it was a hand-placed copy that had been revoked.

### The proxy exemption

`sync-secrets.sh` writes a `NO_PROXY` exemption for the tailnet into
`~/.hermes/.env`. This section used to say a corporate proxy is exported
into interactive shells on this box and intercepts tailnet traffic.
There is no such proxy on `snoc-beelink`; the exemption is inert here
and is kept because it costs nothing.

## Health checks

[`scripts/lemonade_health.sh`](./scripts/lemonade_health.sh) checks
reachability, one inference probe, and the GPU host over SSH — GTT use
rather than VRAM, which on a Strix Halo is a 512 MB carve-out that read a
healthy 29% throughout the December crashes. It reads
the list of models it expects out of `~/.hermes/config.yaml` rather than
carrying its own copy, so it cannot drift from the routing table.

[`scripts/service_health.sh`](./scripts/service_health.sh) wraps that
with the health address of Firefly III, the system units, the gateway
unit, the dashboard port, the kanban dispatcher and a connection test of
every MCP server. Firefly III runs on the host since 2026-12-20, so the
check is one request that nginx, PHP-FPM and MariaDB must all work to
answer, not a look at its three stopped containers.
It treats a high restart count as a failure, because a restart-looping
unit reports `active` on every sample (Appendix B).

[`scripts/fallback_check.sh`](./scripts/fallback_check.sh) asserts the
fallback chain is present **and** every entry resolves. `hermes fallback
check` alone exits 0 on an empty chain — there is no entry to be "not
ready" — so the v56 rewrite's silent drop of `fallback_providers` would
have passed it. The non-empty assert is what catches that case; the
`hermes fallback check` call catches a stale key or a model the endpoint
does not serve. Static mode only, so it costs no GTT. `service_health.sh`
and `deploy.sh` both call it.

[`scripts/kanban_dispatcher_check.sh`](./scripts/kanban_dispatcher_check.sh)
is described with
[the dispatcher](#the-kanban-dispatcher-is-in-the-gateway-too).

```bash
./scripts/service_health.sh        # prints HEARTBEAT_OK on success
systemctl --user status hermes-gateway
journalctl --user -u hermes-gateway -n 50
hermes doctor                      # Hermes's own diagnostics
hermes -z 'Reply with exactly: ROUTING OK'   # end-to-end, one turn
```

`deploy.sh` installs the scripts into `~/.hermes/workspace/scripts/`,
where the agent and its cron jobs call them by absolute path.

## Computer use

Hermes' built-in `computer_use` toolset drives a real GUI — screenshots,
mouse, keyboard, and an accessibility tree it can read elements out of.
This box is headless, and Hermes supplies the desktop itself: the **Bot
Screen**, an Xvnc + Xfce session per profile on the host, streamed to the
dashboard and to Hermex, where a person can watch, take control for a
login or a CAPTCHA, and hand it back. The driver is the `cua-driver`
Hermes ships and pins.

```bash
hermes computer-use status                  # the pinned driver
hermes computer-use doctor
hermes -t computer_use -z 'Take a screenshot and tell me what you see'
```

[`computer-use.yaml`](./computer-use.yaml) holds the settings: the
toolset, the screen geometry (sized for a phone), `auto_start`, and
`browser.headed`, without which the agent browses headless and the
screen a person is watching stays empty.

Until December 2026 this repo built its own desktop instead, a container
under `cua/` reached through a `docker exec` shim. It predated the Bot
Screen, could not be watched from Hermex or taken over, and is gone.
**So is the sandbox it was.** `computer_use` now acts on the host as
`batesste`. That is the same reach the terminal tool has, but the
allowlisted desktop actions in `approvals.yaml` were granted when they
were bounded by a container and are not any more.

Unattended contexts still refuse desktop actions outright rather than
auto-approving — a computer-use cron job will not work without a
deliberate change.

## Scheduled jobs

Four jobs run out of Hermes's own scheduler (`hermes cron list`), not
crontab: a daily Homelan check, a weekly memory-hygiene pass, a weekly
GitHub Actions report, and a monthly Firefly III report. The Firefly
one is **paused** and did not run on 2026-12-02. This README claimed ten
until 2026-09-21, and three until 2026-12-10.

The first three are `deliver: origin` with **no origin recorded**, so they fall
through to the platform home channel. That used to be a Telegram group.
Disabling Telegram did not break them — none was bound to a Telegram
chat, and `last_delivery_error` was null on all three — but it does mean
they now land in WhatsApp self-chat, which is why
`WHATSAPP_HOME_CHANNEL` has to be set.

After changing the default model, run `hermes cron resnap --all` so
unpinned jobs adopt it.

## Backups

`hermes backup --output <file>.zip` writes a full agent backup (sessions,
state DBs, config, workspace). It was ~180 MB in September 2026 and 908 MB
on 2026-11-19, and it reports a couple of dozen files it "could not add":
Chrome cache under `workspace/cron/chrome-profile/` with timestamps before
1980, which ZIP cannot represent. Nothing of value. The weekly off-site copy is
[`../backup/batesste-hermes-s3-backup.*`](../backup), a user timer that
is **currently disabled** — its last run failed with
`InvalidAccessKeyId`, so the AWS credentials in `~/.secrets.env` need
attention before it is re-enabled.

Take one before any `hermes update`:

```bash
hermes backup --output /var/tmp/hermes-pre-upgrade-$(date +%F).zip
```

## Updating

Last done 2026-12-10, to v1.0.0 and config format v57. In order:

```bash
hermes backup --output /var/tmp/hermes-pre-upgrade-$(date +%F).zip
hermes update --plan      # read-only: what is running and how it restarts
hermes update --yes
./deploy.sh --dry-run     # what the update undid, if anything
```

Three things the 2026-11-19 one (v0.21.4 → v0.23.2) taught:

- **`deploy.sh --dry-run` is the audit, not a formality.** That update
  left the model routing, the units and the credentials alone. The only
  thing the dry run offered to change was `command_allowlist` — nine
  approvals answered "always" since the previous capture, which a real
  run would have deleted. They are in [`approvals.yaml`](./approvals.yaml)
  now. Read the diff before applying it.
- **The uncommitted local change in the checkout survives.** `hermes
  update` stashes it and re-applies it on top (`agent/prompt_builder.py`
  at the time of writing). It says so in a few lines of the update
  output, kept in `~/.hermes/logs/update.log`, and nowhere else.
- **The gateway takes about half a minute to listen again.** The unit is
  `active` well before 8642 and the WhatsApp bridge on 3020 come back, so
  a port check straight after the restart reads as a failure.

The first December 2026 round (to 0.23.6, config v56, and `hermes
gateway migrate --backends`) was done without the dry run, and is the
reason for the warning at the top of this file.

The second (2026-12-10, to 1.0.0 and v57) dropped nothing this folder
owns: the dry run afterwards offered no change. What it broke was on the
other end of the wire. See [Connecting Hermex](#connecting-hermex), and
update the phone before the host next time.

## Known gaps

- **A commit made from Hermex's Git screen is unsigned**, as is one from
  the dashboard's review pane. See
  [Signing](#signing-and-where-it-does-not-happen). Untested alternative
  to avoiding the button: `commit.gpgsign` and `user.signingkey` in each
  repository's own `.git/config`, which that route does still read.
- **Most of this agent is not in this repository.** See
  [Installing from nothing](#installing-from-nothing).
- **`loom-serve` still goes unavailable daily.** Raising GTT on
  2026-12-07 was supposed to end it; `errors.log` has `model is
  unavailable` on every day since, 129 on 12-08, 144 on 12-09 and 73
  before 08:00 on 12-10. The fallback chain is catching some of them.
  Not diagnosed.
- **Real-time voice is cloud-only and half set up.** See
  [Real-time voice](#real-time-voice).
- **The API server moved to loopback without knowing who used it.** If
  something on the LAN called `:8642`, it stopped on the first deploy
  after 2026-12-10. `sync-secrets.sh` is where to put it back.
- **The GitHub PAT is a classic token, not a fine-grained one.**
  `GH_TOKEN_SBATES130272` carries `admin:org`, `delete_repo`, `workflow`
  and more, and Hermes now holds it. `mcp.yaml` limits the *tools* to
  eight, but the token itself would permit far more if reached another
  way — and Hermes has a local shell tool. A fine-grained PAT scoped to
  the reads and issue writes actually listed would be the tighter answer;
  it expires 2027-09-02, which is the natural moment to swap it.
- **`loom-serve` crashes at its own budget rather than refusing.** With
  73 GiB committed against the original 77.3 GiB `--memory_bytes`
  budget, two ~340k-token prompts sent together took it down in eight
  seconds: GPU page faults in dmesg and `DATA_LOSS … gpu.event_wait`
  from the driver. With the budget at 96 GiB the same two prompts both
  answered correctly, on one process, peaking at 78 GiB. So the budget
  is a cliff, not a throttle, and it is now 18 GiB further away. Each
  case was run once, on 2026-12-07. Uncapped, Hermes compresses at about
  524k tokens; several very long sessions at once is the shape that
  could still reach it, and a per-model `context_length` is the lever,
  now set to 131072 for loom (see above).
- **Lemonade cannot reload loom after a crash.** The automatic reload
  that follows a watchdog reset failed twelve times running with
  `Unexpected positional argument '83000000000'`, as if the reload path
  splits `--memory_bytes=83000000000` at the `=`. The model stayed down
  for 35 minutes until a fresh request loaded it, which works. Lemonade
  2026.50.7; worth reporting upstream.
- **The first minute after strix boots answers 502.** lemond takes over a
  minute to listen and the TLS front end is up before it.
- **Computer use is not sandboxed.** See [Computer use](#computer-use).
  `computer_use.permission_mode: bounded` with a capability manifest was
  impossible with the driver in a container and is possible now; untried.
- **The voice-note fix on strix is not in ansible.** ffmpeg and the
  `--convert` flag were added by hand; a rebuild loses both, silently.
- **Audio never reaches a model as audio.** Hermes builds no
  `input_audio` content parts anywhere; every voice path runs STT first
  and injects a plain-text transcript. So a model's native audio-in
  unlocks nothing Hermes can currently drive.

---

## Appendix A — the dashboard and port 9119

This is history. The dashboard was its own unit until 2026-12-06, when
the gateway took over 9119 and began binding it from `webapp.host`. The
drop-in and the nginx shim described below did their jobs until then and
were both removed on 2026-12-10; `tailscale serve` points straight at the
gateway, and since 2026-12-21 it does so under the dashboard's own name
([the last section](#the-tailscale-serve-entry-is-deploy-owned)).

The stock unit passes `--host 0.0.0.0`, which claimed 9119 on the LAN
address and the tailnet address as well as loopback. tailscaled needs
`100.118.22.104:9119` for its own `serve :9119` entry, lost the race on
every boot, and retried roughly every 20 s, forever:

```
tailscaled: localListener failed to listen on 100.118.22.104:9119,
            backing off: bind: address already in use
```

It did manage to claim the IPv6 tailnet address, so the serve entry
half-worked and the breakage was easy to miss. The `0.0.0.0` bind was
also a real exposure: no auth provider was configured at the time, so
the dashboard was reachable **unauthenticated** from any LAN host. (One
is now — `dashboard.basic_auth`, see
[Connecting Hermex](#connecting-hermex) — and current Hermes refuses a
non-loopback bind without one; the `--insecure` still on the unit's
command line is accepted and ignored.)

A drop-in, `hermes-dashboard.service.d/override.conf`, moved it to
`--host 127.0.0.1`, which is also what upstream recommends. It was a
drop-in rather than an edit so that a reinstall could not silently undo
it.

Moving to loopback tripped a second guard. The dashboard enforces a
DNS-rebinding defence (GHSA-ppp5-vxwm-4cf7, `_is_accepted_host`, now in
`hermes_cli/web_server_boundary.py`): on a loopback bind it accepted only
loopback `Host` values, and the WebSocket handshake applies the same test
to `Origin`. A `0.0.0.0` bind disables the guard entirely, which is the
only reason the tailnet path used to work. `tailscale serve` forwards the
tailnet hostname verbatim, so pointing it straight at 9119 was refused.

There was no allowed-hosts setting then, so an nginx vhost on
`127.0.0.1:9120` normalises both headers back to loopback and serve
points at that:

```bash
tailscale serve --bg --https 9119 http://127.0.0.1:9120
```

The vhost was `nginx/sites-available/hermes-dashboard`, since deleted.
This did re-permit what the guard blocks. The trade is deliberate:
the guard exists to stop a malicious website rebinding DNS in a victim's
browser, whereas everything reaching that listener has already passed
Tailscale's TLS and tailnet ACLs. The dashboard's login sits behind it,
so tailnet membership is the outer gate rather than the only one — but
**the shim must stay bound to loopback** regardless.

### What the update to 0.23.2 changed

There is an allowed-hosts setting now, in effect: the guard also accepts
the hostname of `dashboard.public_url`. Upstream has had that since
0.21.6; it reached this box with the 0.21.4 → 0.23.2 update. With that
set, 9119 answers the
tailnet `Host` directly, with or without the port, and refuses anything
else:

```
{"detail":"Invalid Host header. Dashboard requests must use the bound
  hostname or the configured public hostname."}
```

So the `Host` and `Origin` rewrite is no longer what makes the path work,
and serve could point straight at 9119. The shim is kept for a different
job. The dashboard hardens its cookies only when it believes the request
arrived over HTTPS — `__Host-` names with `Secure`, against bare names
without — and it believes whatever `X-Forwarded-Proto` a loopback proxy
tells it. The vhost used to pass `$scheme`, which on a plain-HTTP
listener is `http`, so sessions that were TLS end to end from the
browser's side got the weak cookies. It now sends `https` outright.
Removing the shim would hand that decision to whatever `tailscale serve`
forwards, which nobody had captured.

It was captured on 2026-12-10, with a header echo behind a throwaway
serve entry: `Host` arrives verbatim and `X-Forwarded-Proto` is `https`.
The dashboard trusts that header from loopback once its sign-in gate is
on. So the shim's last job was already being done without it, and it was
retired.

Changing the header renames the cookies, so it signs every browser out
once.

### The `tailscale serve` entry is deploy-owned

One entry carries the dashboard into the tailnet, and `deploy.sh`
re-asserts it on every run: `svc:hermes`, a Tailscale service with its
own virtual IP and the name `hermes.fold-leaffish.ts.net`, pointed
straight at the gateway on `127.0.0.1:9119`.

`public_url` is that same name, and the two have to move together. The
Host guard accepts loopback and the `public_url` hostname and nothing
else — one hostname, not a list. While `public_url` was still the node's
name, the alias pointed at 9119 answered `/` with the auth redirect and
400ed every authenticated path, which looks half-alive. For one night
(2026-12-20) an nginx vhost on `127.0.0.1:9120` papered over that by
rewriting `Host`, `Origin` and the gateway's redirects; it was the
second shim this appendix has seen off. Making the alias the
`public_url` removed the need for it: checked on 2026-12-21, `/login`
and `/api/status` answer 200 through the alias and an authenticated path
answers 401 from the auth layer, not 400 from the guard.

The cost is the old address. `https://snoc-beelink.fold-leaffish.ts.net:9119`
now gets `400 Invalid Host header`, so every client has to use the
alias. The service resource behind the alias is defined in the tailnet
itself (admin console, Services), so a fresh tailnet needs that step by
hand before a deploy can configure it — `deploy.sh` prints the
instruction if the resource is missing.

## Appendix B — a duplicate system unit that restarted 140,989 times

`/etc/systemd/system/hermes.service` ran `hermes gateway` as a *system*
unit, duplicating the user-level `hermes-gateway.service`. The user unit
always won the race, so the system one exited immediately every time:

```
❌ Gateway already running (PID 1469).
```

With `Restart=always` and `RestartSec=10` it had looped **140,989**
times, continuously since the 16 Aug boot, without ever serving traffic.
It was disabled rather than deleted:

```bash
sudo systemctl disable --now hermes.service
```

It should not be re-enabled while the user units are in place; `Linger=yes`
already covers starting Hermes at boot. `service_health.sh` now fails on
a high restart count so that this shape of problem is visible.

## Bot Fleet Architecture

This repository declares a Hermes bot fleet: the **default** agent plus three
named profiles — **coder**, **homelab**, and **life**. The main agent is the
root `~/.hermes` installation (the `default` profile is a reserved name, so
it is never a directory under `profiles/`); the others are isolated profiles
under `~/.hermes/profiles/<name>/`, each with its own sessions, memory, cron
and skills.

### Bot Roles

| Bot | Model | Provider | Role |
|-----|-------|----------|------|
| **default** | `Qwen4-35B-A3B-UD-Q4_K_XL-Loom` | `snoc-strix` | Main oversight, complex debugging, architecture decisions, escalation point |
| **coder** | `MiniCPM5-15B-A2.5B-GGUF-Q4_K_M` | `snoc-gaming` | Fast iteration, boilerplate generation, CI fixes (RX 9070 XT); falls back to `snoc-strix` when the gaming PC is off |
| **homelab** | `qwen3.5-4b-FLM` | `snoc-strix` | Quick home lab lookups over a shell: service status, disk space, recent logs |
| **life** | `qwen3.5-4b-FLM` | `snoc-strix` | General chat and web lookups for everyday personal questions |

That is what the agents are today, not what was planned for them on
2026-12-20. Homelab and Life have no MCP servers and no scheduled jobs,
and the stock skills for Docker, Grafana, Firefly III, the calendar and
Home Assistant are not installed on them. The default agent holds the MCP
servers, those skills, WhatsApp and every scheduled job, so monitoring,
finances, the calendar and the morning briefing are its work. The
descriptions the models route by say the same, and are in
[`agents.yaml`](./agents.yaml).

### Where the settings live

Routing is declared once, in this repository:

- `models.yaml` — `profile_overrides` routes each named profile (model,
  provider, optional fallback); the `model:` block routes the main agent.
  `apply-model-config.py` strips `profile_overrides` before writing the main
  config, so one review sees every model decision in the fleet.
- `profiles/<name>/overlay.yaml` — everything else a profile needs. Merged
  under the routing block, so an overlay can never reroute a profile.

`~/.hermes/profiles/<name>/config.yaml` is generated from those two and is
never edited in place; the next apply rewrites it. `SOUL.md`, `skills/`,
`sessions/` and the wrapper script are provisioned by `hermes profile create`
and are not this repository's to own.

What each agent is for and is called is in [`agents.yaml`](./agents.yaml),
and goes into each agent's `profile.yaml`, not its `config.yaml`. See
[Agents](#agents).

### Deployment

```bash
# Provision (hermes profile create) and configure every fleet profile
./hermes/deploy.sh --profile-all

# The same for one profile; an undeclared name is refused
./hermes/deploy.sh --profile coder

# Ordinary deploy: re-asserts the main config and any profiles that exist,
# and skips the ones that were never provisioned
./hermes/deploy.sh
```

A profile no overlay names is exactly how a second resident model appears,
which is why provisioning refuses undeclared names and `apply-model-config.py`
skips profiles that have no `config.yaml`.

The first deploy of a new profile ends with a plugin failure: the deploy
copies in the plugins this folder carries and enables what `plugins.yaml`
gives every agent, but it never installs from the catalog. Run the
command the check prints (today that is
`hermes -p <name> plugins install hermes-memory-wiki --enable --yes-deps`)
and then `./deploy.sh` again.

### CLI

```bash
coder chat                        # the wrapper hermes profile create installs
hermes -p coder chat              # or through the main CLI
hermes -p coder chat -q 'Reply: OK'   # quick model check
```

### Model Constraints

- `agent.reasoning_overrides` turns thinking off for `qwen3.5-4b-FLM`
  only, in every profile. Hermes asks for reasoning by default and the
  4B thinks when asked: with it on, a 500-token cap went entirely to
  reasoning with no answer. `models.yaml` has the measurement.
- `agent.reasoning_effort: none` turns thinking off for the main agent
  and, through the shared `agent:` block, every profile. loom reuses a
  finished row only when the next prompt starts with the tokens it
  consumed, and thinking tokens are dropped from history, so a thinking
  turn forfeits the cache: 29 s median against 2.4 s at 98% cached over
  3 sessions of 40k tokens. Deliberate reasoning goes to the `think`
  delegation route (the strix 35B, `reasoning_effort: high`),
  and `delegation.reasoning_effort: high` makes other children think.
- `minimum_context_length: 32768` is pushed into every profile from the
  shared `agent:` block, so a profile can never settle below the floor the
  cross-host fallback needs.
- `supports_vision` follows each profile's own model and provider: claiming
  vision on a text-only model makes Hermes send image parts the endpoint
  rejects. The lookup is under the profile's own provider — the coder bot
  routes to `snoc-gaming`, whose models table is a different one.
- The main agent keeps the three-entry fallback chain (the strix 4B, then
  amd-laptop's copy of the 35B, then the gaming 15B); the coder profile
  carries its own single fallback to `snoc-strix`, because its primary
  host is the one that is often powered off. Image generation
  (`Flux-2-Klein-4B`) is a separate Lemonade slot, not a profile concern.

### Delegation routes

The `advanced-delegation` plugin (enabled in [`plugins.yaml`](./plugins.yaml))
gives `delegate_task` per-child routing, declared in `models.yaml` under
`delegation.backend` / `delegation.backends` so every apply re-asserts it:

- **Model routes** (the active mode): `fast` runs a child on the 4B FLM,
  which serves from strix's **NPU** — a compute unit beside the GPU, so
  delegated work there does not slow the main model; `code` runs it on
  MiniCPM5-15B on snoc-gaming with the strix 4B as the route's own
  fallback; a task that picks no route runs on the parent's model, the
  resident 35B.
- **Profile routes** (configured; `/delegation` switches to them): a child
  runs *as* coder, homelab or life, with that profile's own config, skills
  and fallback chains.

Route edits made through `hermes delegation config` land in the live
config; the next `./deploy.sh` overwrites them from `models.yaml`, like
everything else here.
