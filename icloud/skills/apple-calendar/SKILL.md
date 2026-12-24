---
name: apple-calendar
description: >-
  Read and create Apple Calendar events via iCloud CalDAV.
version: 1.2.0
author: Stephen Bates
license: MIT
platforms: [linux]
required_credential_files:
  - path: ~/.hermes/secrets/icloud-apple-id.txt
    description: Apple ID email (for CalDAV create/fallback)
  - path: ~/.hermes/secrets/icloud-caldav-app-password.txt
    description: iCloud app-specific password (for CalDAV)
metadata:
  hermes:
    tags: [Calendar, Apple, iCloud, CalDAV, Scheduling]
---

# Apple Calendar

Stephen uses **Apple Calendar via iCloud**. CalDAV
(`caldav.icloud.com`, app-specific password) is the read and write path.
The local ICS cache under `~/.calendars/icloud/` is DEAD — empty on every
host as of 2026-12-23; do not rely on it. For the rest of the iCloud
surface (photos on-demand, notes, contacts, reminders) see the
`apple-icloud` skill.

Repo-owned: `~/Projects/batesste-homesetup/icloud/skills/apple-calendar/`
— deploy.sh installs this skill; edit the repo copy, never the live one
by hand. Scripts run on the Hermes venv Python (caldav/icalendar/dateutil
live there).

## Credentials

| File | Purpose |
|------|---------|
| `~/.hermes/secrets/icloud-apple-id.txt` | Apple ID email |
| `~/.hermes/secrets/icloud-caldav-app-password.txt` | App-specific password |

Create app passwords at [appleid.apple.com][appleid] under Sign-In and
Security → App-Specific Passwords. Full setup walkthrough in
`references/setup-notes.md`.

## Scripts

Run with the Hermes venv Python:

```bash
PY=~/.hermes/hermes-agent/venv/bin/python
SKILL=~/.hermes/skills/custom/apple-calendar/scripts

# Today's schedule (local ICS, fast)
$PY $SKILL/calendar_list.py --start today --end today

# Next 7 days
$PY $SKILL/calendar_list.py --start today --end +7d

# JSON output
$PY $SKILL/calendar_list.py --start today --end +7d --json

# CalDAV only (when local ICS is stale)
$PY $SKILL/calendar_list.py --start today --end +7d --source caldav

# Create event (requires explicit --confirm)
$PY $SKILL/calendar_create.py "Dentist" "2026-06-10T14:00" --confirm
```

## Read strategy

1. **iCloud CalDAV** — the only live path. Requires the app-specific
   password in `~/.hermes/secrets/icloud-caldav-app-password.txt`.
2. A CalDAV **403** with a known-good password may be a stale app password
   or an IP-level block — regenerate the password first
   (appleid.apple.com), then retest from another host. The `apple-icloud`
   skill's `icloudctl.py status` probes this layer too.

## Empty results are not "no events"

This skill fails silently in one specific way: with no CalDAV credentials
and an empty or stale ICS cache, it returns zero events, which reads
exactly like a free day. Always check whether the result set is empty for
the whole window, and if it is, say the cache may be stale and that CalDAV
credentials are needed for live data — never report it as an empty
calendar.

Troubleshooting for CalDAV failures, empty results and cache staleness is
in `references/troubleshooting.md`.

## Write guard

Never create events without explicit user confirmation. Always pass
`--confirm` to `calendar_create.py`.

Default local write calendar folder:
`7033612d7e43490af623b48971511854c66c22bc863c45d09497433ffecc6595`
(Groceries). Override with `--calendar <id-or-name>`.

## Do not use

- `google-workspace` Calendar — Stephen uses Apple, not Google.
- `icalBuddy` — macOS only; this host is Linux.

[appleid]: https://appleid.apple.com
