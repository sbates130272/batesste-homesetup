#!/usr/bin/env python3
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
"""Create an Apple Calendar event via local ICS (default) or CalDAV."""

from __future__ import annotations

import argparse
import sys
from datetime import datetime, timedelta
from pathlib import Path
from uuid import uuid4
from zoneinfo import ZoneInfo

from dateutil import parser as date_parser
from icalendar import Calendar, Event

from calendar_common import LOCAL_CAL_DIR, DEFAULT_TZ

DEFAULT_CALENDAR = (
    "7033612d7e43490af623b48971511854c66c22bc863c45d09497433ffecc6595"
)


def create_local_event(title: str, start: datetime, duration_min: int,
                       calendar_id: str) -> str:
    end = start + timedelta(minutes=duration_min)
    cal = Calendar()
    cal.add("prodid", "-//hermes apple-calendar//")
    cal.add("version", "2.0")
    event = Event()
    uid = str(uuid4())
    event.add("uid", uid)
    event.add("summary", title)
    event.add("dtstart", start)
    event.add("dtend", end)
    cal.add_component(event)

    cal_dir = LOCAL_CAL_DIR / calendar_id
    cal_dir.mkdir(parents=True, exist_ok=True)
    out_path = cal_dir / f"{uid}.ics"
    out_path.write_bytes(cal.to_ical())
    return str(out_path)


def create_caldav_event(title: str, start: datetime, duration_min: int,
                        calendar_name: str | None) -> str:
    from calendar_common import get_caldav_client

    end = start + timedelta(minutes=duration_min)
    client = get_caldav_client()
    principal = client.principal()
    calendars = principal.calendars()
    target = None
    for cal in calendars:
        if calendar_name and (cal.name or "").lower() == calendar_name.lower():
            target = cal
            break
    if target is None and calendars:
        target = calendars[0]
    if target is None:
        raise RuntimeError("No CalDAV calendars found")

    uid = str(uuid4())
    ical = "\n".join([
        "BEGIN:VCALENDAR",
        "VERSION:2.0",
        "PRODID:-//hermes apple-calendar//",
        "BEGIN:VEVENT",
        f"UID:{uid}",
        f"DTSTART:{start.strftime('%Y%m%dT%H%M%S')}",
        f"DTEND:{end.strftime('%Y%m%dT%H%M%S')}",
        f"SUMMARY:{title}",
        "END:VEVENT",
        "END:VCALENDAR",
    ])
    target.save_event(ical)
    return f"caldav:{target.name}:{uid}"


def main():
    parser = argparse.ArgumentParser(description="Create a calendar event")
    parser.add_argument("title")
    parser.add_argument("start", help="ISO datetime, e.g. 2026-06-08T09:00")
    parser.add_argument("--duration", type=int, default=60, help="Minutes")
    parser.add_argument(
        "--calendar",
        default=DEFAULT_CALENDAR,
        help="Local calendar folder ID or CalDAV calendar name",
    )
    parser.add_argument(
        "--method",
        choices=["local", "caldav", "auto"],
        default="local",
        help="local writes ~/.calendars/icloud; caldav uses iCloud API",
    )
    parser.add_argument(
        "--confirm",
        action="store_true",
        help="Required flag — creating events needs explicit confirmation",
    )
    args = parser.parse_args()

    if not args.confirm:
        print(
            "Refusing to create event without --confirm. "
            "Re-run with --confirm after user approval.",
            file=sys.stderr,
        )
        return 2

    start = date_parser.parse(args.start)
    if start.tzinfo is None:
        start = start.replace(tzinfo=DEFAULT_TZ)

    try:
        if args.method == "caldav":
            result = create_caldav_event(
                args.title, start, args.duration, args.calendar
            )
        elif args.method == "auto":
            try:
                result = create_caldav_event(
                    args.title, start, args.duration, args.calendar
                )
            except Exception:
                result = create_local_event(
                    args.title, start, args.duration, args.calendar
                )
        else:
            result = create_local_event(
                args.title, start, args.duration, args.calendar
            )
    except Exception as exc:
        print(f"Failed to create event: {exc}", file=sys.stderr)
        return 1

    print(result)
    return 0


if __name__ == "__main__":
    sys.exit(main())
