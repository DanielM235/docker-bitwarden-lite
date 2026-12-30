# Migrating from Bitwarden Lite to Vaultwarden

This document documents the current Bitwarden Lite deployment, maps it to the
Vaultwarden replacement stack, and describes a safe cutover and rollback
procedure. Vaultwarden lives in its own repository/deployment directory; this
document intentionally does not copy Vaultwarden configuration files.

## 1. Current Bitwarden Lite configuration

The current stack in this repository is:

- **Application:** single `bitwarden` container running
  `ghcr.io/bitwarden/lite:2026.11.3` with an embedded nginx and several .NET
  services (Admin, API, Identity, Icons, Notifications, optional Events/SSO/SCIM).
- **Database:** PostgreSQL `16.16-alpine` by default (MariaDB optional, SQLite
  possible), with the database isolated on the Compose bridge network.
- **Configuration:** generated from `.env`; Lite's `BW_*` variables and
  `globalSettings__*` / `adminSettings__*` settings are passed through
  `env_file: .env`.
- **Exposure:** `127.0.0.1:${BW_PORT_HTTP:-8080}` on the host; TLS is terminated
  by host nginx. The HTTP port is not exposed on public interfaces.
- **Persistence:** named volumes for `/etc/bitwarden` and `/var/log/bitwarden`,
  a named PostgreSQL volume, and a host bind mount for `/backups`.
- **Hardening:** `no-new-privileges`, non-root after Lite's root entrypoint
  chowns and drops privileges, `tmpfs` on `/tmp`, bounded JSON logs, memory
  limits (1g default for Lite, 256m for PostgreSQL), and healthcheck `/alive`.
- **Backups:** built-in daily archives (database dump + `/etc/bitwarden`,
  including the data-protection key ring) on 2026.10.1+, plus legacy
  `scripts/backup.sh` / `scripts/restore.sh`; archives are mode 600 and should
  be encrypted off-site.
- **Updates:** pinned `BW_VERSION`, manual `scripts/update.sh` with optional
  Cosign verification, migration checks, and post-upgrade security warnings.

Operational points to preserve or review before migration:

- `BW_DOMAIN`, the actual custom port, SMTP settings, push installation
  credentials, HIBP key, Yubico credentials, and any admin emails live only in
  the host `.env` and must be transferred manually to Vaultwarden's `.env`
  (with Vaultwarden variable names; they are not drop-in compatible).
- `BW_REAL_IPS` is optional but should be configured to the Docker gateway
  address if accurate client IPs are needed behind nginx.
- `BW_ENABLE_ADMIN=true` is mandatory for Lite migrations; the admin HTTP path
  can still be blocked at the host nginx (see `nginx/bitwarden-lite.conf.example`).
- Bitwarden Lite's internal nginx serves the web UI and emits its own security
  headers, CSP, MIME types, upload limit (505M), and notification WebSocket
  routes. The host nginx should only handle TLS/proxy concerns and HSTS (see
  `docs/nginx.md`).

## 2. Target configuration mapping

| Bitwarden Lite | Vaultwarden equivalent |
| --- | --- |
| `ghcr.io/bitwarden/lite:2026.11.3` (multi-service container) | `vaultwarden/server:1.38.0` (single Rust binary; web vault and `/admin` embedded) |
| PostgreSQL service (default) | SQLite in the Vaultwarden data directory (no database container) |
| `INSTANCE_NAME` prefix for Compose names | `INSTANCE_NAME` prefix for Compose names |
| `BW_BIND_ADDRESS`, `BW_PORT_HTTP` | `VW_BIND_ADDRESS`, `VW_PORT_HTTP` (same custom port when replacing) |
| `BW_DOMAIN` (hostname without scheme) | `DOMAIN` (full `https://` URL, no trailing slash) |
| `PUID` / `PGID` with root entrypoint chown | `VW_UID` / `VW_GID` set directly as Compose `user:`; data directory must be pre-owned |
| Named `/etc/bitwarden` and `/var/log/bitwarden` volumes | Host bind mount `${VW_DATA_PATH:-./data}` at `/data`; container logs on stdout |
| Built-in `/backups` archives + legacy scripts | `scripts/backup.sh` / `scripts/restore.sh` over the SQLite data directory; optional `/vaultwarden backup` online snapshot |
| `BW_ENABLE_ADMIN=true` (required) + admin accounts | Admin disabled by default; optional `docker-compose.admin.yml` + `ADMIN_TOKEN_FILE` for temporary access |
| `globalSettings__disableUserRegistration` | `SIGNUPS_ALLOWED=false` (default in the Vaultwarden template) |
| `BW_ENABLE_NOTIFICATIONS=true` | WebSocket `ENABLE_WEBSOCKET=true` (same port); optional mobile push via `PUSH_ENABLED`, `PUSH_INSTALLATION_ID`, `PUSH_INSTALLATION_KEY` |
| `BW_ENABLE_ICONS=true` | Internal icon service by default; `DISABLE_ICON_DOWNLOAD=true` to disable downloads |
| `globalSettings__hibpApiKey` | `HIBP_API_KEY` |
| `globalSettings__yubico__*` | `YUBICO_CLIENT_ID`, `YUBICO_SECRET_KEY` |
| `globalSettings__mail__*` | `SMTP_HOST`, `SMTP_FROM`, `SMTP_FROM_NAME`, `SMTP_PORT`, `SMTP_SECURITY`, `SMTP_USERNAME`, `SMTP_PASSWORD` |
| `BW_REAL_IPS` | `IP_HEADER=X-Real-IP`, `IP_HEADER_TRUSTED_PROXIES=local` (or explicit proxy CIDRs) |
| Lite internal nginx security headers | Vaultwarden `AppHeaders` sends CSP, `X-Frame-Options: SAMEORIGIN` (omitted for connectors/WebSockets), `Referrer-Policy`, etc.; host nginx adds only HSTS |
| Host nginx `client_max_body_size 505M` | Host nginx `client_max_body_size 525M` (Vaultwarden Rocket limit) |
| Built-in scheduled backups | No in-app scheduler; schedule `scripts/backup.sh` with cron/systemd timer |
| `scripts/update.sh` with Cosign check | Vaultwarden `scripts/update.sh` with pinned tag, image existence check, backup, healthcheck, and rollback notes |

Vaultwarden also has settings with no direct Bitwarden Lite equivalent (for
example `ORG_CREATION_USERS`, `SHOW_PASSWORD_HINT`, `SENDS_ALLOWED`,
`PASSWORD_HINTS_ALLOWED`, SSO/SCIM capabilities). Review the Vaultwarden
`ENVIRONMENT_VARIABLES.md` before copying settings. Vaultwarden recommends
managing configuration through environment variables; `config.json` written by
the `/admin` panel overrides environment variables and should be avoided.

## 3. Network, TLS, and nginx differences

Both deployments use host nginx for TLS and the same public domain, and they
are **never active at the same time**. They can therefore use the same custom
loopback port and domain; cutover is a stop/start operation.

Vaultwarden's web vault is embedded in the container and served by Rocket on
the same HTTP port:

- **HTTPS is required** for the web vault because browsers require a secure
  context for Web Crypto. Keep TLS terminated at host nginx; do not enable
  Vaultwarden's experimental `ROCKET_TLS`.
- **WebSockets** are handled on the same port at `/notifications/hub` and
  `/notifications/anonymous-hub`; the old separate port 3012 is gone. nginx
  must forward `Upgrade` and a mapped `Connection` header.
- **Proxy headers:** send `Host`, `X-Real-IP`, `X-Forwarded-For`,
  `X-Forwarded-Proto`, `X-Forwarded-Host`, and `X-Forwarded-Port`. Set
  `IP_HEADER=X-Real-IP` and `IP_HEADER_TRUSTED_PROXIES=local` in Vaultwarden
  when nginx is on the same host/Docker network.
- **Application headers:** Vaultwarden emits its own CSP, `Permissions-Policy`,
  `Referrer-Policy`, `X-Content-Type-Options`, `X-Frame-Options` (except
  connector pages and WebSocket upgrades), `X-XSS-Protection: 0`,
  `X-Robots-Tag`, and `Cross-Origin-Resource-Policy`. Do not duplicate these at
  the host nginx; in particular, adding `X-Frame-Options` at the host can break
  WebAuthn/Duo connector popups.
- **Static UI/MIME types:** served by Vaultwarden's embedded web vault; do not
  configure a static `root`, `types`, or MIME overrides in nginx.
- **Uploads:** set `client_max_body_size 525M` to match Rocket's 525 MB limit.
- **Token logging:** disable access logging for `/notifications/hub` and
  `/notifications/anonymous-hub` (or redact query parameters) because the
  WebSocket URL carries a token.

The Vaultwarden repository contains the matching hardened example in its
`nginx/` directory and a detailed comparison in `docs/nginx.md`.

## 4. Data compatibility and migration limits

Bitwarden Lite and Vaultwarden do **not** share a database schema (EF
migrations vs Diesel schema; different stored procedures and data layouts).
Do not copy the PostgreSQL database, named volumes, or `/etc/bitwarden` into
Vaultwarden. A direct database import is unsupported.

Migration is account-by-account and vault-by-vault using Bitwarden's export
format:

1. **Personal vault:** export from the Bitwarden web vault/client as
   **password-protected `.json`** (preferred) or plaintext JSON handled
   securely. Import as Bitwarden JSON into the corresponding Vaultwarden
   account.
2. **Organizations/shared vaults:** export each organization vault separately,
   recreate the organization, members, roles, collections, and permissions in
   Vaultwarden, then import the exported JSON into the appropriate collection.
3. **Attachments:** attachments are not carried by a normal JSON import. Use
   Bitwarden's export/download options to retrieve them and upload them again
   to the matching items in Vaultwarden.
4. **Sends:** Sends are not migrated by the vault import; recreate them if still
   needed.
5. **Account security settings:** account-level 2FA providers, login passkeys
   (WebAuthn credentials are origin/domain-bound), API keys, emergency access,
   devices, and active sessions must be reconfigured/re-enrolled. TOTP seeds
   stored inside vault items should migrate with the items, but verify them.
6. **Verification:** after each import, compare item counts, folders, favorites,
   custom fields, password history, TOTP, notes, and attachments, and log in
   with real clients to confirm decryption.

Vaultwarden 1.38.0 supports Bitwarden's V2 encryption and client compatibility
requirements: accounts created with 1.38.0 (and accounts upgraded to V2
encryption) require clients 2026.10.1 or newer. Update all Bitwarden clients
before creating the Vaultwarden accounts.

## 5. Cutover procedure

Because only one stack runs at a time and both use the same custom port:

1. **Prepare** the Vaultwarden `.env`: same `DOMAIN`, same custom
   `VW_PORT_HTTP`/`VW_BIND_ADDRESS`, SQLite data directory prepared and owned
   by `VW_UID:VW_GID`, signups temporarily allowed only if needed, admin
   disabled by default. Prepare the Vaultwarden nginx site from its example.
2. **Back up Bitwarden Lite** with both the built-in backup command and the
   legacy `scripts/backup.sh`; verify the archives and store them off the
   Docker volumes. Record the current Bitwarden `.env` settings (SMTP, push,
   HIBP, Yubico, admin emails, port, domain).
3. **Export** every personal and organization vault from Bitwarden Lite as
   password-protected JSON. Download attachments separately. Keep the exports
   in a mode-600 temporary directory and delete them after successful
   verification.
4. **Stop Bitwarden Lite** (`docker compose down` in this repository) after
   exports are complete. Do not delete its volumes.
5. **Start Vaultwarden** on the same custom port. Install the Vaultwarden nginx
   site (same domain and upstream port) and reload nginx.
6. **Create Vaultwarden accounts** using the same email addresses (and strong
   master passwords). If SMTP is not ready, temporarily enable signups or use
   the admin override to invite the accounts; immediately disable signups and
   invitations after account creation.
7. **Import** the exported JSON files and re-upload attachments. Verify
   decryption and client sync with a test account/client before importing
   everything at once.
8. **Harden** the final state: set `SIGNUPS_ALLOWED=false`,
   `INVITATIONS_ALLOWED=false`, `SHOW_PASSWORD_HINT=false`, confirm `/admin` is
   disabled (no admin override active), and run `docker compose up -d
   --force-recreate vaultwarden` after `.env` changes.
9. **Monitor** Vaultwarden logs, healthcheck, login, sync, attachments, and
   WebSocket notifications. Keep the stopped Bitwarden volumes and backups
   untouched for the rollback window.

Do not run Bitwarden Lite and Vaultwarden simultaneously on the same host,
port, or domain. Do not point nginx at both.

## 6. Admin panel during migration

- **Bitwarden Lite:** keep `BW_ENABLE_ADMIN=true` in `.env`; Lite needs the
  Admin service for database migrations. The host nginx example blocks external
  `/admin` by default. Temporarily replace that block with an IP/VPN allowlist
  when the Lite admin UI is needed.
- **Vaultwarden:** the main Compose file passes no `ADMIN_TOKEN` or
  `ADMIN_TOKEN_FILE`, so `/admin` is disabled. To use it, generate an Argon2id
  token hash with the Vaultwarden image, store it in a mode-600
  `secrets/admin_token` file, and start with
  `docker compose -f docker-compose.yml -f docker-compose.admin.yml up -d --force-recreate vaultwarden`.
  Disable it again by recreating with `docker compose up -d --force-recreate vaultwarden`
  without the admin override. Never set `DISABLE_ADMIN_TOKEN=true`.

## 7. Rollback

If Vaultwarden fails validation:

1. Stop Vaultwarden (`docker compose down` in its repository). Keep its data
   directory for investigation.
2. Re-enable the Bitwarden Lite nginx site from
   `nginx/bitwarden-lite.conf.example` (or the previous deployed site file).
3. Start Bitwarden Lite again (`docker compose up -d` in this repository) on
   the same custom port. Its volumes and database are unchanged.
4. Inform users that changes made in Vaultwarden after cutover are not present
   in Bitwarden Lite; re-export/re-import only if a second migration window is
   planned.

Only remove Bitwarden Lite volumes, PostgreSQL data, or backups after the
Vaultwarden deployment has been validated for a suitable retention period and
the user has explicitly chosen to decommission the old stack.
