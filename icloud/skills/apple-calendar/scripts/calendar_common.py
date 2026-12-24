#!/usr/bin/env python3
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
"""Shared helpers for Apple Calendar (local iCloud ICS + CalDAV)."""

from __future__ import annotations

import os
from datetime import date, datetime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

HERMES_SECRETS = Path.home() / ".hermes" / "secrets"
LOCAL_CAL_DIR = Path.home() / ".calendars" / "icloud"
DEFAULT_TZ = ZoneInfo("America/Edmonton")
CALDAV_URL = "https://caldav.icloud.com/"


def read_secret(name: str) -> str:
    path = HERMES_SECRETS / name
    if not path.exists():
        raise FileNotFoundError(f"Missing secret file: {path}")
    lines = [
        ln.strip()
        for ln in path.read_text(encoding="utf-8").splitlines()
        if ln.strip() and not ln.strip().startswith("#")
    ]
    if not lines:
        raise ValueError(f"Secret file is empty: {path}")
    return lines[0]


def caldav_configured() -> bool:
    try:
        apple_id = read_secret("icloud-apple-id.txt")
        password = read_secret("icloud-caldav-app-password.txt")
    except (FileNotFoundError, ValueError):
        return False
    return "@" in apple_id and len(password) >= 8


def parse_date_arg(value: str) -> date:
    value = value.strip().lower()
    today = datetime.now(DEFAULT_TZ).date()
    if value == "today":
        return today
    if value.startswith("+") and value.endswith("d"):
        days = int(value[1:-1])
        return today + timedelta(days=days)
    return date.fromisoformat(value)


def parse_window(start: str, end: str) -> tuple[datetime, datetime]:
    start_date = parse_date_arg(start)
    end_date = parse_date_arg(end)
    start_dt = datetime(
        start_date.year, start_date.month, start_date.day,
        tzinfo=DEFAULT_TZ,
    )
    end_dt = datetime(
        end_date.year, end_date.month, end_date.day,
        23, 59, 59, tzinfo=DEFAULT_TZ,
    )
    return start_dt, end_dt


def get_caldav_client():
    import caldav

    apple_id = read_secret("icloud-apple-id.txt")
    password = read_secret("icloud-caldav-app-password.txt")
    return caldav.DAVClient(url=CALDAV_URL, username=apple_id, password=password)
