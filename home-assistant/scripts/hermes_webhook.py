#!/usr/bin/env python3
"""POST a JSON event to the Hermes webhook with a timestamp-bound HMAC.

Usage: hermes_webhook.py '<json-payload>'

The route secret lives in .webhook_secret next to this script (host-only,
chmod 600, never in git). Signature scheme: generic V2 --
X-Webhook-Signature-V2 = HMAC-SHA256(secret, timestamp + "." + body),
sent alongside X-Webhook-Timestamp.

The webhook binds to 127.0.0.1 only; this container uses host
networking, so loopback reaches it directly.
"""
import hashlib
import hmac
import json
import sys
import time
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
SECRET_FILE=HERE/ ".webhook_secret"
URL = "http://127.0.0.1:8644/webhooks/ha-events"


def main() -> int:
    if len(sys.argv) < 2:
        print("usage: hermes_webhook.py '<json-payload>'", file=sys.stderr)
        return 2
    payload = sys.argv[1]
    json.loads(payload)  # fail fast on malformed JSON
    secret = SECRET_FILE.read_text().strip()
    ts = str(int(time.time()))
    sig = hmac.new(secret.encode(), ts.encode() + b"." + payload.encode(),
                   hashlib.sha256).hexdigest()
    req = urllib.request.Request(
        URL,
        data=payload.encode(),
        headers={
            "Content-Type": "application/json",
            "X-Webhook-Signature-V2": sig,
            "X-Webhook-Timestamp": ts,
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            print(f"OK {resp.status}: {resp.read().decode(errors='replace')[:200]}")
            return 0
    except Exception as exc:  # noqa: BLE001
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
