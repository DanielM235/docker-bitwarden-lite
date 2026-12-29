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

> **Image tags vs release tags:** GitHub releases are tagged `v2026.11.3`,
> but GHCR image tags have **no `v` prefix**: `ghcr.io/bitwarden/lite:2026.11.3`.
> `BW_VERSION=v2026.11.3` will fail to pull.

For future upgrades, follow the `upgrade-bitwarden-lite` skill
(`.github/skills/upgrade-bitwarden-lite/SKILL.md`), which encodes the full
breaking-change, environment-variable, major-version and security checklist.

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
- Bitwarden's documentation explicitly says *"Do not disable this service."*
  Note that the combined container needs at least `1g` (`BW_MEMORY_LIMIT`).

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

1. Refuses unpinned values (`latest`, empty) and `v`-prefixed tags.
2. Backs up (calls `scripts/backup.sh`), unless `--no-backup`.
3. Verifies the Cosign signature when `cosign` is installed
   (`BW_VERIFY_SIGNATURE=auto`; set `true` to enforce, `false` to skip).
4. Checks that the image tag exists and pulls
   `ghcr.io/bitwarden/lite:${BW_VERSION}`.
5. Recreates the `bitwarden` container (`--force-recreate`).
6. Waits for the container healthcheck to pass and confirms the running image
   matches `BW_VERSION`.
7. Waits for migration completion in Admin log entries written after the
   container was recreated. It stops the old container first, then records the
   persisted `admin.log` byte offset so stale entries from earlier deployments
   cannot satisfy the check. In 2026.11.x the Console provider filters the
   Information-level `Migration successful.` line out of `admin.log`; the
   script therefore also accepts `Application started.`, which the .NET host
   emits only after all hosted services (including
   `DatabaseMigrationHostedService`) have completed.
8. Prints the 5 most recent applied EF migrations.
9. Runs post-upgrade security checks: warns if `/etc/bitwarden/identity.pfx`
   still uses the legacy default password, and whether the `/backups` mount is
   operational.

### Manual update

```bash
cd /path/to/your/prod/dir          # where the real .env lives

# 1. Pin the version (never 'latest'; no 'v' prefix)
nano .env                          # BW_VERSION=2026.11.3

# 2. Backup (see notes below for the old image)
./scripts/backup.sh

# 3. Verify signature (optional but recommended)
cosign verify ghcr.io/bitwarden/lite:2026.11.3 \
  --certificate-identity-regexp='https://github\.com/(bitwarden/deploy/\.github/workflows/release-self-host\.yml|bitwarden/self-host/\.github/workflows/release\.yml)@.*' \
  --certificate-oidc-issuer='https://token.actions.githubusercontent.com'

# 4. Pull + recreate
docker compose pull bitwarden
docker compose up -d --force-recreate bitwarden

# 5. Verify the migration (Admin log + database migration history)
docker compose exec -T bitwarden cat /var/log/bitwarden/admin.log | grep -iE "application started|migrat|fail"
docker compose exec -T postgres psql -U "${BW_DB_USERNAME}" -d "${BW_DB_DATABASE}" \
  -c 'SELECT "MigrationId" FROM "__EFMigrationsHistory" ORDER BY "MigrationId" DESC LIMIT 5;'
```

You should see `Application started.` in `admin.log` and recent migration IDs
in the database. `Migration successful.` is logged at Information level by the
Admin service, but 2026.11.x's Console logger configuration sets a Warning
minimum (except for `Microsoft.Hosting.Lifetime`), so that line is filtered
out of `admin.log` — its absence is normal. Errors (`Migration failed.`,
`Database failed to migrate.`) are logged at Error level and remain visible.

> **Pre-upgrade backup:** take it with the **old image still running**, before
> `pull`. A backup taken on the new container (`BACKUP_ON_START=1`) runs after
> migrations have started and is not a pre-upgrade backup.
>
> - From Bitwarden Lite **2026.10.1+**:
>   `docker compose exec --user bitwarden bitwarden /backup-db.sh`
> - From older images (including **2026.8.1**): use `./scripts/backup.sh`
>   (it stops Bitwarden to quiesce writes and restarts it afterwards).
>
> Always verify that the backup archive is present and readable before
> recreating the container.

---

## 4. Verifying the migration

```bash
# In the Admin log (inside the container): host startup completes after migrations
docker compose exec -T bitwarden cat /var/log/bitwarden/admin.log | \
  grep -E "Application started|Migration failed|Database failed to migrate"

# In the database (PostgreSQL): recent applied migrations
docker compose exec -T postgres psql -U bitwarden -d bitwarden_vault \
  -c 'SELECT "MigrationId" FROM "__EFMigrationsHistory" ORDER BY "MigrationId" DESC LIMIT 5;'

# Confirm a specific column exists
docker compose exec -T postgres psql -U bitwarden -d bitwarden_vault \
  -c "SELECT column_name FROM information_schema.columns WHERE table_name='User' AND column_name='LastApiKeyRotationDate';"
```

`Application started.` is written only after all `IHostedService.StartAsync`
calls complete, including `DatabaseMigrationHostedService`. In 2026.11.x the
Information-level `Migration successful.` line is filtered out of
`admin.log`, so looking only for `migrat` is misleading.

> Replace `bitwarden` / `bitwarden_vault` with your `BW_DB_USERNAME` /
> `BW_DB_DATABASE` values if you changed the defaults.

---

## 5. Rolling back an update

If an update causes problems:

1. Set `BW_VERSION` back to the previous version in `.env`.
2. Restore **both** the database and `/etc/bitwarden` from the pre-update
   backup. A newer schema is generally **not** readable by an older
   application, and the `data-protection` key ring in `/etc/bitwarden` is
   required to decrypt `User.Key`/`User.MasterPassword`: restoring only one of
   the two leaves accounts undecryptable.

   For a built-in Lite archive (2026.10.1+):

   ```bash
   docker compose stop bitwarden
   docker compose run --rm --no-deps --entrypoint /restore-db.sh bitwarden \
     /backups/bitwarden-lite_<timestamp>.tar.gz --clean --yes
   docker compose up -d
   ```

   For the legacy `scripts/backup.sh` format:

   ```bash
   ./scripts/restore.sh /opt/bitwarden-backups/bitwarden_data_<timestamp>.tar.gz \
     /opt/bitwarden-backups/postgres_<timestamp>.sql.gz
   ```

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
(`Application started.` in the Admin log and recent rows in
`__EFMigrationsHistory`).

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

### `Warning: ... identity.pfx uses the default password from earlier Bitwarden Lite images. Rotate it.`

**Action required for installations first started before 2026.11.3.** The
legacy fixed password (`default_cert_password`) is public. Rotate the
certificate password; see
[section 10](#10-identity-certificate-password-rotation). Until then the server
keeps working and tokens already issued stay valid.

### `Warning: nothing is mounted at /backups, so automatic backups will not run.`

**Fix the mount or disable backups.** Bitwarden Lite 2026.10.1+ expects a host
path mounted at `/backups`; this repository maps `${BW_BACKUP_PATH:-./backups}`
there. Check `docker compose config` and `BW_BACKUP_PATH` in `.env`. If you
intentionally manage backups elsewhere, set `BACKUP_DB=0`. See
[docs/backups/README.md](backups/README.md).

### Backup errors mentioning `PostgreSQL 18` / `refuses a newer server`

**Do not upgrade PostgreSQL past 18.** Lite 2026.11.3's built-in backup uses
the PostgreSQL 18 client, which refuses to dump servers newer than 18
(PostgreSQL 19 is not supported).

### `collation "postgresIndetermanisticCollation" has version mismatch` (PostgreSQL)

**Benign warning, but easy to silence.** See the next section.

---

## 7. PostgreSQL collation version mismatch

After upgrading the PostgreSQL container image (e.g. a refresh of the
`16.16-alpine` tag pulls a newer `libicu`), you may see:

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

- Always pin `BW_VERSION` (without the `v` prefix); never use `latest`.
- Prefer small, regular jumps over large version leaps.
- Read the release notes and use the `upgrade-bitwarden-lite` skill before
  bumping: check breaking changes, environment variables, major versions,
  ancillary services and security fixes.
- Take a backup with the old image, then run the update script, then test a
  mobile sync and decrypt an item in the web vault.
- After updating, check the Admin log for `Application started.` (and no
  `Migration failed.` / `Database failed to migrate.`) and confirm there are
  no new `column ... does not exist` errors in the database logs.
- Check `docker compose logs bitwarden` for the legacy identity password
  warning and for `/backups` warnings.
- Keep host nginx patched: CVE-2026-123007 and CVE-2026-123633 are critical
  HTTP/2 RCE flaws fixed in nginx 1.30.7 (stable) / 1.31.9 (mainline).

---

## 9. Version diff notes: 2026.8.1 → 2026.11.3

This section records the specific changes between the previously pinned
`2026.8.1` and the current `2026.11.3`. Release notes:
[bitwarden/self-host releases](https://github.com/bitwarden/self-host/releases)
and [bitwarden/server releases](https://github.com/bitwarden/server/releases).

### 9.1 Release timeline

| Self-host release | Core / Web / Key Connector | Notable change |
| --- | --- | --- |
| `v2026.8.2` | 2026.8.2 / 2026.8.2 / 2025.11.0 | Compose example adds `cap_drop: ALL` for rootless; `/run/sshd` fix |
| `v2026.9.0` | 2026.9.0 / 2026.9.0 / 2025.11.0 | Core/web update; SSO staged organization user support |
| `v2026.9.1` | 2026.9.2 / 2026.9.1 / 2025.11.0 | Cosign identity documentation update; core 2026.9.2: SAML assertion type check, encrypted-string byte-length validation |
| `v2026.10.0` | 2026.10.0 / 2026.10.0 / 2025.11.0 | Access token lifetime override setting (`globalSettings__identityServer__accessTokenLifetimeSeconds`); SSO error disclosure and collection scoping fixes |
| `v2026.10.1` | 2026.10.1 / 2026.10.1 / 2026.10.0 | **Automatic backups in Lite** (`/backups`, `BACKUP_*` vars, `/backup-db.sh`, `/restore-db.sh`); cipher creation permission check |
| `v2026.11.0` | 2026.11.0 / 2026.11.0 / 2026.10.0 | **Lite image moves to Alpine 3.24** (.NET 10.0.16, nginx 1.30.9, PostgreSQL 18 client, MariaDB client, sqlite, tar); deletion requests expire after 48 h; file Sends no longer require verified email |
| `v2026.11.1` | 2026.11.3 / 2026.11.2 / 2026.10.0 | **Security**: restrict Lite `/attachments` to Send files; random per-install identity certificate password; standard-install nginx reload after certificate renewal |
| `v2026.11.3` | 2026.11.3 / 2026.11.3 / 2026.10.0 | Released image (2026.11.1 has no GHCR tag); dependency updates. Server 2026.11.4 is a later hotfix not yet included in Lite. |

### 9.2 Breaking / behavioural changes to check

- **Image tag format**: GHCR tags are bare (`2026.11.3`); GitHub release tags
  are `v2026.11.3`. The old template's `v2026.8.1` did not exist in GHCR.
- **Automatic backups enabled by default** (2026.10.1+):
  - Lite expects a host path mounted at `/backups`. Without it, startup logs a
    warning and every backup fails (the container still runs). This repo adds
    `${BW_BACKUP_PATH:-./backups}:/backups` and a `bitwarden-logs` volume.
  - One archive (`bitwarden-lite_<timestamp>.tar.gz`) contains the database
    dump plus `/etc/bitwarden` (including the `data-protection` key ring and a
    manifest). **Both parts are required to restore**; a dump without the key
    ring cannot decrypt any account.
  - Defaults: daily at 00:00 UTC, retention 32 days, archive mode `600`, owned
    by `PUID:PGID` (default 911). `BACKUP_ON_START=1` is **not** a pre-upgrade
    backup (it runs after the new image starts migrating).
  - Archive is as sensitive as the vault: it contains plaintext data-protection
    keys. Store it off-volume and encrypt off-site copies.
  - Supported backup providers: MariaDB, PostgreSQL **up to 18**, SQLite, and
    SQL Server (amd64 only, shared volume required). **Stock MySQL 8/9 is not
    supported** by the built-in backup because `mariadb-dump` cannot
    authenticate with `caching_sha2_password`.
  - SQL Server deployments must adopt Bitwarden's image
    `ghcr.io/bitwarden/mssql`, rename `MSSQL_SA_PASSWORD` to `SA_PASSWORD`,
    set `LOCAL_UID`/`LOCAL_GID` to match Lite's `PUID`/`PGID`, set
    `BACKUP_DB=0` on the DB container, and share a volume at
    `/etc/bitwarden/mssql/backups` (SQL Server) and `/mssql-backups` (Lite).
    See upstream `bitwarden-lite/backup/README.md`; check
    [bitwarden/server#7877](https://github.com/bitwarden/server/issues/7877)
    (open at the time of writing) before migrating SQL Server.
- **Identity certificate password** (2026.11.1/2026.11.3):
  - New installs generate a random password saved in
    `/etc/bitwarden/identity.pfx.password` (mode 600); the Dockerfile no
    longer ships `default_cert_password`.
  - Existing installs keep working with the legacy fixed password and log
    `Warning: /etc/bitwarden/identity.pfx uses the default password from
    earlier Bitwarden Lite images. Rotate it.` every start.
  - **Rotation is required** for deployments first started before 2026.11.3
    that did not set `globalSettings__identityServer__certificatePassword`.
    See [section 10](#10-identity-certificate-password-rotation).
- **`/attachments` route restricted** (2026.11.1): nginx serves only
  `/attachments/send/` (file Sends); other `/attachments/` paths return 404.
  Vault attachments download through `/api/ciphers/attachment/download` as
  before. Custom `globalSettings__send__baseUrl` or
  `globalSettings__send__baseDirectory` outside `/attachments/send`, custom
  nginx configs, and upstream proxies must mirror this restriction.
- **Encryption updates for new accounts** (server/web 2026.11.0): newly
  created accounts use updated encryption algorithms for vault data,
  public-key encryption and digital signatures. Existing accounts are not
  migrated yet (planned in a future release). Verify client compatibility and
  keep a verified backup before creating important new accounts right after
  the upgrade.
- **SAML SSO hardening** (server 2026.11.2): encrypted assertions accept only
  OAEP key transport; RSA 1.5 is deprecated with warning emails (default
  displayed deprecation date **January 19, 2027**, cooldown 7 days). Check
  your IdP encryption algorithm before enabling/using SSO.
- **File Sends without verified email** (server 2026.11.0/11.2): a behavioural
  relaxation; keep `globalSettings__disableUserRegistration=true` after setup
  and review Send policies.
- **Deletion requests & event timestamps** (server 2026.11.0): organization and
  provider deletion requests now expire after 48 hours; event log timestamps
  are recorded differently. Verify audit tooling if you parse event logs.
- **Removed/renamed API endpoints** in server 2026.9.2–2026.11.2: obsolete
  device verification, 2FA, Accounts/EmergencyAccess POST and deprecated Admin
  Console endpoints were removed; update any custom integrations.
- **Security fixes included**:
  - Lite: restricted `/attachments` route (SHOT-272); per-install identity
    certificate password (SHOT-359); nginx certificate reload check for
    standard installs (SHOT-331, not applicable to host nginx termination).
  - Server: collection permission check on cipher creation (2026.10.1), SSO
    exception detail disclosure fix and EF collection scoping fix (2026.10.0),
    account recovery and organization collection security improvements, SAML
    OAEP-only key transport, encrypted-string piece validation and SSO
    assertion type checks (2026.9.2–2026.11.2).
  - Base image: Alpine 3.24 + nginx 1.30.9, which includes the fix for
    CVE-2026-123007 and CVE-2026-123633 (HTTP/2 RCE, fixed in 1.30.7/1.31.9).
    Host nginx is **not** covered — verify its version separately.

### 9.3 Environment variables added / removed in this window

New or newly documented in Bitwarden Lite (`settings.env`):

| Variable | Default | Purpose |
| --- | --- | --- |
| `globalSettings__identityServer__certificatePassword` | unset (auto-generated) | Optional manual identity PFX password; image no longer sets `default_cert_password`; must match `identity.pfx` |
| `BACKUP_DB` | `1` | Enable/disable built-in backups (`0` disables) |
| `BACKUP_INTERVAL` | `next day` | Interval passed to `date -d` |
| `BACKUP_INTERVAL_FORMAT` | `%Y-%m-%d 00:00:00` | Time of day within the interval |
| `BACKUP_TIMEZONE` | `UTC` | Schedule timezone |
| `BACKUP_RETENTION_DAYS` | `32` | Retention; `0` disables cleanup |
| `BACKUP_ON_START` | `0` | Backup immediately on start (not a pre-upgrade backup) |
| `BACKUP_FILE_MODE` | `600` | Archive permissions |
| `BACKUP_INCLUDE_SETTINGS` | `false` | Include `/settings.env` (requires mount; holds secrets) |
| `BACKUP_DB_CLIENT_ARGS` | empty | Client options for backup + restore (e.g. `--skip-ssl`) |
| `BACKUP_DB_EXTRA_ARGS` | empty | Extra dump-only options |
| `BACKUP_MSSQL_SERVER_DIR` / `BACKUP_MSSQL_SHARED_DIR` | `/etc/bitwarden/mssql/backups` / `/mssql-backups` | SQL Server shared backup volume |

New in Server `GlobalSettings` during this window (optional, use
`globalSettings__section__property` env form):

- `globalSettings__identityServer__accessTokenLifetimeSeconds` (seconds,
  > 0; default per client = 3600; recommended minimum 600)
- `globalSettings__organizationInviteExpirationHours` (120),
  `globalSettings__organizationInviteReminderBatchSize` (500; 0 disables),
  `globalSettings__organizationInviteReminderIntervalHours` (120),
  `globalSettings__emergencyAccessInviteExpirationHours` (120),
  `globalSettings__providerInviteExpirationHours` (120)
- `globalSettings__twoFactorRememberTokenLifetimeInDays` (30)
- `globalSettings__enableOpenInviteLinkEmailVerification` (true)
- `globalSettings__mail__supportReplyToEmail`
- `globalSettings__sso__rsa15DeprecationDate` ("January 19, 2027") and
  `globalSettings__sso__rsa15DeprecationEmailCooldownInDays` (7)

Removed/renamed:

- `globalSettings__identityServer__certificatePassword` is no longer set by
  the image to `default_cert_password` (secret now generated per install).
- Internal server settings `ServiceBusSettings` and `SendDefaultHashKey`
  removed (not expected in Lite configuration).
- **Removed `POSTGRES_PASSWORD` / `POSTGRES_ROOT_PASSWORD`** (justified):
  - The previous server Compose file already set
    `POSTGRES_PASSWORD: ${BW_DB_PASSWORD}`, so the `POSTGRES_PASSWORD` line in
    `.env` was dead and duplicated the real secret. The new Compose file keeps
    the exact same mapping (`BW_DB_PASSWORD` → `POSTGRES_PASSWORD`); existing
    PostgreSQL volumes keep the password set at first initialization.
  - `POSTGRES_ROOT_PASSWORD` is **not supported** by the official `postgres`
    image: its entrypoint/docs only read `POSTGRES_PASSWORD`, `POSTGRES_USER`,
    `POSTGRES_DB`, `POSTGRES_INITDB_ARGS`, `POSTGRES_HOST_AUTH_METHOD`,
    `POSTGRES_PASSWORD_FILE` etc. PostgreSQL has no separate "root" account —
    `POSTGRES_USER` is created as superuser (here `BW_DB_USERNAME`). Passing
    `POSTGRES_ROOT_PASSWORD` was silently ignored before.
  - Both legacy lines can be deleted from `.env`; no functional change.
  - If `docker compose config` still prints
    `WARN The "POSTGRES_ROOT_PASSWORD" variable is not set`, Compose is
    interpolating a **stale Compose file or override** that still contains
    `${POSTGRES_ROOT_PASSWORD}` — the current template contains no reference
    to it. See §12.2 ("Stale Compose warning").
- Optional MySQL 8.0 example replaced by MariaDB 11.4 LTS
  (`MARIADB_VERSION`, `MARIADB_*` variables).
- `globalSettings__sqlServer__migrationExecutionTimeoutSeconds` was already
  added in 2026.8.1; it is now documented in `.env.example`.

### 9.4 Ancillary services assessment

| Service | Before | After | Notes |
| --- | --- | --- | --- |
| Bitwarden Lite | `v2026.8.1` (invalid GHCR tag) | `2026.11.3` | Upgraded; pin bare tag |
| PostgreSQL | `16-alpine` (floating) | `16.16-alpine` | Safe in-place minor patch. Major 16→17/18 requires dump/restore ([section 11](#11-postgresql-major-upgrade-path-16-to-18)); max supported by Lite is 18; PG 19 is not supported |
| MariaDB (optional) | MySQL 8.0 example | `mariadb:11.4.14` LTS | MySQL 8.0 is EOL (April 2026) and incompatible with Lite built-in backups; MariaDB 11.4 LTS avoids the 11.5+/12.x `utf8mb4_uca1400_ai_ci` collation regression ([bitwarden/server#7600](https://github.com/bitwarden/server/issues/7600)); 12.3 LTS exists but test before adopting |
| MSSQL (optional) | Microsoft image in upstream example | `ghcr.io/bitwarden/mssql` | Upstream Lite compose switched image + env vars + shared backup volume; check open issue #7877 before adopting |
| Host nginx | Debian 12 package | Patched version required | CVE-2026-123007/123633: fixed in ≥1.30.7 or ≥1.31.9; if not patched, disable HTTP/2 (`http2 off;` / remove `http2` from `listen`) until updated |
| Helper Alpine | `alpine` (floating) | `alpine:3.25.1` | Pinned helper image used by `scripts/backup.sh` and `scripts/restore.sh` |

### 9.5 Security improvements applied to this repository

- Bitwarden port now binds to `127.0.0.1:${BW_PORT_HTTP}` by default
  (`BW_BIND_ADDRESS`), not `0.0.0.0`.
- Container hardening: `no-new-privileges`, `tmpfs` for `/tmp` with
  `noexec,nosuid,nodev`, bounded `json-file` logs, dedicated logs volume.
- `scripts/*.sh` no longer export all `.env` secrets or pass database
  passwords in `docker run -e` / `-p` arguments; they use mode-600 credential
  files and `PGPASSFILE`/`--defaults-extra-file`, and restart Bitwarden if a
  backup fails mid-run.
- `scripts/update.sh` refuses `latest` and `v`-prefixed tags, verifies the
  image tag exists, optionally verifies the Cosign signature, and warns about
  the legacy identity password and missing `/backups` mount.
- `BW_VERSION`, `POSTGRES_VERSION`, `MARIADB_VERSION` and `ALPINE_VERSION` are
  pinned; duplicate/unused database secrets were removed.
- Built-in backup archives are documented as vault-equivalent secrets
  (mode 600, off-volume, encrypted off-site).

### 9.6 Optional rootless + read-only profile

The default template uses named volumes with the image's root entrypoint
(chown then drop to `PUID:PGID`, default 911) for upgrade compatibility.
For stronger isolation, apply a local `docker-compose.override.yml` that runs
the container rootless with a read-only root filesystem (supported since
2026.8.1 and covered by upstream Lite tests):

```yaml
# docker-compose.override.yml (not committed - .gitignore ignores it)
services:
  bitwarden:
    user: "${PUID:-911}:${PGID:-911}"
    read_only: true
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL
    volumes:
      - ./config:/etc/bitwarden
      - ./logs:/var/log/bitwarden
      - ./backups:/backups
```

Requirements:

```bash
# Host directories must exist and be owned by the runtime UID:GID
mkdir -p ./config ./logs ./backups
sudo chown -R "$(id -u):$(id -g)" ./config ./logs ./backups
# Set PUID/PGID in .env to match, e.g. PUID=1000 / PGID=1000
```

- Named volumes from the default template are **not** used in this mode;
  migrate their data first (backup + restore, or copy them into `./config`
  and `./logs` while the stack is stopped).
- `/tmp` is already mounted as tmpfs by `docker-compose.yml`, and
  `/etc/bitwarden`, `/var/log/bitwarden`, `/backups` must remain writable
  bind mounts.
- Verify `/etc/bitwarden` and `/var/log/bitwarden` ownership matches the
  runtime UID/GID; the rootless entrypoint refuses to start otherwise (it
  prints the offending files). `/backups` must be writable by that UID/GID
  (otherwise backups warn/fail). `PUID`/`PGID` env vars are unused in this
  mode because the entrypoint only creates/chowns as root.

---

## 10. Identity certificate password rotation

Required only for Bitwarden Lite installations **first started before
2026.11.3** that did not set their own
`globalSettings__identityServer__certificatePassword`. Versions before
2026.11.3 encrypted `/etc/bitwarden/identity.pfx` with the public fixed
password `default_cert_password`; anyone who obtains a copy of `identity.pfx`
(backup, support bundle) can recover the token-signing key. It does not
decrypt vault data, which remains end-to-end encrypted.

### 10.1 Confirm whether you are affected

```bash
docker compose exec bitwarden sh -c '
  for flag in "" -legacy; do
    printf "%s\n" default_cert_password |
      openssl pkcs12 $flag -in /etc/bitwarden/identity.pfx -noout -passin stdin 2>/dev/null &&
      { echo "Default password: rotate it."; exit 0; }
  done
  echo "Install-specific password."
'
```

Act on `Default password: rotate it.`

### 10.2 Rotate (after upgrading to 2026.11.3+)

Run from the directory containing `docker-compose.yml` (service name
`bitwarden`). Rotating re-encrypts the existing certificate: the signing key
does not change, so already-issued tokens stay valid and SSO IdPs need no
changes. Expect a brief interruption to sign-in while the container restarts.

```bash
# 1. Back up the current certificate
docker compose exec bitwarden cp -p /etc/bitwarden/identity.pfx /etc/bitwarden/identity.pfx.before-rotation

# 2. Re-encrypt with a new random password (mode 600 via umask 077)
docker compose exec bitwarden sh -eu -c '
  umask 077
  cd /etc/bitwarden
  openssl rand -hex 16 > identity.pfx.password.new
  openssl pkcs12 -in identity.pfx -nodes -passin pass:default_cert_password -out /tmp/identity.pem 2>/dev/null ||
    openssl pkcs12 -legacy -in identity.pfx -nodes -passin pass:default_cert_password -out /tmp/identity.pem
  openssl pkcs12 -export -in /tmp/identity.pem -out identity.pfx.new -passout file:identity.pfx.password.new
  rm -f /tmp/identity.pem
  echo "Re-encrypted."
'

# 3. Install password first, then certificate, and restart
docker compose exec bitwarden sh -eu -c '
  cd /etc/bitwarden
  mv identity.pfx.password.new identity.pfx.password
  mv identity.pfx.new identity.pfx
'
docker compose restart bitwarden

# 4. Verify: the check from 10.1 must return "Install-specific password."
# 5. Delete the backup (still protected by the public default password)
docker compose exec bitwarden rm /etc/bitwarden/identity.pfx.before-rotation
```

After rotating, versions before 2026.11.3 cannot open the certificate unless
the new password is set in `settings.env` as
`globalSettings__identityServer__certificatePassword`; the current version
reads `/etc/bitwarden/identity.pfx.password`. If you set
`globalSettings__identityServer__certificatePassword` manually, it must match
`identity.pfx`; never change it without re-encrypting.

> Note: `scripts/update.sh` checks for the legacy password after every update
> and prints a warning if rotation is still needed.

---

## 11. PostgreSQL major upgrade path (16 to 18)

`POSTGRES_VERSION=16.16-alpine` is the latest 16.x patch and is safe for
existing data directories. A same-major patch bump (`docker compose pull
postgres && docker compose up -d --wait` after a backup) is safe.

A **major** upgrade (16 → 17 or 18) cannot be done by changing the tag: the
data directory format is incompatible and the container will refuse to start.
Bitwarden Lite 2026.11.3 supports PostgreSQL up to **18**; PostgreSQL 19 is
refused by Lite's PostgreSQL 18 backup client.

Also note PostgreSQL 18+ official images changed `PGDATA` to
`/var/lib/postgresql/18/docker` and the declared volume to
`/var/lib/postgresql` (pre-18 images use `/var/lib/postgresql/data`). If you
migrate to 18, change the `postgres-data` mount target in `docker-compose.yml`
to `/var/lib/postgresql` (or explicitly set `PGDATA`).

Recommended dump/restore procedure (maintenance window; keep a backup).
Perform it **after** upgrading Bitwarden Lite to 2026.11.3, so the built-in
`/backup-db.sh` / `/restore-db.sh` tools are available:

```bash
# 0. With the old stack still running, take a combined backup (DB + config)
docker compose exec --user bitwarden bitwarden /backup-db.sh
# Keep a legacy backup too if you want scripts/restore.sh compatibility:
./scripts/backup.sh

# 1. Stop the stack
docker compose down

# 2. Preserve the old PG16 data volume under a rollback name, then recreate
#    the configured volume empty for PostgreSQL 18
docker volume create "${INSTANCE_NAME}-bitwarden-postgres-data-pg16"
docker run --rm \
  -v "${INSTANCE_NAME}-bitwarden-postgres-data":/from:ro \
  -v "${INSTANCE_NAME}-bitwarden-postgres-data-pg16":/to \
  alpine:3.25.1 sh -c 'cp -a /from/. /to/'
docker volume rm "${INSTANCE_NAME}-bitwarden-postgres-data"

# 3. Edit .env: POSTGRES_VERSION=18.7-alpine
#    Edit docker-compose.yml: mount postgres-data:/var/lib/postgresql
#    (PostgreSQL 18+ image PGDATA default is /var/lib/postgresql/18/docker)

# 4. Start only PostgreSQL 18 and wait until it is healthy
docker compose up -d postgres
docker compose ps postgres

# 5. Restore the combined backup (database + /etc/bitwarden) into PostgreSQL 18
docker compose run --rm --no-deps --entrypoint /restore-db.sh bitwarden \
  /backups/bitwarden-lite_<timestamp>.tar.gz --clean --yes

# 6. Start the full stack and verify migration + login + item decryption
docker compose up -d
docker compose exec -T bitwarden cat /var/log/bitwarden/admin.log | grep -E 'Application started|Migration failed'
```

If you only have the legacy `postgres_<timestamp>.sql.gz` dump, restore it
with the PostgreSQL 18 client after step 4:

```bash
gunzip -c /opt/bitwarden-backups/postgres_<timestamp>.sql.gz | \
  docker compose exec -T postgres psql -U "${BW_DB_USERNAME}" -d "${BW_DB_DATABASE}"
```

> Keep the `...-pg16` rollback volume untouched until the upgraded instance is
> verified (ideally for several days). Rolling back is then: stop the stack,
> remove the new volume, rename/recreate the configured volume from the
> `...-pg16` copy (or restore the pre-upgrade dump), set `POSTGRES_VERSION`
> back to `16.16-alpine`, restore the original compose mount
> `/var/lib/postgresql/data`, and start again. If your database uses the
> Bitwarden ICU collation, refresh it after the restore (section 7).

---

## 12. Compatibility check: previous server compose → current template

Comparison of the previous server Compose file (saved as
`backups/old-compose.yml` by the operator) with the current template.

### 12.1 Safe / unchanged

- **Container, network and data volumes keep the same names**:
  `${INSTANCE_NAME}-bitwarden-prod`, `${INSTANCE_NAME}-postgres`,
  `${INSTANCE_NAME}-bitwarden-network`, `${INSTANCE_NAME}-bitwarden-data`,
  `${INSTANCE_NAME}-bitwarden-postgres-data`. Existing data, attachments,
  `data-protection` keys and PostgreSQL files are reused without migration.
- **`POSTGRES_PASSWORD`, `POSTGRES_USER`, `POSTGRES_DB`** keep the same
  effective values (`BW_DB_PASSWORD` was already passed as
  `POSTGRES_PASSWORD`; see §9.3 for the removed dead variables
  `POSTGRES_PASSWORD`/`POSTGRES_ROOT_PASSWORD`).
- **`POSTGRES_INITDB_ARGS`** default stays `--encoding=UTF8 --locale=C`
  (overridable via `.env`); existing initialized volumes are unaffected.
- **Database memory limit** stays `DB_MEMORY_LIMIT=256m`. The Bitwarden
  memory limit default is raised to `BW_MEMORY_LIMIT=1g`; see §12.2 for the
  action required when `.env` explicitly sets `512m`.
- **`no-new-privileges`** is compatible with the Bitwarden entrypoint
  (root → `su-exec`) and the official postgres entrypoint (root → `gosu`).
- **Healthcheck** now runs every 30s (was 60s) and `pg_isready` also checks
  `-d ${BW_DB_DATABASE}`; behaviour is equivalent and stricter.

### 12.2 Points to check / possible problems on an existing server

| Old server setup | New template | Action / impact |
| --- | --- | --- |
| `BW_VERSION=latest` or `v2026.8.1` in `.env` | Compose default `2026.11.3` (bare tag); `update.sh` rejects `latest` and `v…` | Set `BW_VERSION=2026.11.3` in `.env` before updating |
| `BW_PORT_HTTP` set (typically `8080`) and port mapped on `0.0.0.0` | Same host/container port but bound to `127.0.0.1` (`BW_BIND_ADDRESS`) | Host nginx using `http://127.0.0.1:${BW_PORT_HTTP}` keeps working. If nginx connects via a LAN/bridge IP or runs in another container without loopback access, set `BW_BIND_ADDRESS=0.0.0.0` (and firewall the port) or move nginx to host networking |
| Old defaults `${BW_PORT_HTTP:-8491}:${BW_PORT_HTTP:-80}` (broken: image listens on `BW_PORT_HTTP`, default 8080) | Defaults `${BW_BIND_ADDRESS:-127.0.0.1}:${BW_PORT_HTTP:-8080}:${BW_PORT_HTTP:-8080}` | If `.env` omitted `BW_PORT_HTTP`, nginx was proxying to 8491; update it to 8080 |
| `POSTGRES_VERSION=16-alpine` in `.env` | New default `16.16-alpine`, but `.env` value wins | Set `POSTGRES_VERSION=16.16-alpine` in `.env` to pin the patch. Do not jump to 17/18 without the dump/restore migration (§11) |
| No logs volume (`admin.log` container-local) | New `${INSTANCE_NAME}-bitwarden-logs` volume at `/var/log/bitwarden` | Old logs are not migrated (they were ephemeral). New logs persist and rotate; `update.sh` skips previous log bytes when verifying migrations |
| `BW_MEMORY_LIMIT=512m` in `.env` (old default) | New compose default `1g`, but an explicit `.env` value wins | Raise to `BW_MEMORY_LIMIT=1g` (or `2g` with large attachments). In 2026.11.x, 512m caused OOM kills of the Admin process during startup/migration (~650 MiB anon, ~870 MiB peak measured); this looks like a hung migration. `update.sh` warns and suggests an OOM sanity check |
| No `/backups` mount and no automatic backups | New `/backups` bind mount (`BW_BACKUP_PATH`, default `./backups`); auto backups enabled by default (`BACKUP_DB=1`) | First start creates `./backups` relative to the Compose directory. Check free disk space (archives include DB + full `/etc/bitwarden`, including attachments and data-protection keys; retention 32 days). Set `BW_BACKUP_PATH` to a dedicated backup disk/path or `BACKUP_DB=0` to disable. If a cron job still runs `scripts/backup.sh` to `/opt/bitwarden-backups`, consider pointing `BW_BACKUP_PATH` there or disabling one mechanism to avoid duplicate archives |
| Custom `PUID`/`PGID` in `.env` (non-911) | Passed explicitly through `.env`/Compose; root entrypoint creates that user/group and recursively chowns `/etc/bitwarden`, `/var/log/bitwarden`, `/tmp/bitwarden`, `/backups` to `PUID:PGID` | Keep the custom values (set **both** `PUID` and `PGID`). `/backups` and mode-600 archives will be owned by the custom UID:GID, not 911; no manual chown needed while running as root. Only in rootless (`user:`) mode must host paths be pre-owned by the runtime UID:GID |
| Container wrote temp files to its writable layer | New `/tmp` tmpfs (`BW_TMPFS_SIZE`, default `768m`, RAM-backed) | tmpfs counts against `BW_MEMORY_LIMIT` (default `1g`). For large attachments, raise `BW_MEMORY_LIMIT` (e.g. `2g`) or lower `BW_TMPFS_SIZE` |
| Unbounded container logs | New `json-file` rotation (`10m` × 5) | Expected; adjust `LOG_MAX_SIZE`/`LOG_MAX_FILE` if needed |
| Optional MySQL service commented out; old `MYSQL_*` variables possible in `.env` | Optional `mariadb` service with `MARIADB_VERSION=11.4.14`, `MARIADB_*` variables and `${INSTANCE_NAME}-mariadb-data` volume | If you actually use MySQL/MariaDB, do **not** blindly uncomment: update `bitwarden.depends_on` from `postgres` to `mariadb`, rename vars/volume, and migrate with dump/restore (MySQL 8 is also incompatible with Lite built-in backups). If unused, old `MYSQL_*` vars are ignored |
| `docker-compose.override.yml` possibly present locally (gitignored) |  | Review local overrides for `user:`, `ports:`, `PUID`/`PGID`, image tags; Compose still merges them automatically |

#### Stale Compose warning about `POSTGRES_ROOT_PASSWORD`

The current `docker-compose.yml` contains **no** `${POSTGRES_ROOT_PASSWORD}`
reference (only the official image's `POSTGRES_PASSWORD` is mapped, from
`BW_DB_PASSWORD`). The warning
`The "POSTGRES_ROOT_PASSWORD" variable is not set. Defaulting to a blank string.`
is emitted by **Docker Compose interpolation**, not by the postgres image,
and means the YAML being loaded still contains `${POSTGRES_ROOT_PASSWORD}`
(old Compose file, an override or another file via `COMPOSE_FILE`). Do not
"fix" it by adding `POSTGRES_ROOT_PASSWORD=` to `.env`: the image ignores it
and the warning usually reveals that stale configuration is also being
applied (ports, volumes, etc.). Diagnose on the server from the Compose
project directory:

```bash
# Which files exist and could be picked up/merged?
ls -la compose.yaml compose.yml docker-compose.yaml docker-compose.yml docker-compose.override.yml 2>/dev/null
env | grep '^COMPOSE_' || true

# Where is POSTGRES_ROOT_PASSWORD referenced? (exclude backup copies)
grep -RIn 'POSTGRES_ROOT_PASSWORD' . --exclude-dir=.git --exclude-dir=backups

# Test the new file explicitly, ignoring COMPOSE_FILE/override merging
docker compose -f docker-compose.yml config --quiet

# Confirm the merged/interpolated source still contains the variable
docker compose config --no-interpolate 2>/dev/null | grep -n POSTGRES_ROOT_PASSWORD || true
```

If only `backups/old-compose.yml` matches the grep, Compose is being run from
the wrong directory or with `COMPOSE_FILE` set to the old file. Ensure the
new `docker-compose.yml` is deployed next to the production `.env`, remove or
update any stale `docker-compose.override.yml` containing the old variable,
and unset `COMPOSE_FILE` if it points to an old file.

#### Compose warning about `${INSTANCE_NAME}-bitwarden-logs`

Early versions of `scripts/update.sh` read the persisted log volume with
`docker run -v ...`, which created the named volume outside Compose (without
`com.docker.compose.project` labels). Docker Compose then warns:

```
WARN volume "<instance>-bitwarden-logs" already exists but was not created by Docker Compose.
```

The warning is harmless and the volume still works. `update.sh` now checks
whether the volume exists before mounting it, so this no longer happens on
new deployments. To remove an existing warning once, recreate this **logs-only**
volume when convenient (admin/api/nginx logs are lost; `/etc/bitwarden` and
backups are unaffected):

```bash
docker compose rm -sf bitwarden
docker volume rm "${INSTANCE_NAME}-bitwarden-logs"
docker compose up -d bitwarden
```

`docker compose stop` is not enough: the stopped container still references
the volume, so Docker refuses `docker volume rm`. Never use
`docker compose down -v` for this cleanup — it would also delete the Postgres
data volume and the Bitwarden data/attachment volume.

#### Stuck at `[5/7] Verifying database migration...`

Check the Admin log and OOM state:

```bash
docker compose exec -T bitwarden tail -n 30 /var/log/bitwarden/admin.log
docker inspect "${INSTANCE_NAME}-bitwarden-prod" --format 'OOMKilled={{.State.OOMKilled}}'
CONTAINER_STARTED_AT="$(docker inspect "${INSTANCE_NAME}-bitwarden-prod" --format '{{.State.StartedAt}}')"
docker compose logs --no-color --since "$CONTAINER_STARTED_AT" bitwarden
```

`OOMKilled` alone is not reliable for a child (`admin`) OOM killed while
supervisord stays alive; also check the current-startup logs for
`terminated by SIGKILL` / `Out of memory`.

- `Application started.` present: the migration actually completed. Older
  script versions waited for `Migration successful.`, which 2026.11.x filters
  from `admin.log` (Console provider minimum Warning) — update `scripts/update.sh`.
- `terminated by SIGKILL` / `OOMKilled=true`: the memory limit is too low;
  set `BW_MEMORY_LIMIT=1g` (or `2g`) in `.env` and recreate the container.
- `Database unavailable for migration` repeated: the Admin service cannot
  reach the database; check `BW_DB_*`, PostgreSQL health and credentials.

### 12.3 Recommended sequence on the server

1. `cp .env .env.bak` (mode 600) and review the points above; set
   `BW_VERSION=2026.11.3`, `POSTGRES_VERSION=16.16-alpine`, ensure
   `BW_MEMORY_LIMIT` is unset or at least `1g`; keep custom
   `PUID`/`PGID`; optionally remove `POSTGRES_PASSWORD` / `POSTGRES_ROOT_PASSWORD`.
2. Take a backup with the old image still running (`./scripts/backup.sh`).
3. Run `./scripts/update.sh` (or manual pull/recreate). It stops the old
   container before reading the persisted `admin.log` offset and verifies
   the new migration/startup marker (`Application started.` or
   `Migration successful.`). Note: `update.sh` only pulls/recreates
   `bitwarden`; after the Bitwarden upgrade, apply the safe PostgreSQL 16
   patch explicitly (same major, existing volume compatible):
   `docker compose pull postgres && docker compose up -d --wait postgres`.
4. Rotate the legacy `identity.pfx` password (§10) — required for installs
   first started before 2026.11.3.
5. Verify login + item decryption, `/backups` ownership/contents,
   `docker compose config` for port binding, and host nginx connectivity.
