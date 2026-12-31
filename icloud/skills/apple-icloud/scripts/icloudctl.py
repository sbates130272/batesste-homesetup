#!/usr/bin/env python3
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
"""icloudctl — on-demand Apple iCloud access for Hermes (Stephen's homelab).

Auth layers
-----------
1. Web session (pyicloud): photos, notes, contacts.
   One-time interactive sign-in (`icloudctl auth`, run by Stephen in a
   terminal: Apple ID password + 2FA). Session cookies persist in
   ~/.hermes/secrets/icloud-session/ (mode 700) and expire ~every 2 months;
   re-run `auth` when they do. The password is never stored anywhere.
2. CalDAV app-specific password: reminders (and calendar, via the
   apple-calendar skill). Stored in ~/.hermes/secrets/icloud-caldav-app-password.txt.

Safety
------
Read-only by default. The only write command (reminder-add) requires
--confirm. Nothing here ever prints or writes the Apple ID password or
cookie values.

Examples
--------
  icloudctl.py auth                  # one-time interactive session setup
  icloudctl.py status                # health-check both auth layers
  icloudctl.py albums                # photo libraries + albums
  icloudctl.py photos "Family" -n 20
  icloudctl.py fetch <asset-id> --album "Family"
  icloudctl.py notes -n 30
  icloudctl.py note <note-id>
  icloudctl.py contacts
  icloudctl.py reminders --list Groceries
  icloudctl.py reminder-add "Buy oat milk" --list Groceries --confirm
"""

from __future__ import annotations

import argparse
import contextlib
import getpass
import io
import json
import os
import sys
from datetime import datetime
from pathlib import Path

SECRETS = Path.home() / ".hermes" / "secrets"
APPLE_ID_FILE = SECRETS / "icloud-apple-id.txt"
APP_PW_FILE = SECRETS / "icloud-caldav-app-password.txt"
SESSION_DIR = SECRETS / "icloud-session"
CALDAV_URL = "https://caldav.icloud.com/"
DEFAULT_PHOTO_DIR = Path.home() / "Downloads" / "icloud"


def die(msg: str, code: int = 1) -> None:
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(code)


def read_apple_id() -> str:
    if not APPLE_ID_FILE.is_file():
        die(f"missing Apple ID file: {APPLE_ID_FILE}")
    uid = APPLE_ID_FILE.read_text().strip()
    if not uid:
        die(f"empty Apple ID file: {APPLE_ID_FILE}")
    return uid


def read_app_password() -> str:
    if not APP_PW_FILE.is_file():
        die(f"missing app-password file: {APP_PW_FILE}")
    pw = APP_PW_FILE.read_text().strip()
    if not pw:
        die(f"empty app-password file: {APP_PW_FILE}")
    return pw


def ensure_session_dir(create: bool = False) -> None:
    if create:
        SESSION_DIR.mkdir(parents=True, exist_ok=True)
        os.chmod(SESSION_DIR, 0o700)
    elif not SESSION_DIR.is_dir():
        die(f"no web session yet — run interactively: {sys.argv[0]} auth")


def emit(obj, as_json: bool, text: str) -> None:
    if as_json:
        print(json.dumps(obj, indent=2, default=str))
    else:
        print(text)


def fmt_size(n) -> str:
    if not n:
        return "?"
    n = int(n)
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024:
            return f"{n:.0f}{unit}" if unit == "B" else f"{n:.1f}{unit}"
        n /= 1024
    return f"{n:.1f}TB"


# --------------------------------------------------------------------------
# web session (pyicloud): photos / notes / contacts
# --------------------------------------------------------------------------

def get_web_service(probe: bool = True):
    """Build a pyicloud service from persisted cookies (no password)."""
    try:
        from pyicloud import PyiCloudService
    except ImportError:
        die("pyicloud not installed — use ~/.hermes/venvs/icloud/bin/python")
    ensure_session_dir()
    apple_id = read_apple_id()
    try:
        svc = PyiCloudService(
            apple_id,
            cookie_directory=str(SESSION_DIR),
            with_family=False,
            locate=False,
        )
    except Exception as exc:  # expired/missing cookies, network, lockout
        die(
            f"web session unusable ({type(exc).__name__}: {exc}). "
            f"Run interactively: {sys.argv[0]} auth"
        )
    if probe:
        try:
            status = svc.get_auth_status()
        except Exception:
            status = {"authenticated": False}
        if not status.get("authenticated"):
            die(
                "web session expired or not trusted — run interactively: "
                f"{sys.argv[0]} auth"
            )
    return svc


def iter_libraries(svc):
    """Yield (name, library) for non-shared-stream photo libraries."""
    libs = {}
    try:
        libs = svc.photos.libraries or {}
    except Exception as exc:
        die(f"could not list photo libraries ({type(exc).__name__}: {exc})")
    for name, lib in libs.items():
        if type(lib).__name__ == "PhotoStreamLibrary":
            continue  # shared stream, not the primary library
        yield name, lib


def find_album(svc, query: str):
    """Find an album by name (case-insensitive) or id across libraries."""
    matches = []
    for lib_name, lib in iter_libraries(svc):
        try:
            albums = lib.albums
        except Exception as exc:
            print(f"warn: library {lib_name!r} unreadable: {exc}", file=sys.stderr)
            continue
        for album in albums:
            try:
                if query.lower() == str(album.name).lower() or query == str(album.id):
                    matches.append((lib_name, album))
            except Exception:
                continue
    return matches


def cmd_auth(args) -> None:
    """One-time interactive sign-in. Run by Stephen in a real terminal."""
    if not sys.stdin.isatty():
        die("auth must run interactively in a terminal (not via an agent)")
    try:
        from pyicloud import PyiCloudService
    except ImportError:
        die("pyicloud not installed — use ~/.hermes/venvs/icloud/bin/python")

    apple_id = read_apple_id()
    ensure_session_dir(create=True)
    print(f"Apple ID: {apple_id}")
    print("Password is used in-memory only and never stored.")
    pw = getpass.getpass("Apple ID password: ")
    if not pw:
        die("empty password")

    try:
        svc = PyiCloudService(
            apple_id, pw, cookie_directory=str(SESSION_DIR),
            with_family=False, locate=False,
        )
    except Exception as exc:
        die(f"login failed ({type(exc).__name__}: {exc})")

    # --- 2FA (current Apple flow) ---
    if getattr(svc, "requires_2fa", False):
        notice = getattr(svc, "two_factor_delivery_notice", None)
        if notice:
            print(notice)
        method = getattr(svc, "two_factor_delivery_method", "unknown")
        print(f"2FA delivery: {method}")
        if method == "security_key":
            die("this challenge requires a security key; connect one and retry")
        for attempt in range(3):
            try:
                code = input("2FA code: ").strip()
                ok = svc.validate_2fa_code(code)
            except Exception as exc:
                print(f"validation problem ({type(exc).__name__}); requesting a new code")
                try:
                    svc.request_2fa_code()
                except Exception:
                    pass
                continue
            if ok:
                break
            left = 2 - attempt
            if left <= 0:
                die("2FA failed after 3 attempts")
            print(f"invalid code, {left} attempt(s) left")
        else:
            die("2FA failed")
    elif getattr(svc, "requires_2sa", False):
        # legacy two-step auth (unlikely on modern accounts)
        devices = list(getattr(svc, "trusted_devices", None) or [])
        if not devices:
            die("2SA required but no trusted devices available")
        for i, d in enumerate(devices):
            label = "SMS" if d.get("phoneNumber") else "device"
            print(f"  {i}: {label} {d.get('deviceDisplayName', '')}")
        idx = int(input("device index: ") or 0)
        if not svc.send_verification_code(devices[idx]):
            die("failed to send 2SA code")
        if not svc.validate_verification_code(devices[idx], input("2SA code: ").strip()):
            die("2SA code rejected")

    if not svc.is_trusted_session:
        if not svc.trust_session():
            die("could not trust the session; cookies may not persist")

    try:
        status = svc.get_auth_status()
    except Exception:
        status = {}
    print(f"session authenticated: {status.get('authenticated', '?')}")
    print(f"cookies: {SESSION_DIR} (mode 700)")
    print("done — sessions typically last ~2 months, then re-run: icloudctl.py auth")


KEEPALIVE_STATE = SECRETS.parent / "cache" / "icloud-keepalive.json"


def _capture_die(fn, *args, **kwargs):
    """Run fn; on die() (SystemExit) return (None, captured-message).

    die() prints the reason to stderr and exits 1, so str(SystemExit)
    is useless -- redirect stderr to recover the message for the state
    file that the heartbeat health check reads.
    """
    buf = io.StringIO()
    try:
        with contextlib.redirect_stderr(buf):
            return fn(*args, **kwargs), None
    except SystemExit:
        return None, buf.getvalue().strip() or "exited without message"


def probe_auth_layers() -> dict:
    """Probe both auth layers without dying; return a status dict.

    Exercises the web session with a real (read-only) request when the
    session directory exists -- pyicloud re-saves refreshed cookies on
    every authenticated call, so this doubles as the cookie keep-alive
    the systemd timer runs. Never raises: every failure becomes a field
    in the returned dict, because callers (keepalive, status) report
    rather than die.
    """
    out: dict = {}
    out["apple_id"], err = _capture_die(read_apple_id)
    if err:
        out["apple_id_error"] = err

    # web session layer (photos / notes / contacts)
    out["web_session_dir"] = str(SESSION_DIR)
    out["web_session_exists"] = SESSION_DIR.is_dir()
    if out["web_session_exists"] and out.get("apple_id"):
        svc, err = _capture_die(get_web_service)
        if err:
            out["web_authenticated"] = False
            out["web_error"] = err
        else:
            out["web_authenticated"] = True
            try:
                trusted = bool(getattr(svc, "is_trusted_session", False))
                if not trusted:
                    # Re-assert browser trust on an already-authenticated
                    # session -- no password involved. If Apple wants a
                    # code this simply fails and we report untrusted.
                    trusted = bool(svc.trust_session()) or bool(
                        getattr(svc, "is_trusted_session", False))
                out["web_trusted"] = trusted
            except Exception as exc:
                out["web_trusted"] = False
                out["web_trust_error"] = f"{type(exc).__name__}: {exc}"
            try:
                out["photo_libraries"] = [n for n, _ in iter_libraries(svc)]
            except (Exception, SystemExit):
                out["photo_libraries"] = "error"
            try:
                one = next(iter(svc.notes.recents(limit=1)), None)
                out["notes_ok"] = True
                out["notes_sample_title"] = (one.title if one else None)
            except (Exception, SystemExit) as exc:
                out["notes_ok"] = False
                out["notes_error"] = f"{type(exc).__name__}: {exc}"
    else:
        out["web_authenticated"] = False
        out["web_error"] = ("no session dir — run: icloudctl.py auth (interactive)"
                            if not out["web_session_exists"]
                            else "apple id unreadable")

    # CalDAV layer (reminders VTODO + calendar via apple-calendar skill)
    try:
        import caldav
        pw, err = _capture_die(read_app_password)
        if err:
            raise RuntimeError(err)
        client = caldav.DAVClient(url=CALDAV_URL,
                                  username=out.get("apple_id"),
                                  password=pw)
        principal = client.principal()
        cals = principal.calendars()
        out["caldav_ok"] = True
        out["caldav_calendars"] = len(cals)
        out["caldav_names"] = [cal_name_of(c) for c in cals]
    except Exception as exc:
        out["caldav_ok"] = False
        code = getattr(exc, "code", None)
        hint = ""
        if code == 403:
            hint = " (403: stale app password, or IP-level block — retest from another host)"
        out["caldav_error"] = f"{type(exc).__name__}{hint}: {exc}"
    return out


def cmd_keepalive(args) -> None:
    """Probe both layers, record state, exit non-zero when degraded.

    Run by the batesste-icloud-keepalive timer (icloud/deploy.sh).
    Exit codes: 0 healthy, 2 web session down, 3 CalDAV down,
    4 both down. The probe itself exercises the web session so pyicloud
    re-saves refreshed cookies — that is the keep-alive.
    """
    out = probe_auth_layers()
    out["checked_at"] = datetime.now().astimezone().isoformat(timespec="seconds")

    web_ok = bool(out.get("web_authenticated"))
    cal_ok = bool(out.get("caldav_ok"))
    if web_ok and cal_ok:
        code = 0
    elif not web_ok and not cal_ok:
        code = 4
    elif not web_ok:
        code = 2
    else:
        code = 3
    out["exit_code"] = code
    out["healthy"] = code == 0

    KEEPALIVE_STATE.parent.mkdir(parents=True, exist_ok=True)
    KEEPALIVE_STATE.write_text(json.dumps(out, indent=2, default=str) + "\n")
    os.chmod(KEEPALIVE_STATE, 0o600)  # carries the Apple ID email

    emit(out, args.json,
         f"icloud keepalive: {'healthy' if code == 0 else f'degraded (exit {code})'}\n"
         + "\n".join(f"  {k}: {v}" for k, v in out.items()))
    sys.exit(code)


def cmd_status(args) -> None:
    out = probe_auth_layers()
    emit(out, args.json,
         "\n".join(f"{k}: {v}" for k, v in out.items()))


def cmd_albums(args) -> None:
    svc = get_web_service()
    rows = []
    for lib_name, lib in iter_libraries(svc):
        try:
            for album in lib.albums:
                try:
                    count = len(album)
                except Exception:
                    count = None
                rows.append({
                    "library": lib_name,
                    "album": str(album.name),
                    "id": str(album.id),
                    "count": count,
                })
        except Exception as exc:
            print(f"warn: library {lib_name!r}: {exc}", file=sys.stderr)
    if args.json:
        emit(rows, True, "")
        return
    if not rows:
        print("(no albums found)")
        return
    for r in rows:
        print(f"{r['album']:<40} {str(r['count'] or '?'):>7} items   [{r['library']}]  id={r['id']}")


def cmd_photos(args) -> None:
    svc = get_web_service()
    matches = find_album(svc, args.album)
    if not matches:
        die(f"album not found: {args.album!r} (see: icloudctl.py albums)")
    lib_name, album = matches[0]
    rows = []
    for i, asset in enumerate(album):
        if args.limit and i >= args.limit:
            break
        try:
            rows.append({
                "id": str(asset.id),
                "filename": str(asset.filename),
                "size": fmt_size(getattr(asset, "size", None)),
                "date": str(getattr(asset, "asset_date", None)
                            or getattr(asset, "created", None)),
                "type": str(getattr(asset, "item_type", "?")),
                "live_photo": bool(getattr(asset, "is_live_photo", False)),
            })
        except Exception as exc:
            print(f"warn: asset {i}: {exc}", file=sys.stderr)
    if args.json:
        emit({"library": lib_name, "album": str(album.name), "assets": rows}, True, "")
        return
    print(f"album: {album.name}  [library {lib_name}]  showing {len(rows)}")
    for r in rows:
        flag = " (live)" if r["live_photo"] else ""
        print(f"  {r['id']}  {r['date'][:10]:<12} {r['size']:>8}  {r['filename']}{flag}")


def cmd_fetch(args) -> None:
    svc = get_web_service()
    if args.album:
        matches = find_album(svc, args.album)
        if not matches:
            die(f"album not found: {args.album!r}")
        albums = [matches[0][1]]
    else:
        albums = []
        for _, lib in iter_libraries(svc):
            try:
                albums.extend(lib.albums)
            except Exception:
                continue

    target = None
    for album in albums:
        try:
            for asset in album:
                ids = {str(getattr(asset, "id", "")),
                       str(getattr(asset, "master_id", "")),
                       str(getattr(asset, "asset_id", ""))}
                if args.asset_id in ids:
                    target = asset
                    break
        except Exception:
            continue
        if target is not None:
            break
    if target is None:
        die(f"asset not found: {args.asset_id!r} (find ids via: icloudctl.py photos ALBUM)")

    filename = str(getattr(target, "filename", None) or f"{args.asset_id}.bin")
    filename = os.path.basename(filename).replace("/", "_") or f"{args.asset_id}.bin"

    out = Path(args.out).expanduser() if args.out else DEFAULT_PHOTO_DIR / filename
    if out.is_dir() or str(out).endswith("/"):
        out = Path(args.out).expanduser() / filename if args.out else DEFAULT_PHOTO_DIR / filename
    out.parent.mkdir(parents=True, exist_ok=True)

    size = getattr(target, "size", None)
    print(f"downloading {filename} ({fmt_size(size)}) from {args.version} ...",
          file=sys.stderr)
    try:
        data = target.download(version=args.version)
    except Exception as exc:
        die(f"download failed ({type(exc).__name__}: {exc})")
    if not data:
        die("server returned no data for this asset")
    out.write_bytes(data)
    print(str(out))


def cmd_notes(args) -> None:
    svc = get_web_service()
    try:
        notes = svc.notes.recents(limit=max(args.limit, 200))
    except Exception as exc:
        die(f"could not fetch notes ({type(exc).__name__}: {exc})")
    rows = []
    for n in notes:
        if getattr(n, "is_deleted", False):
            continue
        if args.folder and args.folder.lower() not in str(
                getattr(n, "folder_name", "") or "").lower():
            continue
        rows.append({
            "id": str(n.id),
            "title": n.title,
            "folder": getattr(n, "folder_name", None),
            "modified": str(getattr(n, "modified_at", None)),
            "locked": bool(getattr(n, "is_locked", False)),
            "snippet": (getattr(n, "snippet", None) or "")[:80],
        })
        if len(rows) >= args.limit:
            break
    if args.json:
        emit(rows, True, "")
        return
    for r in rows:
        lock = " [locked]" if r["locked"] else ""
        print(f"  {r['id']}  {(r['modified'] or '')[:16]:<17} "
              f"({r['folder'] or '?'}){lock}  {r['title'] or '(untitled)'}")


def cmd_note(args) -> None:
    svc = get_web_service()
    try:
        note = svc.notes.get(args.note_id)
    except Exception as exc:
        die(f"could not fetch note ({type(exc).__name__}: {exc})")
    if args.json:
        emit({
            "id": str(note.id),
            "title": note.title,
            "folder": getattr(note, "folder_name", None),
            "modified": str(getattr(note, "modified_at", None)),
            "text": note.text,
            "has_attachments": getattr(note, "has_attachments", None),
        }, True, "")
        return
    print(f"# {note.title or '(untitled)'}  [{getattr(note, 'folder_name', '?')}]")
    print(f"# modified: {getattr(note, 'modified_at', '?')}")
    print()
    print(note.text if note.text else (note.html or "(no readable text — locked?)"))


def cmd_contacts(args) -> None:
    svc = get_web_service()
    try:
        all_contacts = svc.contacts.all or []
    except Exception as exc:
        die(f"could not fetch contacts ({type(exc).__name__}: {exc})")
    rows = []
    for c in all_contacts:
        if not isinstance(c, dict):
            raw = getattr(c, "raw_data", None)
            c = raw if isinstance(raw, dict) else {}
        name = " ".join(filter(None, [
            c.get("firstName") or c.get("first_name"),
            c.get("lastName") or c.get("last_name"),
        ])) or c.get("company") or c.get("organization") or "?"
        rows.append({"name": str(name), "raw_keys": sorted(c.keys())[:12]})
    if args.json:
        emit(rows, True, "")
        return
    print(f"{len(rows)} contacts")
    for r in rows[:args.limit]:
        print(f"  {r['name']}")
    if len(rows) > args.limit:
        print(f"  ... {len(rows) - args.limit} more (use --limit N)")



# --------------------------------------------------------------------------
# iCloud Photos People API (via album structure)
# --------------------------------------------------------------------------


def cmd_people(args) -> None:
    """List people from iCloud Photos (person albums under People folder)."""
    svc = get_web_service()
    photos = svc.photos
    
    try:
        # Find the People album
        albums = photos.albums
        people_album = None
        for album in albums:
            if hasattr(album, 'name') and album.name == 'People':
                people_album = album
                break
        
        if not people_album:
            print("No People album found in iCloud Photos")
            return
        
        # Find all person albums (children of People)
        people_id = people_album.id
        person_albums = []
        for album in albums:
            if hasattr(album, '_parent_id') and album._parent_id == people_id:
                person_albums.append(album)
        
        if not person_albums:
            print("No people found in iCloud Photos")
            return
        
        # Sort by name
        person_albums.sort(key=lambda a: a.name)
        
        if args.json:
            import json
            result = []
            for album in person_albums:
                # Count photos in each album
                photo_count = sum(1 for _ in album)
                result.append({
                    'name': album.name,
                    'id': album.id,
                    'photo_count': photo_count,
                })
            print(json.dumps(result, indent=2))
            return
        
        # Text output
        print(f"Found {len(person_albums)} people in iCloud Photos:\n")
        for album in person_albums:
            # Count photos (this may be slow for large libraries)
            try:
                photo_count = sum(1 for _ in album)
            except Exception:
                photo_count = "?"
            print(f"  {album.name:<30} {photo_count:>5} photos  (id: {album.id})")
    
    except Exception as e:
        print(f"Error accessing people: {type(e).__name__}: {e}")
        import traceback
        traceback.print_exc()
        sys.exit(1)


def cmd_person_photos(args) -> None:
    """List photos for a specific person."""
    svc = get_web_service()
    photos = svc.photos
    
    try:
        # Find the People album
        albums = photos.albums
        people_album = None
        for album in albums:
            if hasattr(album, 'name') and album.name == 'People':
                people_album = album
                break
        
        if not people_album:
            die("No People album found in iCloud Photos")
        
        # Find the person album by name or ID
        person_album = None
        people_id = people_album.id
        for album in albums:
            if hasattr(album, '_parent_id') and album._parent_id == people_id:
                if album.name == args.person_name or album.id == args.person_name:
                    person_album = album
                    break
        
        if not person_album:
            die(f"Person not found: {args.person_name}")
        
        # List photos
        limit = args.limit if hasattr(args, 'limit') else 50
        count = 0
        rows = []
        
        for photo in person_album:
            if count >= limit:
                break
            
            photo_info = {
                'id': photo.id,
                'filename': getattr(photo, 'filename', '?'),
            }
            
            if args.json:
                rows.append(photo_info)
            else:
                print(f"  {photo.id}  {photo_info['filename']}")
            
            count += 1
        
        if args.json:
            import json
            print(json.dumps(rows, indent=2))
        elif count == 0:
            print(f"No photos found for {person_album.name}")
        else:
            print(f"\nShowing {count} photos (limit: {limit})")
    
    except Exception as e:
        die(f"Error accessing person photos: {type(e).__name__}: {e}")


# BEGIN: snoc-shannon local database commands
def cmd_people_local(args) -> None:
    """List people from snoc-shannon Photos library."""
    import subprocess
    
    host = "batesste@snoc-shannon"
    db_path = "~/Pictures/Photos\\ Library.photoslibrary/database/Photos.sqlite"
    
    # Build query
    if args.all:
        query = f"""
        SELECT 
            p.Z_PK,
            p.ZDISPLAYNAME,
            p.ZFULLNAME,
            COUNT(DISTINCT f.ZASSETFORFACE) as photo_count
        FROM ZPERSON p
        LEFT JOIN ZDETECTEDFACE f ON p.Z_PK = f.ZPERSONFORFACE
        WHERE f.ZASSETVISIBLE = 1
        GROUP BY p.Z_PK
        ORDER BY photo_count DESC
        LIMIT {args.limit}
        """
    else:
        query = f"""
        SELECT 
            p.Z_PK,
            p.ZDISPLAYNAME,
            p.ZFULLNAME,
            COUNT(DISTINCT f.ZASSETFORFACE) as photo_count
        FROM ZPERSON p
        LEFT JOIN ZDETECTEDFACE f ON p.Z_PK = f.ZPERSONFORFACE
        WHERE f.ZASSETVISIBLE = 1
          AND p.ZDISPLAYNAME IS NOT NULL
        GROUP BY p.Z_PK
        ORDER BY photo_count DESC
        LIMIT {args.limit}
        """
    
    # Run query
    cmd = f"ssh {host} 'sqlite3 {db_path} \"{query}\"'"
    result = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=30)
    
    if result.returncode != 0:
        die(f"Query failed: {result.stderr}")
    
    # Parse output
    rows = []
    for line in result.stdout.strip().split('\n'):
        if not line:
            continue
        parts = line.split('|')
        if len(parts) >= 4:
            rows.append({
                'id': int(parts[0]),
                'display_name': parts[1] if parts[1] else None,
                'full_name': parts[2] if parts[2] else None,
                'photo_count': int(parts[3]) if parts[3] else 0,
            })
    
    if args.json:
        print(json.dumps(rows, indent=2))
        return
    
    if not rows:
        print("No people found")
        return
    
    print(f"Top {len(rows)} people by photo count:\n")
    print(f"{'ID':<8} {'Name':<30} {'Full Name':<30} {'Photos':<10}")
    print("-" * 80)
    for row in rows:
        name = row['display_name'] or '(unnamed)'
        full_name = row['full_name'] or ''
        print(f"{row['id']:<8} {name:<30} {full_name:<30} {row['photo_count']:<10}")


def cmd_person_photos_local(args) -> None:
    """List photos for a person from snoc-shannon Photos library."""
    import subprocess
    
    host = "batesste@snoc-shannon"
    db_path = "~/Pictures/Photos\\ Library.photoslibrary/database/Photos.sqlite"
    person_id = args.person_id
    
    query = f"""
    SELECT 
        a.Z_PK as asset_id,
        a.ZFILENAME,
        a.ZDATECREATED,
        a.ZDIRECTORY,
        a.ZUUID
    FROM ZASSET a
    JOIN ZDETECTEDFACE f ON a.Z_PK = f.ZASSETFORFACE
    WHERE f.ZPERSONFORFACE = {person_id}
      AND a.ZTRASHEDSTATE = 0
      AND a.ZHIDDEN = 0
    LIMIT {args.limit}
    """
    
    cmd = f"ssh {host} 'sqlite3 {db_path} \"{query}\"'"
    result = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=30)
    
    if result.returncode != 0:
        die(f"Query failed: {result.stderr}")
    
    rows = []
    for line in result.stdout.strip().split('\n'):
        if not line:
            continue
        parts = line.split('|')
        if len(parts) >= 5:
            rows.append({
                'asset_id': int(parts[0]),
                'filename': parts[1],
                'date_created': float(parts[2]) if parts[2] else 0,
                'directory': parts[3],
                'uuid': parts[4],
            })
    
    if args.json:
        print(json.dumps(rows, indent=2))
        return
    
    if not rows:
        print(f"No photos found for person {person_id}")
        return
    
    print(f"Photos for person {person_id} (showing {len(rows)}):\n")
    print(f"{'Asset ID':<12} {'Filename':<50} {'Date':<20}")
    print("-" * 85)
    for row in rows:
        print(f"{row['asset_id']:<12} {row['filename']:<50} {row['date_created']:<20}")


def cmd_people_query(args) -> None:
    """Query photos with boolean logic on people (AND, OR, NOT).
    
    Expression syntax:
      - Comma (,) = OR
      - Ampersand (&) = AND
      - Exclamation (!) = NOT
      - Person IDs (numeric) or names (quoted strings)
    
    Examples:
      '395187,31211'           -> Angela OR Adrian (by ID)
      '"Angela","Adrian"'      -> Angela OR Adrian (by name)
      '395187&31211'           -> Angela AND Adrian
      '395187,!31211'          -> Angela AND NOT Adrian
      '395187,31211&!90'       -> (Angela OR Adrian) AND NOT Stephen
    """
    import subprocess
    
    host = "batesste@snoc-shannon"
    db_path = "~/Pictures/Photos\\ Library.photoslibrary/database/Photos.sqlite"
    
    expr = args.expression
    
    # First, resolve any quoted names to person IDs
    # Find all quoted strings (names) and resolve them
    import re
    name_pattern = r'"([^"]+)"'
    names = re.findall(name_pattern, expr)
    
    # Build a mapping of name -> person_id
    name_to_id = {}
    for name in names:
        # Query for this name (try ZDISPLAYNAME first, then ZFULLNAME)
        # Write query to temp file to avoid shell quoting issues
        import tempfile
        with tempfile.NamedTemporaryFile(mode='w', suffix='.sql', delete=False) as f:
            f.write(f"SELECT Z_PK, ZDISPLAYNAME, ZFULLNAME FROM ZPERSON WHERE ZDISPLAYNAME = '{name}' OR ZFULLNAME = '{name}' LIMIT 1;")
            temp_sql = f.name
        
        try:
            # Copy temp file to remote and execute
            subprocess.run(f"scp -q {temp_sql} {host}:/tmp/name_query.sql", shell=True, timeout=10)
            cmd = f"ssh {host} 'sqlite3 {db_path} < /tmp/name_query.sql'"
            result = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=15)
            
            if result.returncode == 0 and result.stdout.strip():
                parts = result.stdout.strip().split('|')
                if len(parts) >= 1:
                    person_id = parts[0]
                    name_to_id[name] = person_id
        finally:
            os.unlink(temp_sql)
    
    # Replace quoted names with their IDs in the expression
    resolved_expr = expr
    for name, person_id in name_to_id.items():
        resolved_expr = resolved_expr.replace(f'"{name}"', person_id)
    
    # Check if any names couldn't be resolved
    unresolved = [name for name in names if name not in name_to_id]
    if unresolved:
        die(f"Could not find people with names: {', '.join(unresolved)}")
    
    # Now parse the resolved expression
    or_clauses = []
    for or_part in resolved_expr.split(','):
        or_part = or_part.strip()
        and_terms = []
        for and_part in or_part.split('&'):
            and_part = and_part.strip()
            if and_part.startswith('!'):
                person_id = and_part[1:]
                and_terms.append(f"a.Z_PK NOT IN (SELECT ZASSETFORFACE FROM ZDETECTEDFACE WHERE ZPERSONFORFACE = {person_id})")
            else:
                person_id = and_part
                and_terms.append(f"a.Z_PK IN (SELECT ZASSETFORFACE FROM ZDETECTEDFACE WHERE ZPERSONFORFACE = {person_id})")
        or_clauses.append("(" + " AND ".join(and_terms) + ")")
    
    where_clause = " OR ".join(or_clauses)
    
    query = f"""
    SELECT 
        a.Z_PK as asset_id,
        a.ZFILENAME,
        a.ZDATECREATED,
        a.ZDIRECTORY,
        a.ZUUID
    FROM ZASSET a
    WHERE {where_clause}
      AND a.ZTRASHEDSTATE = 0
      AND a.ZHIDDEN = 0
    ORDER BY a.ZDATECREATED DESC
    LIMIT {args.limit}
    """
    
    cmd = f"ssh {host} 'sqlite3 {db_path} \"{query}\"'"
    result = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=30)
    
    if result.returncode != 0:
        die(f"Query failed: {result.stderr}")
    
    rows = []
    for line in result.stdout.strip().split('\n'):
        if not line:
            continue
        parts = line.split('|')
        if len(parts) >= 5:
            rows.append({
                'asset_id': int(parts[0]),
                'filename': parts[1],
                'date_created': float(parts[2]) if parts[2] else 0,
                'directory': parts[3],
                'uuid': parts[4],
            })
    
    if args.json:
        print(json.dumps(rows, indent=2))
        return
    
    if not rows:
        print(f"No photos found matching expression: {expr}")
        return
    
    # Convert Core Data timestamps to readable dates
    from datetime import datetime, timedelta
    # Core Data epoch is 2001-01-01 00:00:00 UTC
    core_data_epoch = datetime(2001, 1, 1)
    
    print(f"Photos matching '{expr}' (showing {len(rows)}):\n")
    print(f"{'Asset ID':<12} {'Filename':<50} {'Date':<20}")
    print("-" * 85)
    for row in rows:
        # Convert Core Data timestamp to datetime
        if row['date_created'] > 0:
            dt = core_data_epoch + timedelta(seconds=row['date_created'])
            date_str = dt.strftime('%Y-%m-%d %H:%M')
        else:
            date_str = 'N/A'
        print(f"{row['asset_id']:<12} {row['filename']:<50} {date_str:<20}")


def cmd_people_stats(args) -> None:
    """Show statistics from snoc-shannon Photos library."""
    import subprocess
    
    host = "batesste@snoc-shannon"
    db_path = "~/Pictures/Photos\\ Library.photoslibrary/database/Photos.sqlite"
    
    queries = {
        'total_people': "SELECT COUNT(*) FROM ZPERSON",
        'named_people': "SELECT COUNT(*) FROM ZPERSON WHERE ZDISPLAYNAME IS NOT NULL",
        'total_faces': "SELECT COUNT(*) FROM ZDETECTEDFACE",
        'total_assets': "SELECT COUNT(*) FROM ZASSET WHERE ZTRASHEDSTATE = 0",
    }
    
    stats = {}
    for key, query in queries.items():
        cmd = f"ssh {host} 'sqlite3 {db_path} \"{query}\"'"
        result = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=15)
        if result.returncode == 0:
            stats[key] = int(result.stdout.strip())
        else:
            stats[key] = 0
    
    stats['unnamed_people'] = stats['total_people'] - stats['named_people']
    
    if args.json:
        print(json.dumps(stats, indent=2))
        return
    
    print("Photos Library Statistics (snoc-shannon):\n")
    print(f"  Total people: {stats['total_people']}")
    print(f"  Named people: {stats['named_people']}")
    print(f"  Unnamed people: {stats['unnamed_people']}")
    print(f"  Total faces: {stats['total_faces']}")
    print(f"  Total assets: {stats['total_assets']}")
# END: snoc-shannon local database commands


# --------------------------------------------------------------------------
# CalDAV layer (app-specific password): reminders
# --------------------------------------------------------------------------


def dav_calendars():
    try:
        import caldav
    except ImportError:
        die("caldav not installed — use ~/.hermes/venvs/icloud/bin/python")
    try:
        kw = {"url": CALDAV_URL, "username": read_apple_id()}
        kw["password"] = read_app_password()
        client = caldav.DAVClient(**kw)
        return client.principal().calendars()
    except Exception as exc:
        code = getattr(exc, "code", None)
        hint = ""
        if code == 403:
            hint = (" — on iCloud a uniform 403 for ANY credentials means "
                    "the Apple ID email is wrong (even a placeholder); "
                    "check icloud-apple-id.txt first, then the app-specific "
                    "password (regenerate at account.apple.com)")
        die(f"CalDAV auth failed ({type(exc).__name__}{hint}: {exc})")


def todo_fields(todo):
    out = {"uid": None, "summary": None, "due": None, "start": None,
           "status": None, "completed": None, "priority": None}
    inst = getattr(todo, "icalendar_instance", None)
    if inst is None:
        return out
    try:
        for comp in inst.walk():
            if comp.name != "VTODO":
                continue
            def get(key):
                v = comp.get(key)
                return v if v is not None else None
            uid, summary = get("UID"), get("SUMMARY")
            out["uid"] = str(uid) if uid else None
            out["summary"] = str(summary) if summary else None
            for key, slot in (("DUE", "due"), ("DTSTART", "start"),
                              ("STATUS", "status"), ("COMPLETED", "completed"),
                              ("PRIORITY", "priority")):
                v = get(key)
                if v is not None:
                    out[slot] = v.isoformat() if hasattr(v, "isoformat") else str(v)
    except Exception:
        pass
    return out


def find_calendar(name: str):
    for cal in dav_calendars():
        try:
            if name.lower() == str(getattr(cal, "name", "")).lower():
                return cal
        except Exception:
            continue
    die(f"calendar not found: {name!r}")


def cal_name_of(cal) -> str:
    """Calendar display name without tripping the deprecated .name attribute."""
    try:
        return str(cal.get_display_name())
    except Exception:
        return str(getattr(cal, "name", "?"))


def cmd_reminders(args) -> None:
    rows = []
    for cal in dav_calendars():
        cal_name = cal_name_of(cal)
        if args.list and args.list.lower() not in cal_name.lower():
            continue
        try:
            # iCloud quirk (verified 2026-12-24): the server-side
            # incomplete-only filter (include_completed=False) makes the
            # caldav REPORT fail with a bare 500. Fetch everything and
            # filter completed items client-side instead.
            todos = list(cal.get_todos(include_completed=True))
        except Exception as exc:
            print(f"warn: {cal_name}: {type(exc).__name__}: {exc}", file=sys.stderr)
            continue
        for t in todos:
            f = todo_fields(t)
            if not args.all and (f["status"] or "").upper() == "COMPLETED":
                continue
            f["calendar"] = cal_name
            rows.append(f)
    if args.json:
        emit(rows, True, "")
        return
    if not rows:
        print("(no reminders found"
              + (" in completed-only mode" if not args.all else "") + ")")
        return
    for r in rows:
        done = " done " if (r["status"] or "").upper() == "COMPLETED" else " open "
        due = f" due={r['due'][:10]}" if r["due"] else ""
        print(f"  [{r['calendar']}]{done}{due}  {r['summary'] or '(no title)'}")


def cmd_reminder_add(args) -> None:
    if not args.confirm:
        die("write command refused: pass --confirm to add a reminder")
    cal = find_calendar(args.list)
    kwargs = {"summary": args.text}
    if args.due:
        try:
            dt = datetime.fromisoformat(args.due)
            kwargs["due"] = dt.date() if dt.time() == datetime.min.time() else dt
        except ValueError:
            die(f"bad --due date: {args.due!r} (use ISO, e.g. 2026-12-25)")
    try:
        todo = cal.add_todo(**kwargs)
    except Exception as exc:
        die(f"add failed ({type(exc).__name__}: {exc})")
    print(f"added to {cal_name_of(cal)}: {args.text}")
    print(f"url: {getattr(todo, 'url', '?')}")


# --------------------------------------------------------------------------

def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="icloudctl",
        description="On-demand Apple iCloud access (photos/notes/contacts via "
                    "web session; reminders via CalDAV). Read-only by default.",
        epilog="auth is interactive and must be run by Stephen in a terminal.",
    )
    sub = p.add_subparsers(dest="cmd", required=True)

    sub.add_parser("auth", help="one-time interactive sign-in (password + 2FA)")

    sp = sub.add_parser("status", help="health-check both auth layers")
    sp.add_argument("--json", action="store_true")

    sp = sub.add_parser("keepalive",
                        help="probe both layers, record state, exit code = health "
                             "(run by the systemd timer; exercises/refreshes cookies)")
    sp.add_argument("--json", action="store_true")

    sp = sub.add_parser("albums", help="list photo libraries and albums")
    sp.add_argument("--json", action="store_true")

    sp = sub.add_parser("photos", help="list assets in an album")
    sp.add_argument("album")
    sp.add_argument("-n", "--limit", type=int, default=50)
    sp.add_argument("--json", action="store_true")

    sp = sub.add_parser("fetch", help="download ONE asset on demand")
    sp.add_argument("asset_id")
    sp.add_argument("--album", help="narrow the search to one album")
    sp.add_argument("--out", help="output file or directory "
                                  f"(default: {DEFAULT_PHOTO_DIR}/)")
    sp.add_argument("--version", default="original",
                    choices=["original", "medium", "thumbnail", "small"])

    sp = sub.add_parser("notes", help="recent notes")
    sp.add_argument("-n", "--limit", type=int, default=30)
    sp.add_argument("--folder", help="filter by folder name (substring)")
    sp.add_argument("--json", action="store_true")

    sp = sub.add_parser("note", help="full text of one note")
    sp.add_argument("note_id")
    sp.add_argument("--json", action="store_true")

    sp = sub.add_parser("contacts", help="list contacts")
    sp.add_argument("-n", "--limit", type=int, default=100)
    sp.add_argument("--json", action="store_true")

    sp = sub.add_parser("people", help="list people from iCloud Photos")
    sp.add_argument("--json", action="store_true")

    sp = sub.add_parser("person-photos", help="list photos for a specific person")
    sp.add_argument("person_name", help="person name or album ID")
    sp.add_argument("-n", "--limit", type=int, default=50)
    sp.add_argument("--json", action="store_true")

    # BEGIN: snoc-shannon local database commands
    sp = sub.add_parser("people-local", help="list people from snoc-shannon Photos library")
    sp.add_argument("-n", "--limit", type=int, default=50, help="number of people to show")
    sp.add_argument("--all", action="store_true", help="include unnamed people")
    sp.add_argument("--json", action="store_true")

    sp = sub.add_parser("person-photos-local", help="list photos for a person from snoc-shannon")
    sp.add_argument("person_id", help="person ID (Z_PK from ZPERSON)")
    sp.add_argument("-n", "--limit", type=int, default=50)
    sp.add_argument("--json", action="store_true")

    sp = sub.add_parser("people-query", help="query photos with boolean logic on people (AND, OR, NOT)")
    sp.add_argument("expression", help="boolean expression: '123,456' for OR, '123&456' for AND, '!123' for NOT")
    sp.add_argument("-n", "--limit", type=int, default=50)
    sp.add_argument("--json", action="store_true")

    sp = sub.add_parser("people-stats", help="show statistics from snoc-shannon Photos library")
    sp.add_argument("--json", action="store_true")
    # END: snoc-shannon local database commands

    sp = sub.add_parser("reminders", help="list CalDAV reminders (VTODO)")
    sp.add_argument("--list", help="only calendars whose name contains this")
    sp.add_argument("--all", action="store_true", help="include completed")
    sp.add_argument("--json", action="store_true")

    sp = sub.add_parser("reminder-add", help="ADD a reminder (requires --confirm)")
    sp.add_argument("text")
    sp.add_argument("--list", required=True, help="target reminder list name")
    sp.add_argument("--due", help="ISO date/datetime, e.g. 2026-12-25")
    sp.add_argument("--confirm", action="store_true")

    return p


COMMANDS = {
    "auth": cmd_auth,
    "status": cmd_status,
    "keepalive": cmd_keepalive,
    "albums": cmd_albums,
    "photos": cmd_photos,
    "fetch": cmd_fetch,
    "notes": cmd_notes,
    "note": cmd_note,
    "contacts": cmd_contacts,
    "people": cmd_people,
    "person-photos": cmd_person_photos,
    # BEGIN: snoc-shannon local database commands
    "people-local": cmd_people_local,
    "person-photos-local": cmd_person_photos_local,
    "people-query": cmd_people_query,
    "people-stats": cmd_people_stats,
    # END: snoc-shannon local database commands
    "reminders": cmd_reminders,
    "reminder-add": cmd_reminder_add,
}


def main() -> int:
    args = build_parser().parse_args()
    COMMANDS[args.cmd](args)
    return 0


if __name__ == "__main__":
    sys.exit(main())