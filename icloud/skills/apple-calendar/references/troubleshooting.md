# Apple Calendar Troubleshooting

## CalDAV Connection Issues

If you encounter "Input/output error" or similar when trying to access Apple Calendar via CalDAV, follow these steps:

1. **Network Connectivity**: Verify that your host can reach Apple's CalDAV servers.
   - Test connectivity: `ping caldav.icloud.com`

2. **App-Specific Password**: Ensure your app-specific password is valid.
   - You can regenerate it at [appleid.apple.com](https://appleid.apple.com)

3. **Local ICS Cache**: Check the integrity of your local ICS cache.
   - Ensure files in `~/.calendars/icloud/` have non-zero size
   - If cache appears empty or corrupted, CalDAV credentials are required for live data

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