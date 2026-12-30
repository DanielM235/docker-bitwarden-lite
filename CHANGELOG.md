# Changelog

All notable changes to this Docker Compose configuration are documented here.

## 2026-12-29 — Hardened nginx example and Vaultwarden migration notes

### Added

- **Hardened nginx example** (`nginx/bitwarden-lite.conf.example`): fixes the
  site-template issues found during the reverse-proxy review. It uses one
  consistent server name, redirects HTTP with a plain 301, keeps HTTP/2 off by
  default, sets HSTS only (application security headers are already emitted by
  Lite's bundled nginx), raises `client_max_body_size` to 505M, maps WebSocket
  `Connection` upgrades, adds proxy timeouts, disables access logging for
  notification paths carrying tokens, and blocks external `/admin` access by
  default. `BW_ENABLE_ADMIN=true` remains required in `.env` for migrations;
  the nginx block only affects HTTP administration access.
- **nginx analysis** (`docs/nginx.md`): documents the review of the original
  snippet and the reasons for each change, including the `X-Frame-Options DENY`
  conflict with Lite's `SAMEORIGIN`, duplicated headers, missing upload limit,
  the unnecessary `types` block, and client IP handling via `BW_REAL_IPS`.
- **Migration guide** (`docs/migration-to-vaultwarden.md`): records the current
  Bitwarden Lite audit, Vaultwarden parity mapping, network/TLS/nginx
  differences, data migration limits, cutover using the same port/domain, and
  rollback procedure.

### Changed

- **README nginx section** now points to the maintained site example and
  analysis instead of an inline snippet that could drift.
- No `docker-compose.yml`, `.env.example`, or runtime script behavior changed
  in this entry.

## 2026-12-29 — Bitwarden Lite 2026.11.3 upgrade (config 2.0.0)

### Changed

- **Bitwarden Lite**: `v2026.8.1` → `2026.11.3` (GHCR tags have no `v`
  prefix; the previous `v2026.8.1` tag did not exist). Release notes:
  <https://github.com/bitwarden/self-host/releases/tag/v2026.11.3>.
- **PostgreSQL**: `16-alpine` → `16.16-alpine` (latest 16.x patch, safe for
  existing volumes). Bitwarden Lite 2026.11.3 supports PostgreSQL up to 18;
  PostgreSQL 19 is refused by its backup client. A 16 → 18 major upgrade
  requires a dump/restore migration (documented in `docs/updates.md`).
- **Optional MariaDB service**: replaced the EOL MySQL 8.0 example with
  MariaDB 11.4.14 LTS (`MARIADB_*` variables, random root password,
  `healthcheck.sh`). Stock MySQL 8/9 is incompatible with Lite's built-in
  `mariadb-dump` backups; MariaDB 11.5+/12.x default collation change
  (bitwarden/server#7600) is avoided.
- **Helper image**: pinned `alpine:3.25.1` in `scripts/backup.sh` and
  `scripts/restore.sh` (previously floating `alpine`).
- **Container hardening**: published port now binds `127.0.0.1` by default
  (`BW_BIND_ADDRESS`), added `no-new-privileges`, parameterized tmpfs `/tmp`
  (`BW_TMPFS_SIZE`, default `768m`, `noexec,nosuid,nodev`), bounded
  `json-file` log rotation, and a dedicated `bitwarden-logs` volume.
- **Memory limit**: `BW_MEMORY_LIMIT` default raised from `512m` to `1g`.
  Bitwarden Lite 2026.11.x runs several .NET services in one container
  (~650 MiB anonymous RAM, ~870 MiB peak during startup/migration); `512m`
  causes OOM kills of the Admin service during migration. An explicit
  `BW_MEMORY_LIMIT=512m` in `.env` still overrides the default and must be
  raised.
- **Scripts**: `backup.sh`/`restore.sh` no longer export `.env` secrets or
  pass database passwords in `docker run` argv/env; they use mode-600
  credential files (`PGPASSFILE`, `--defaults-extra-file`). `backup.sh`
  restarts Bitwarden if a backup fails mid-run and respects `BW_DB_FILE` for
  SQLite; both scripts reject `BW_DB_FILE` values outside `/etc/bitwarden/`
  or containing `..` traversal. `update.sh` loads only non-secret settings,
  rejects `latest` and `v`-prefixed tags, verifies the image tag exists,
  optionally verifies the Cosign signature
  (`BW_VERIFY_SIGNATURE=auto|true|false`), stops the old container and
  records the persisted `admin.log` byte offset before recreating it so only
  newly appended entries are inspected, warns on OOM kills, and checks the
  legacy identity password and `/backups` mount after upgrading.

### Fixed

- **`update.sh` migration check on 2026.11.x**: Admin's Console logger is
  configured at Warning minimum (except `Microsoft.Hosting.Lifetime`), so the
  Information-level `Migration successful.` line never appears in
  `/var/log/bitwarden/admin.log`. The script now also accepts
  `Application started.` (logged after all hosted services, including database
  migrations, complete), reports exec/read errors instead of looping silently,
  and prints container logs plus an OOM hint on timeout.
- **`update.sh` unmanaged logs volume**: `capture_admin_log_size` no longer
  runs `docker run -v` for a missing volume, which previously created
  `${INSTANCE_NAME}-bitwarden-logs` without Compose labels and triggered
  `volume ... already exists but was not created by Docker Compose` on every
  later `docker compose up`. Existing unmanaged volumes are detected with
  cleanup instructions.
- **Docker Compose best practices**: parameterized restart policy, logging,
  tmpfs size and PostgreSQL initdb args; added `hostname` and explicit
  `PUID`/`PGID` pass-through. `BW_DB_PASSWORD` is the single source of truth
  for `POSTGRES_PASSWORD`.
- **Removed dead PostgreSQL variables**: `POSTGRES_PASSWORD` in `.env` was
  already ignored by the old Compose file (it passed `BW_DB_PASSWORD` as
  `POSTGRES_PASSWORD`), and `POSTGRES_ROOT_PASSWORD` is not supported by the
  official `postgres` image (only `POSTGRES_PASSWORD` sets the superuser
  password; `POSTGRES_USER` is the superuser, there is no separate root
  account). Passing it was silently ignored. Existing volumes are unaffected;
  the legacy lines can be deleted from `.env`.

### Added

- **Built-in automatic backups** (Bitwarden Lite 2026.10.1+): mounted
  `${BW_BACKUP_PATH:-./backups}:/backups`; documented `BACKUP_*` variables,
  archive sensitivity (contains plaintext data-protection keys), manual
  `/backup-db.sh`, and `/restore-db.sh` restore procedure.
- **Upgrade skill** `.github/skills/upgrade-bitwarden-lite/SKILL.md` covering
  breaking changes, environment variables, major version checks, ancillary
  services, security review, validation and rollback.
- **Version diff notes** in `docs/updates.md` (2026.8.1 → 2026.11.3:
  release timeline, breaking/behavioural changes, added/removed env vars,
  ancillary services, security fixes, PostgreSQL major upgrade path).
- **Compatibility check vs previous server Compose** in `docs/updates.md`
  §12: port binding/default changes, `BW_VERSION`/`POSTGRES_VERSION` pins,
  new backups/logs mounts and disk impact, tmpfs vs memory limit, custom
  `PUID`/`PGID` ownership, optional MariaDB migration, local override review.
- Documented new/hardened environment variables: `BW_BIND_ADDRESS`,
  `BW_BACKUP_PATH`, `BW_TMPFS_SIZE`, `BACKUP_*`, `PUID`/`PGID`,
  `BW_ENABLE_IPV6`, `globalSettings__identityServer__certificatePassword`,
  `globalSettings__identityServer__accessTokenLifetimeSeconds`,
  `globalSettings__sqlServer__migrationExecutionTimeoutSeconds`, logging and
  resource variables.
- Clarified backup ownership: the Lite image accepts any numeric non-zero
  `PUID`/`PGID` when started as root; its entrypoint recursively chowns
  `/backups` to that custom UID:GID (911 is only the unset default), so
  existing custom UIDs keep owning mode-600 archives. Rootless mode instead
  requires host paths pre-owned by the runtime UID:GID.

### Security

- **Identity certificate password (required action)**: Bitwarden Lite
  pre-2026.11.3 encrypted `/etc/bitwarden/identity.pfx` with the public fixed
  password `default_cert_password`. Installations first started before
  2026.11.3 (including this deployment) must rotate it after upgrading; see
  `docs/updates.md` section 10. `scripts/update.sh` now warns when rotation is
  still required.
- **Lite `/attachments` route restricted** (2026.11.1/2026.11.3): only
  `/attachments/send/` is served by nginx; other paths return 404.
- **Base image security**: Alpine 3.24 with nginx 1.30.9 (.NET 10.0.16),
  which fixes CVE-2026-123007 / CVE-2026-123633 (HTTP/2 RCE). Host nginx must
  be patched separately (≥ 1.30.7 or ≥ 1.31.9).
- **Server 2026.10–2026.11**: collection permission check on cipher creation,
  SSO error detail disclosure fix, account recovery/collection security
  improvements, SAML OAEP-only key transport (RSA 1.5 deprecated).
- **Host exposure**: Bitwarden Lite HTTP port is no longer bound to all
  interfaces by default; nginx sample updated (TLS 1.2/1.3, `SAMEORIGIN`,
  `Referrer-Policy`, `server_tokens off`, `client_max_body_size 505M`).
- **Supply chain**: optional Cosign verification of `ghcr.io/bitwarden/lite`
  in `scripts/update.sh`.

### Upgrade notes

- Update `BW_VERSION` in `.env` from `v2026.8.1` to `2026.11.3` (no `v`).
- Take a backup with the old image running before pulling (`./scripts/backup.sh`
  works on 2026.8.1; `/backup-db.sh` is available from 2026.10.1+).
- After upgrading, rotate the legacy identity certificate password
  (`docs/updates.md` section 10) and verify `/backups` receives an archive.
- If you set `POSTGRES_PASSWORD`, `POSTGRES_ROOT_PASSWORD` or `MYSQL_*` in your
  `.env`, they can be removed: `BW_DB_PASSWORD` is the single source for
  PostgreSQL/MariaDB; existing volumes and their initialized passwords are
  unaffected.
- Keep custom `PUID`/`PGID` values in `.env` (set both). `/backups` and its
  mode-600 archives will be owned by that custom UID:GID; 911 is only used
  when unset. Ensure `BW_MEMORY_LIMIT` is unset or at least `1g` (512m
  OOM-kills the Admin service in 2026.11.x); use `2g` or a smaller
  `BW_TMPFS_SIZE` for very large attachments.
- New accounts created from server/web 2026.11.0 use updated encryption
  algorithms (vault data, public-key encryption, signatures); existing
  accounts are unaffected until a future migration. Check client compatibility
  and keep a verified backup.
- SAML SSO users: check IdP encryption algorithm (OAEP only accepted from
  server 2026.11.2; RSA 1.5 removal date displayed as January 19, 2027).
- PostgreSQL 16 → 18 is a separate major migration; see `docs/updates.md`
  section 11. Do not bump to PostgreSQL 19.
