---
name: apple-icloud
description: Use when reading iCloud photos, notes, contacts, reminders.
version: 1.0.0
author: Stephen Bates
license: MIT
platforms: [linux]
required_credential_files:
  - path: ~/.hermes/secrets/icloud-apple-id.txt
    description: Apple ID email (both auth layers)
  - path: ~/.hermes/secrets/icloud-caldav-app-password.txt
    description: iCloud app-specific password (reminders via CalDAV)
  - path: ~/.hermes/secrets/icloud-session/
    description: pyicloud web-session cookies (created by `icloudctl.py auth`; ~2-month lifetime)
metadata:
  hermes:
    tags: [Apple, iCloud, Photos, Notes, Contacts, Reminders]
---

# Apple iCloud (on-demand)

Stephen's Apple iCloud via the `icloudctl` CLI. Repo-owned:
`~/Projects/batesste-homesetup/icloud/` — deploy.sh installs this skill
and the script; edit the repo copy, never the live one by hand.

## Two auth layers

| Layer | Services | Credential | Lifetime |
|-------|----------|-----------|----------|
| pyicloud web session | photos, notes, contacts | one-time interactive `auth` (password + 2FA) → cookies in `~/.hermes/secrets/icloud-session/` (700) | ~2 months |
| CalDAV app password | reminders (VTODO) | `~/.hermes/secrets/icloud-caldav-app-password.txt` (600) | until revoked |

Calendar **events** are the `apple-calendar` skill's job (CalDAV via the
Hermes venv) — not this skill. ADP is OFF on this account. Photos are
**on-demand only** (decision 2026-12-23): never mirror the library.

## Commands

Run with the dedicated venv python:

```bash
PY=~/.hermes/venvs/icloud/bin/python
CTL=~/.hermes/skills/custom/apple-icloud/scripts/icloudctl.py

$PY $CTL status                 # health-check both auth layers
$PY $CTL albums                 # photo libraries + albums + counts
$PY $CTL photos "Family" -n 20  # list assets (id, date, size, filename)
$PY $CTL fetch <asset-id> --album "Family"   # download ONE original
$PY $CTL notes -n 30            # recent notes
$PY $CTL note <note-id>         # full note text
$PY $CTL contacts               # list contacts
$PY $CTL reminders [--list NAME] [--all]
$PY $CTL reminder-add "text" --list NAME --confirm   # the only write
```

Downloaded photos land in `~/Downloads/icloud/` (or `--out`).

## Rules

- `auth` is interactive and belongs to Stephen — never run it from an
  agent session, never ask for or handle the Apple ID password.
- Read-only by default. `reminder-add` only with explicit user
  confirmation + `--confirm`.
- On-demand photos only: `fetch` one asset at a time; no bulk downloads,
  no library mirror, no sync cron.
- Never print or log cookie contents; the session dir is a bearer
  credential (~2 months).
- Empty/failed reads: check `status` first. A CalDAV 403 with a
  known-good app password may be an IP block — retest from another host.

## Troubleshooting

- `web session expired` → Stephen re-runs `auth` in a terminal.
- CalDAV 403 → stale app password (regenerate at appleid.apple.com) or
  IP-level block (retest from another host, e.g. snoc-gaming).
- `album not found` → `albums` lists exact names/ids.
- Stack docs: `~/Projects/batesste-homesetup/icloud/README.md`.