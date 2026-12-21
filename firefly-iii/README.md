# Firefly III

[Firefly III][ref-firefly] personal finance tracker on `snoc-beelink`,
running bare-metal since 2026-12-20 (migrated off Docker Compose; the
old `batesste-fireflyiii` repo is deprecated and kept only for history
and rollback reference).

## Overview

| Thing   | Value                                                                  |
| ------- | ---------------------------------------------------------------------- |
| Version | Firefly III v6.7.22 (upgraded from 6.4.0 via `upgrade-database`)        |
| App     | `/var/www/firefly-iii`, owned by `www-data`                             |
| Web     | nginx vhost `/etc/nginx/sites-enabled/firefly-iii.site`, `127.0.0.1:1080` |
| PHP     | php8.5-fpm (sury.org repo), socket `/run/php/php8.5-fpm.sock`           |
| DB      | MariaDB 13.1.2 on host, `127.0.0.1:3306`, database `firefly`, user `firefly` |
| UI      | `https://snoc-beelink.fold-leaffish.ts.net:1080` (Tailscale serve)      |
| API     | `http://127.0.0.1:1080/api/v1`                                          |

## Tailscale serve

- The UI is **HTTPS-only and hostname-based**: plain HTTP returns 400
  ("Client sent an HTTP request to an HTTPS server") and raw-IP access
  fails TLS. Always use the MagicDNS name.
- `APP_URL` in the app `.env` must match the serve hostname or requests
  400. `TRUSTED_PROXIES=**`.

## Service management

```bash
sudo systemctl status nginx php8.5-fpm mariadb
sudo systemctl restart php8.5-fpm    # after app/.env changes
```

After any `.env` edit (stale config keeps serving 400s otherwise):

```bash
cd /var/www/firefly-iii
sudo -u www-data php8.5 artisan config:clear
sudo -u www-data php8.5 artisan cache:clear
sudo -u www-data php8.5 artisan route:clear
sudo systemctl restart php8.5-fpm
```

## Database

- Credentials: `/etc/firefly` on the host (the old repo's `.db.env` also
  carries them). The `firefly` MySQL user has **no `LOCK TABLES`
  privilege** — a plain `mariadb-dump` silently produces a header-only
  file. Always dump with:

  ```bash
  mariadb-dump --single-transaction --skip-lock-tables firefly
  ```

- Timezone: `TZ=America/Edmonton` everywhere. `Canada/Mountain` is **not
  a valid IANA timezone**; it was baked into the DB's `_tz` columns
  during the Docker era and broke every authenticated page on 6.7+
  ("Unknown or bad timezone", 500 after login). Fixed 2026-12-20; if it
  ever recurs, check the `_tz` columns in the DB, not just `.env`.

## Backups

- S3 bucket: `batesste-firefly-iii-backups`. The old
  `offen/docker-volume-backup` container's upload was failing on a stale
  access key — do not trust it; verify with
  `aws s3 ls s3://batesste-firefly-iii-backups/`.
- Verified pre-migration dump (10,612 ledger lines):
  `firefly-backup-2026-12-20-pre-migration.sql.gz` in the bucket.
- **TODO**: the bare-metal backup timer and Firefly's internal cron
  (`/api/v1/cron/<STATIC_CRON_TOKEN>`) are not yet set up.

## Data sanity counts (post-migration)

| Table                                          | Rows  |
| ---------------------------------------------- | ----- |
| `transaction_journals`                          | 5,306 |
| `transactions` (legacy v5 table = ledger lines) | 10,612 |
| `account_balances`                              | 3,784 |
| `journal_meta`                                  | 10,072 |
| `accounts`                                      | 333   |

"10,612 transactions" in backup naming refers to the legacy `transactions`
table, not `transaction_journals` — don't confuse the two when verifying
a restore.

## Rollback

The Docker Compose stack (old repo) is stopped with its volumes kept
(`batesste-firefly-iii-db`, `batesste-firefly-iii-upload`). Before any
rollback: stop host MariaDB and nginx (they own 3306/1080), and fix
`TZ=Canada/Mountain` → `America/Edmonton` in the stack's `.env` and
`.importer.env` first.

## Related

- SimpleFIN/CIBC sync runs from Hermes (daily 6:00 cron), not from this
  stack.
- Grafana: dashboard uid `firefly-overview` (port 3000), read-only MySQL
  datasource `firefly-mysql`.
- Old repo: `sbates130272/batesste-fireflyiii` (deprecated 2026-12-20).

[ref-firefly]: https://www.firefly-iii.org/