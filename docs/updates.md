# Bitwarden Lite — Updates & Database Migrations

This document explains how updates and database migrations work for this
Bitwarden Lite deployment, and how to troubleshoot the log messages you may
encounter after an update.

---

## 1. How an update works

Bitwarden Lite runs everything (web vault, API, identity, admin, …) in a
single container. Updating therefore means:

1. Pin a new version in `BW_VERSION` (`.env`).
2. Pull the new image.
3. Recreate the container.

There is **no separate migration step** and **no need for the official
`run.sh` / `bitwarden.sh` scripts** — those target the standard (MSSQL,
multi-container) deployment, not Lite.

**Database migrations are applied automatically** when the Admin service
starts, via its `DatabaseMigrationHostedService` (active because the image
sets `globalSettings__selfHosted=true`). On startup the Admin process runs
the pending EF Core migrations against the configured database.

> The official Lite update procedure ("stop → rm → pull → run") relies
> entirely on this automatic migration. Do not reproduce the standard
> deployment's `setup` / `-db 1` logic — it is not applicable to Lite.

---

## 2. The Admin service (`BW_ENABLE_ADMIN`)

The Admin service has **two** responsibilities in Lite:

1. Serve the administration panel at `/admin`.
2. Run database migrations on startup.

### Always keep it enabled (`true`)

- Migrations **only** run when the Admin service starts. With
  `BW_ENABLE_ADMIN=false`, a version upgrade leaves the database schema
  behind and clients fail with errors such as:

  ```
  column u.LastApiKeyRotationDate does not exist
  ```

- The `/admin` panel is required for administration tasks.
- The memory overhead is minimal; Bitwarden's documentation explicitly says
  *"Do not disable this service."*

**Conclusion:** set `BW_ENABLE_ADMIN=true` permanently — not just during
updates. The update script refuses to run if it is disabled.

---

## 3. Update procedure

### Recommended — use the script

```bash
./scripts/update.sh              # backup + pull + recreate + verify
./scripts/update.sh --no-backup  # skip the pre-update backup
```

The script:

1. Backs up (calls `scripts/backup.sh`), unless `--no-backup`.
2. Pulls `ghcr.io/bitwarden/lite:${BW_VERSION}`.
3. Recreates the `bitwarden` container (`--force-recreate`).
4. Waits for the container healthcheck to pass.
5. Confirms the running image matches `BW_VERSION`.
6. Waits for `Migration successful.` in the Admin log.
7. Prints the 5 most recent applied EF migrations.

### Manual update

```bash
cd /path/to/your/prod/dir          # where the real .env lives

# 1. Pin the version (never 'latest')
nano .env                          # BW_VERSION=v2026.8.1

# 2. Backup
./scripts/backup.sh

# 3. Pull + recreate
docker compose pull bitwarden
docker compose up -d --force-recreate bitwarden

# 4. Verify the migration
docker compose exec -T bitwarden cat /var/log/bitwarden/admin.log | grep -iE "migrat"
```

You should see:

```
info: ... Migrating database.
info: ... Migration successful.
```

---

## 4. Verifying the migration

```bash
# In the Admin log (inside the container)
docker compose exec -T bitwarden cat /var/log/bitwarden/admin.log | grep -iE "migrat"

# In the database (PostgreSQL): recent applied migrations
docker compose exec -T postgres psql -U bitwarden -d bitwarden_vault \
  -c 'SELECT "MigrationId" FROM "__EFMigrationsHistory" ORDER BY "MigrationId" DESC LIMIT 5;'

# Confirm a specific column exists
docker compose exec -T postgres psql -U bitwarden -d bitwarden_vault \
  -c "SELECT column_name FROM information_schema.columns WHERE table_name='User' AND column_name='LastApiKeyRotationDate';"
```

> Replace `bitwarden` / `bitwarden_vault` with your `BW_DB_USERNAME` /
> `BW_DB_DATABASE` values if you changed the defaults.

---

## 5. Rolling back an update

If an update causes problems:

1. Set `BW_VERSION` back to the previous version in `.env`.
2. Restore the database from the pre-update backup (`scripts/restore.sh`).
   A newer schema is generally **not** readable by an older application, so
   restoring the database is required when downgrading.
3. Recreate the container:

   ```bash
   docker compose up -d --force-recreate bitwarden
   ```

---

## 6. Troubleshooting common log messages

### `column u.LastApiKeyRotationDate does not exist` (PostgreSQL logs)

**Real problem.** The database schema is behind the application. The Admin
service did not run migrations. Fix: ensure `BW_ENABLE_ADMIN=true`, then
`docker compose up -d --force-recreate bitwarden` and re-check
(`Migration successful.` in the Admin log).

### `warn: ... Overriding HTTP_PORTS '8080' and HTTPS_PORTS ''...`

**Harmless.** The Admin app binds to the URL explicitly configured in the
image (`http://+:5000`) instead of the .NET `HTTP_PORTS` variable. Normal.

### `fail: LaunchDarkly.Sdk[0] — The SDK key provided is invalid.`

**Harmless on self-hosted.** LaunchDarkly is a feature-flag service used by
Bitwarden's cloud; a self-hosted instance has no SDK key, so the SDK reports
it as invalid. This does not affect vault functionality.

### `fail: ... RelayPushEngine ... TooManyRequests — Slow down! Try again in 1s.`

**Transient and harmless.** Bitwarden's push relay (`push.bitwarden.com`)
rate-limited a burst of push requests (common right after a restart or when
several clients reconnect). The service retries automatically; push
notifications may be delayed by a second or two. Only investigate if this
appears continuously and push never works.

### `collation "postgresIndetermanisticCollation" has version mismatch` (PostgreSQL)

**Benign warning, but easy to silence.** See the next section.

---

## 7. PostgreSQL collation version mismatch

After upgrading the PostgreSQL container image (e.g. a refresh of the
`16-alpine` tag pulls a newer `libicu`), you may see:

```
WARNING: collation "postgresIndetermanisticCollation" has version mismatch
DETAIL: The collation in the database was created using version 153.128,
        but the operating system provides version 153.136.
HINT: Rebuild all objects affected by this collation and run
      ALTER COLLATION public."postgresIndetermanisticCollation" REFRESH VERSION, ...
```

### What it means

`postgresIndetermanisticCollation` is a custom **ICU collation** created by
Bitwarden's own migrations (used for case/accent-insensitive comparison of
columns such as `Email` and `Identifier`). The version number refers to the
ICU library, not to PostgreSQL itself.

The warning appears because the `libicu` version bundled in the PostgreSQL
image changed between builds. It is **informational** — data is not
corrupted and queries still work correctly. The ICU versions differ only by
a patch level (153.128 → 153.136), which does not change sort order for
this collation.

### Fix

Run the command suggested by the hint to record the new library version and
stop the warning:

```bash
docker compose exec -T postgres psql -U bitwarden -d bitwarden_vault \
  -c 'ALTER COLLATION public."postgresIndetermanisticCollation" REFRESH VERSION;'
```

`REFRESH VERSION` only updates the stored version number; it does not
rebuild anything and is safe to run online.

> If you ever perform a **major** PostgreSQL upgrade (e.g. 16 → 17) or a
> major ICU jump, reindex the affected objects as well for full
> correctness:
>
> ```bash
> docker compose exec -T postgres psql -U bitwarden -d bitwarden_vault \
>   -c 'REINDEX DATABASE bitwarden_vault;'
> ```
>
> `REINDEX DATABASE` takes an exclusive lock, so run it during a
> maintenance window.

---

## 8. Update hygiene (recommendations)

- Always pin `BW_VERSION`; never use `latest`.
- Prefer small, regular jumps over large version leaps.
- Run the backup, then the update script, then test a mobile sync.
- After updating, check the Admin log for `Migration successful.` and
  confirm there are no new `column ... does not exist` errors in the
  database logs.
