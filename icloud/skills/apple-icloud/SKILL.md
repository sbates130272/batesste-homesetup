---
name: apple-icloud
description: Use when reading iCloud photos, notes, contacts, reminders.
version: 1.2.0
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
$PY $CTL keepalive              # probe + record state (systemd timer runs this)
$PY $CTL albums                 # photo libraries + albums + counts
$PY $CTL photos "Family" -n 20  # list assets (id, date, size, filename)
$PY $CTL fetch <asset-id> --album "Family"   # download ONE original
$PY $CTL notes -n 30            # recent notes
$PY $CTL note <note-id>         # full note text
$PY $CTL contacts               # list contacts
$PY $CTL reminders [--list NAME] [--all]
$PY $CTL reminder-add "text" --list NAME --confirm   # the only write
```

### People Collection (snoc-shannon local database)

Access the full People collection (27,637 people, 88,957 faces) from the
local Photos library on snoc-shannon:

```bash
$PY $CTL people-stats           # library statistics
$PY $CTL people-local -n 20     # top 20 people by photo count
$PY $CTL people-local --all -n 20  # include unnamed people
$PY $CTL person-photos-local 90 -n 10  # photos for person ID 90
```

**Boolean queries** with AND, OR, NOT:

```bash
$PY $CTL people-query '395187,31211'      # Angela OR Adrian (by ID)
$PY $CTL people-query '"Angela","Adrian"' # Angela OR Adrian (by name)
$PY $CTL people-query '395187&31211'      # Angela AND Adrian
$PY $CTL people-query '"Angela",!"Stephen"' # Angela AND NOT Stephen
$PY $CTL people-query '395187,31211&!90'  # (Angela OR Adrian) AND NOT Stephen
```

Syntax: comma (`,`) = OR, ampersand (`&`) = AND, exclamation (`!`) = NOT.
Use numeric IDs or quoted names (resolved via ZDISPLAYNAME or ZFULLNAME).
Operator precedence: `&` binds tighter than `,` (parsed left-to-right, `&` first).
For `(A OR B) AND NOT C`, write `'A&!C,B&!C'`.

The iCloud CloudKit API has `CPLPerson`/`CPLFaceCrop` record types but
they are not indexable. The local database approach provides complete
access to all people, including unnamed clusters.

**ZVERIFIEDTYPE semantics** (the "unnamed" marker is more nuanced than it appears):
- `ZVERIFIEDTYPE=1`: Verified/named people (1,433 clusters)
- `ZVERIFIEDTYPE=0`: Unverified (26,204 clusters, but 19,372 have 0 faces — deleted/merged placeholders)
- `ZVERIFIEDTYPE=-2`: Deleted/merged (1,234 clusters, all 0 faces)
- `ZVERIFIEDTYPE=2`: Suggested/pending review (18 clusters, only one has faces)

The "real" unnamed people count is ~6,832 (clusters with actual faces but no name),
not 26,204. Use `ZFACECOUNT > 0` to filter out empty placeholders.

Downloaded photos land in `~/Downloads/icloud/` (or `--out`).

## Keep-alive (systemd timer, repo-owned)

`batesste-icloud-keepalive.timer` (user units, installed by
`icloud/deploy.sh`) fires `icloudctl.py keepalive` 5 min after boot and
every 6 h. The probe exercises the web session so pyicloud re-saves
refreshed cookies and re-asserts browser trust, validates the CalDAV
password, and records the result in
`~/.hermes/cache/icloud-keepalive.json` (mode 600) with an `exit_code`:
0 healthy, 2 web session down, 3 CalDAV down, 4 both. The heartbeat's
`service_health.sh` reads that file and fails with the remediation when
the state is missing, stale (>13 h on an up box), or unhealthy.

- All agent profiles share one session: profiles run as the same user
  with the same `$HOME`, and deploy.sh mirrors this skill into every
  profile's `skills/apple/` tree. No per-profile auth exists or is needed.
- The timer keeps the session warm and reports its death; only Stephen
  can (re-)create it — `auth` is interactive and never runs from an agent.
- Check health cheaply from any session without touching iCloud:
  `cat ~/.hermes/cache/icloud-keepalive.json` (last probe result) or
  `systemctl --user list-timers batesste-icloud-keepalive*`.

## Rules

- `auth` is interactive and belongs to Stephen — never run it from an
  agent session, never ask for or handle the Apple ID password.
- Read-only by default. `reminder-add` only with explicit user
  confirmation + `--confirm`.
- On-demand photos only: `fetch` one asset at a time; no bulk downloads,
  no library mirror, no sync cron.
- Never print or log cookie contents; the session dir is a bearer
  credential (~2 months).
- Empty/failed reads: check `status` first. A uniform CalDAV 403 for ANY
  credentials means the Apple ID email is wrong — see Troubleshooting.

## Troubleshooting

- `web session expired` → Stephen re-runs `auth` in a terminal.
- **CalDAV 403 on every request (real or bogus credentials alike) → the
  Apple ID email is wrong, not the password.** Verified 2026-12-24: a
  placeholder email produced a uniform empty 403 while anonymous requests
  still got a proper 401 challenge, and IMAP auth failed identically.
  Check `~/.hermes/secrets/icloud-apple-id.txt` first. Only after the
  email is confirmed: regenerate the app password (account.apple.com →
  Sign-In and Security → App-Specific Passwords; format
  `xxxx-xxxx-xxxx-xxxx`, 19 chars). IP-level block is the rare last
  resort — retest from another host.
- `album not found` → `albums` lists exact names/ids.
- Stack docs: `~/Projects/batesste-homesetup/icloud/README.md`.

## Verified iCloud quirks (2026-12-24)

- **Reminders VTODO 500**: `get_todos(include_completed=False)` makes
  iCloud answer a bare 500. Always fetch with `include_completed=True`
  and filter completed items client-side (icloudctl does this).
- **Sharding red herring**: `x-apple-user-partition` varies per request
  (36, 67, …) — per-request sharding, not account state. The entry URL
  `caldav.icloud.com` works; the `pNN-caldav.icloud.com` shard hosts are
  not needed.
- **No CardDAV**: `carddav.icloud.com` does not resolve, and the caldav
  lib has no addressbook support. Contacts go through the pyicloud web
  session (`icloudctl contacts`).
- **App passwords**: 19 chars `xxxx-xxxx-xxxx-xxxx` (lowercase + digits).
  Generating a fresh one does not fix a wrong email address.

## People/Faces data — two access paths

### Path 1: Full collection via local Photos.sqlite (preferred)

The complete People collection — named AND unnamed/unlinked faces — lives in the
local Photos library database on **snoc-shannon** (macOS, SSH as `batesste`).
Query it with `scripts/extract_people.py` (stats / list / all / photos) or raw
sqlite3 over SSH. This is the only way to see unnamed people (~26k of them in
Stephen's library, vs 5 person-albums via the API).

```bash
ssh batesste@snoc-shannon 'sqlite3 -readonly ~/Pictures/Photos\ Library.photoslibrary/database/Photos.sqlite "SELECT COUNT(*) FROM ZPERSON"'
```

Schema, key tables (ZPERSON / ZDETECTEDFACE / ZASSET), and ready-made queries:
`references/photos-sqlite.md`. Pitfalls: always `-readonly` (Photos app holds
the DB); the path contains a space — escape it in every shell layer; timestamps
are Core Data epoch (2001-01-01), not Unix.

**ZVERIFIEDTYPE semantics** (the "unnamed" marker is more nuanced than it appears):
- `ZVERIFIEDTYPE=1`: Verified/named people (1,433 clusters)
- `ZVERIFIEDTYPE=0`: Unverified (26,204 clusters, but 19,372 have 0 faces — deleted/merged placeholders)
- `ZVERIFIEDTYPE=-2`: Deleted/merged (1,234 clusters, all 0 faces)
- `ZVERIFIEDTYPE=2`: Suggested/pending review (18 clusters, only one has faces)

The "real" unnamed people count is ~6,832 (clusters with actual faces but no name),
not 26,204. Use `ZFACECOUNT > 0` to filter out empty placeholders.

### Path 2: Album structure via pyicloud (API-only, no SSH)

iCloud exposes only people who have a person sub-album under the "People"
`PhotoAlbumFolder`. `icloudctl.py people` / `person-photos "Name"` list them.
This is a partial view — it misses every unnamed cluster.

```python
photos = svc.photos
albums = photos.albums
people_album = next(a for a in albums if getattr(a, 'name', None) == 'People')
person_albums = [a for a in albums if getattr(a, '_parent_id', None) == people_album.id]
```

Counting photos per album requires iteration and is slow; use `person-photos -n`
to sample. For the full collection, use Path 1 instead.

**Why not CloudKit queries?** The CloudKit database (`com.apple.photos.cloud`)
has `CPLPerson` and `CPLFaceCrop` record types, but they are **not indexable**
(FIELD_NOT_QUERYABLE on `/records/query`), and 50 pages (~10,000 records) of
change-history enumeration surfaced zero of them — only CPLAsset, CPLMaster,
CPLContainerRelation. Only PrimarySync and SharedSync zones exist.

**Confirmed dead ends** (do not retry):
- `CPLPerson`, `CPLFaceCrop`, `CPLAlbum` — exist but "not marked indexable"
- `CPLPersonByPositionLive`, `CPLPersonLive`, `CPLFaceByPositionLive`, `CPLFaceLive`,
  `CPLPersonByAssetDate`, `CPLFaceByAssetDate`, `CPLPersonCluster`, `CPLFaceCluster` — NOT_FOUND
- `people` field in CPLAsset records — exists but empty
- `photosws` endpoint (pNN-photosws.icloud.com) — no accessible People endpoints
- Change-history enumeration — no People records in the change stream