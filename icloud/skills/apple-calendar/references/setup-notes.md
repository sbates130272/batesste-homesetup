# Apple Calendar Setup Notes

## Required Credentials

The apple-calendar skill requires two credential files:

1. `~/.hermes/secrets/icloud-apple-id.txt` - Apple ID email
2. `~/.hermes/secrets/icloud-caldav-app-password.txt` - App-specific password

## Creating App Passwords

App-specific passwords can be created at [appleid.apple.com](https://appleid.apple.com) under Sign-In and Security → App-Specific Passwords.

## Fallback Behavior

When credentials are not configured, the skill will fall back to reading from local ICS cache files (`~/.calendars/icloud/**/*.ics`). These may be stale, as they are only updated when the system syncs with iCloud.

## Testing Setup

To verify the setup, run:
```bash
~/.hermes/hermes-agent/venv/bin/python ~/.hermes/skills/custom/apple-calendar/scripts/calendar_list.py --start today --end today
```

This should either return events or provide a clear error message about missing credentials.