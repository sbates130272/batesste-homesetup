# iCloud access stack

On-demand access to Stephen's Apple iCloud from the Hermes agent on
snoc-beelink: **photos** (per-asset download, no mirror), **notes**,
**contacts**, **reminders**. Calendar events stay in the `apple-calendar`
skill (CalDAV via the Hermes venv).

## Layout

| Path | Role |
|------|------|
| `skills/apple-icloud/` | the `apple-icloud` Hermes skill: SKILL.md + `icloudctl.py` (photos/notes/contacts/reminders + keepalive probe) |
| `skills/apple-calendar/` | the `apple-calendar` Hermes skill: SKILL.md + CalDAV event scripts (run on the Hermes venv) |
| `systemd/` | user-level keepalive units: a timer fires a oneshot probe every 6 h |
| `requirements.txt` | pinned `pyicloud` + `caldav` for the dedicated venv |
| `deploy.sh` | idempotent re-assert: venv, both skills (default profile + every agent profile), secret-file modes, keepalive timer |

Both skills install to `~/.hermes/skills/custom/<name>/` — edit the repo
copy, never the live one; deploy re-asserts on every run. deploy.sh also
mirrors both skills into **every** agent profile's
`~/.hermes/profiles/<name>/skills/apple/<skill>/` tree (profile agents
load skills from their own tree and never see `~/.hermes/skills`), so
`coder`, `homelab`, `life` and any future profile get them with no manual
copying. Profiles share `$HOME`, so the secrets and the venv are already
shared — one authenticated session serves every agent on the box.

## Auth layers

1. **Web session (pyicloud)** — photos, notes, contacts. One-time
   interactive sign-in (Apple ID password + 2FA); session cookies persist
   in `~/.hermes/secrets/icloud-session/` (mode 700) for ~2 months. The
   password is never stored. Re-run `icloudctl.py auth` when it expires.
2. **CalDAV app-specific password** — reminders (VTODO). Long-lived,
   revocable, scoped; lives in
   `~/.hermes/secrets/icloud-caldav-app-password.txt` (mode 600).

Advanced Data Protection is OFF on this account, so no web-access
consent flow is needed. Photos are **on-demand only by decision**
(2026-12-23): no library mirror on any box — `fetch` downloads one
asset at a time.

## Keep-alive (systemd, repo-owned)

`batesste-icloud-keepalive.{service,timer}` (user units, installed by
deploy.sh; linger is already on for this box) fire a oneshot probe 5 min
after boot and every 6 h:

- the probe (`icloudctl.py keepalive`) exercises the web session with a
  real read-only request, so pyicloud re-saves refreshed cookies and
  re-asserts browser trust on an authenticated-but-untrusted session —
  that is the cookie/trust keep-alive;
- it validates the CalDAV app password;
- it writes the result to `~/.hermes/cache/icloud-keepalive.json`
  (mode 600 — it carries the Apple ID email) with an `exit_code`:
  0 healthy, 2 web session down, 3 CalDAV down, 4 both.

The heartbeat's `service_health.sh` reads that state file: a missing or
stale state, or a non-zero last exit, fails the health check with the
exact remediation. What the timer **cannot** do is create the session —
`auth` is interactive (Apple ID password + 2FA) and belongs to Stephen.
The timer keeps it warm and reports its death within one interval instead
of letting an agent trip over it.

## One-time setup (Stephen, in a terminal)

1. App-specific password: account.apple.com → Sign-In and Security →
   App-Specific Passwords → generate; replace
   `~/.hermes/secrets/icloud-caldav-app-password.txt`; `chmod 600` it.
2. Web session:
   `~/.hermes/venvs/icloud/bin/python ~/.hermes/skills/custom/apple-icloud/scripts/icloudctl.py auth`

Then `./deploy.sh` (re-runnable any time) and check `icloudctl.py status`.

## Deploy

`./deploy.sh [--dry-run]` — re-asserts venv + pinned deps + skill files
(default profile and every agent profile) + secret-file modes + the
keepalive timer/service units. Never creates or rewrites secrets; missing
credentials are reported, not fatal (the timer install is skipped with a
report when the credential files are absent).

## Operational notes

- Web sessions expire ~every 2 months → the keepalive probe notices
  within one 6 h interval and the heartbeat fails with the remediation;
  Stephen re-runs `auth`. No need to watch the cookies by hand.
- A uniform CalDAV 403 (any credentials, real or bogus) means the Apple ID
  email is wrong — check `icloud-apple-id.txt` before touching the password
  (verified 2026-12-24; a placeholder email cost a day of debugging).
- `reminder-add` requires `--confirm`; everything else is read-only.
- The repo carries no secrets; never commit cookie dirs or credential
  files.