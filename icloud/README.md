# iCloud access stack

On-demand access to Stephen's Apple iCloud from the Hermes agent on
snoc-beelink: **photos** (per-asset download, no mirror), **notes**,
**contacts**, **reminders**. Calendar events stay in the `apple-calendar`
skill (CalDAV via the Hermes venv).

## Layout

| Path | Role |
|------|------|
| `skills/apple-icloud/` | the `apple-icloud` Hermes skill: SKILL.md + `icloudctl.py` (photos/notes/contacts/reminders) |
| `skills/apple-calendar/` | the `apple-calendar` Hermes skill: SKILL.md + CalDAV event scripts (run on the Hermes venv) |
| `requirements.txt` | pinned `pyicloud` + `caldav` for the dedicated venv |
| `deploy.sh` | idempotent re-assert: venv, both skills, secret-file modes |

Both skills install to `~/.hermes/skills/custom/<name>/` — edit the repo
copy, never the live one; deploy re-asserts on every run. The `life`
profile also carries both skills (manual copy into
`~/.hermes/profiles/life/skills/apple/`); re-copy after profile rebuilds
— deploy.sh only touches the default profile.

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

## One-time setup (Stephen, in a terminal)

1. App-specific password: account.apple.com → Sign-In and Security →
   App-Specific Passwords → generate; replace
   `~/.hermes/secrets/icloud-caldav-app-password.txt`; `chmod 600` it.
2. Web session:
   `~/.hermes/venvs/icloud/bin/python ~/.hermes/skills/custom/apple-icloud/scripts/icloudctl.py auth`

Then `./deploy.sh` (re-runnable any time) and check `icloudctl.py status`.

## Deploy

`./deploy.sh [--dry-run]` — re-asserts venv + pinned deps + skill files +
secret-file modes. Never creates or rewrites secrets; missing credentials
are reported, not fatal.

## Operational notes

- Web sessions expire ~every 2 months → Stephen re-runs `auth`.
- A uniform CalDAV 403 (any credentials, real or bogus) means the Apple ID
  email is wrong — check `icloud-apple-id.txt` before touching the password
  (verified 2026-12-24; a placeholder email cost a day of debugging).
- `reminder-add` requires `--confirm`; everything else is read-only.
- The repo carries no secrets; never commit cookie dirs or credential
  files.