#!/usr/bin/env python3
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
"""List Apple Calendar events from local iCloud ICS (primary) or CalDAV."""

from __future__ import annotations

import argparse
import json
import sys
from datetime import datetime
from pathlib import Path

from icalendar import Calendar

from calendar_common import LOCAL_CAL_DIR, caldav_configured, parse_window


def _event_in_window(component, start_dt, end_dt):
    dtstart = component.get("dtstart")
    if dtstart is None:
        return False
    value = dtstart.dt
    if isinstance(value, datetime):
        event_start = value
        if event_start.tzinfo is None:
            event_start = event_start.replace(tzinfo=start_dt.tzinfo)
    else:
        event_start = datetime(
            value.year, value.month, value.day, tzinfo=start_dt.tzinfo
        )
    return start_dt <= event_start <= end_dt


def list_local_events(start_dt, end_dt):
    events = []
    if not LOCAL_CAL_DIR.is_dir():
        return events

    for ics_path in LOCAL_CAL_DIR.rglob("*.ics"):
        if ics_path.stat().st_size == 0:
            continue
        try:
            cal = Calendar.from_ical(ics_path.read_bytes())
        except Exception:
            continue
        for component in cal.walk():
            if component.name != "VEVENT":
                continue
            if not _event_in_window(component, start_dt, end_dt):
                continue
            dtstart = component.get("dtstart").dt
            if isinstance(dtstart, datetime):
                start_str = dtstart.isoformat()
            else:
                start_str = dtstart.isoformat()
            events.append({
                "summary": str(component.get("summary", "(no title)")),
                "start": start_str,
                "location": str(component.get("location", "") or ""),
                "calendar": ics_path.parent.name,
                "source": "local-ics",
            })
    events.sort(key=lambda e: e["start"])
    return events


def list_caldav_events(start_dt, end_dt):
    from calendar_common import get_caldav_client

    client = get_caldav_client()
    principal = client.principal()
    events = []
    for cal in principal.calendars():
        try:
            results = cal.date_search(start=start_dt, end=end_dt)
        except Exception:
            continue
        for item in results:
            vevent = item.vobject_instance.vevent
            events.append({
                "summary": str(getattr(vevent, "summary", None).value
                               if getattr(vevent, "summary", None) else "(no title)"),
                "start": str(getattr(vevent, "dtstart", None).value
                             if getattr(vevent, "dtstart", None) else ""),
                "location": str(getattr(vevent, "location", None).value
                                if getattr(vevent, "location", None) else ""),
                "calendar": cal.name or "unknown",
                "source": "caldav",
            })
    events.sort(key=lambda e: str(e["start"]))
    return events


def main():
    parser = argparse.ArgumentParser(description="List calendar events")
    parser.add_argument("--start", default="today")
    parser.add_argument("--end", default="+7d")
    parser.add_argument(
        "--source",
        choices=["auto", "local", "caldav"],
        default="auto",
        help="auto tries local ICS first, then CalDAV if empty",
    )
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    start_dt, end_dt = parse_window(args.start, args.end)
    events = []
    stale_note = None

    if args.source == "caldav" or (args.source == "auto" and caldav_configured()):
        try:
            events = list_caldav_events(start_dt, end_dt)
        except Exception as exc:
            if args.source == "caldav":
                print(f"CalDAV error: {exc}", file=sys.stderr)
                return 1
            stale_note = f"CalDAV unavailable ({exc}); trying local ICS."

    if not events and args.source in ("auto", "local"):
        events = list_local_events(start_dt, end_dt)
        if events and stale_note is None:
            stale_note = (
                "Note: local ICS cache may be stale (last synced Feb 2026). "
                "Configure CalDAV credentials for live data."
            )

    if args.json:
        payload = {"events": events}
        if stale_note:
            payload["note"] = stale_note
        print(json.dumps(payload, indent=2))
    else:
        if stale_note:
            print(stale_note, file=sys.stderr)
        if not events:
            print(f"No events between {args.start} and {args.end}.")
            if not caldav_configured():
                print(
                    "Configure ~/.hermes/secrets/icloud-apple-id.txt and "
                    "icloud-caldav-app-password.txt for live CalDAV access.",
                    file=sys.stderr,
                )
            return 0
        for ev in events:
            loc = f" @ {ev['location']}" if ev.get("location") else ""
            print(f"{ev['start']}  {ev['summary']}{loc}  [{ev['calendar']}]")
    return 0


if __name__ == "__main__":
    sys.exit(main())
