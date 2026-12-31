# Apple Calendar Troubleshooting

## CalDAV Connection Issues

If you encounter "Input/output error" or similar when trying to access Apple Calendar via CalDAV, follow these steps:

1. **Network Connectivity**: Verify that your host can reach Apple's CalDAV servers.
   - Test connectivity: `ping caldav.icloud.com`

2. **Apple ID email first**: a uniform 403 on every authenticated request
   (real or bogus credentials alike) means the email in `icloud-apple-id.txt`
   is wrong — even a placeholder. Anonymous requests still get a proper 401
   challenge; IMAP auth fails identically. Verified cause on 2026-12-24.

3. **App-Specific Password**: ensure it is valid *after* the email checks out.
   - Format: 19 chars `xxxx-xxxx-xxxx-xxxx` (lowercase + digits).
   - Regenerate at [account.apple.com](https://account.apple.com) → Sign-In
     and Security → App-Specific Passwords.

4. **Local ICS cache**: historical only — dead since the CalDAV-first
   rewrite (v1.1.0); live CalDAV is the source of truth.

## Common Error Messages

- `('Connection aborted.', OSError(5, 'Input/output error'))`: Typically indicates network or authentication issues.
- `local ICS cache may be stale`: Indicates no CalDAV credentials are configured, and local data may be outdated.

## Verification Steps

1. Try listing events with CalDAV explicitly enabled:
   ```bash
   ~/.hermes/hermes-agent/venv/bin/python ~/.hermes/skills/custom/apple-calendar/scripts/calendar_list.py --start today --end today --source caldav
   ```

2. Check local cache:
   ```bash
   ls -la ~/.calendars/icloud/
   ```

3. Verify credentials exist:
   ```bash
   ls -la ~/.hermes/secrets/icloud-apple-id.txt
   ls -la ~/.hermes/secrets/icloud-caldav-app-password.txt
   ```