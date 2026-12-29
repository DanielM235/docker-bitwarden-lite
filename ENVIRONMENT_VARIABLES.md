# Bitwarden Lite Environment Variables

Complete reference for all environment variables available in Bitwarden Lite deployment.

## Table of Contents

1. [Configuration Management](#configuration-management)
2. [Required Variables](#required-variables)
3. [Instance Configuration](#instance-configuration)
4. [Database Configuration](#database-configuration)
5. [Port Configuration](#port-configuration)
6. [SSL/TLS Configuration](#ssltls-configuration)
7. [Service Toggles](#service-toggles)
8. [Automatic Backups](#automatic-backups)
9. [SMTP Configuration](#smtp-configuration)
10. [Security & Authentication](#security--authentication)
11. [Advanced Configuration](#advanced-configuration)
12. [Docker Compose Specific Variables](#docker-compose-specific-variables)

---

## Configuration Management

Variables for tracking and managing configuration versions.

### CONFIG_VERSION
- **Description**: Configuration file version for tracking changes
- **Required**: No
- **Default**: `2.0.0`
- **Example**: `2.0.0`, `1.0.0`
- **Notes**: Helps identify which configuration template version is in use. Update this when making significant changes to your configuration.

### BW_VERSION
- **Description**: Bitwarden Lite Docker image version to use
- **Required**: No
- **Default**: `2026.11.3` (template default; pin in production)
- **Example**: `2026.11.3`, `2026.10.1`
- **Notes**: 
  - **Pin a specific image tag** in production (e.g. `2026.11.3`); do not use `latest`
  - **No `v` prefix**: GitHub release tags are `v2026.11.3`, but GHCR image tags are `2026.11.3`. `ghcr.io/bitwarden/lite:v2026.11.3` does not exist.
  - Database migrations run automatically when the Admin service starts - no separate migration step is required
  - Use `scripts/update.sh` for safe, verified updates (it rejects `latest` and `v`-prefixed tags)
  - Check releases at: https://github.com/bitwarden/self-host/releases and image tags at: https://github.com/bitwarden/self-host/pkgs/container/lite
  - Latest stable release: **2026.11.3** (as of December 2026)
  - See `docs/updates.md` and the `upgrade-bitwarden-lite` skill for the upgrade runbook

---

## Required Variables

These variables **must** be set for Bitwarden Lite to function properly.

### BW_DOMAIN
- **Description**: The domain where Bitwarden will be accessed
- **Required**: Yes
- **Example**: `vault.example.com`
- **Notes**: Do not include `http://` or `https://` prefix

### BW_INSTALLATION_ID
- **Description**: Installation ID from Bitwarden
- **Required**: Yes
- **How to obtain**: Visit https://bitwarden.com/host/ and enter your email
- **Example**: `xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx`
- **Notes**: Required for Bitwarden to function, even for self-hosted instances

### BW_INSTALLATION_KEY
- **Description**: Installation Key from Bitwarden
- **Required**: Yes
- **How to obtain**: Visit https://bitwarden.com/host/ and enter your email
- **Example**: `xxxxxxxxxxxxxxxxxxxx`
- **Notes**: Keep this secret - treat it like a password

---

## Instance Configuration

Variables for managing instance naming and avoiding container collisions.

### INSTANCE_NAME
- **Description**: Unique identifier for this Bitwarden instance
- **Required**: Yes (for this Docker Compose setup)
- **Default**: `bitwarden`
- **Example**: `bitwarden`, `bitwarden-prod`, `bitwarden-test`
- **Notes**: Used to prefix container names, networks and volumes. Allows running multiple instances on the same host without conflicts.

### PUID / PGID
- **Description**: UID/GID the Bitwarden Lite container runs as after its root entrypoint creates the user/group and chowns data/log/backup paths
- **Required**: No
- **Default**: `911` / `911` (image default)
- **Example**: `PUID=1000`, `PGID=1000`
- **Notes**:
  - **Any numeric, non-zero UID/GID is accepted** when the container starts as root (the default in this Compose file). The entrypoint runs `addgroup -g PGID bitwarden`, `adduser -u PUID ...`, then recursively `chown`s `/etc/bitwarden`, `/var/log/bitwarden`, `/tmp/bitwarden` **and `/backups`** to `PUID:PGID` before dropping privileges with `su-exec`.
  - **Keep your existing custom values** if the previous deployment used them: do not switch back to 911. The host `BW_BACKUP_PATH` directory and mode-`600` backup archives will be owned by your custom `PUID:PGID` (the entrypoint chowns `/backups` recursively at every start, so no manual chown is required while running as root).
  - Set **both** `PUID` and `PGID`: setting only `PUID` leaves `PGID` at 911 and creates a mismatched group on the host.
  - Set to your host user's `id -u` / `id -g` if you want host access to backups without root (`BACKUP_FILE_MODE=640` also works when an off-box copier shares the group).
  - Changing these values after deployment triggers a recursive chown of the mounted paths on the next start (can take time with large attachment stores).
  - **Rootless exception**: with an explicit `user:` override, the entrypoint skips user creation and chown checks; `PUID`/`PGID` are unused and `/etc/bitwarden`, `/var/log/bitwarden` and `/backups` must already be owned/writable by the container UID/GID (see `docs/updates.md` §9.6).

---

## Database Configuration

Bitwarden Lite supports multiple database providers: SQLite, PostgreSQL, MySQL/MariaDB, and MSSQL.

### BW_DB_PROVIDER
- **Description**: Database provider to use
- **Required**: Yes
- **Allowed values**: `sqlite`, `postgresql`, `mysql`, `mariadb`, `sqlserver`
- **Default**: `postgresql` (in `.env.example`; the image default is `mysql`)
- **Example**: `postgresql`
- **Notes**: 
  - SQLite: Simplest, no additional database service needed
  - PostgreSQL: Recommended for production; supported up to PostgreSQL 18 by Lite 2026.11.3 (PostgreSQL 19 is not supported by the built-in backup client)
  - MySQL/MariaDB: Alternative production option. Use MariaDB with the built-in backups: stock MySQL 8/9's `caching_sha2_password` authentication is not supported by the `mariadb-dump` client shipped in Lite 2026.11.3
  - MSSQL: Enterprise option (amd64 only for built-in backups; requires a shared backup volume)

### BW_DB_SERVER
- **Description**: Database server hostname or IP
- **Required**: Yes (except for SQLite)
- **Example**: `postgres`, `mysql`, `192.168.1.100`
- **Notes**: Use service name from docker-compose.yml when using container database

### BW_DB_DATABASE
- **Description**: Name of the Bitwarden database
- **Required**: Yes (except for SQLite)
- **Default**: `bitwarden_vault`
- **Example**: `bitwarden_vault`, `bitwarden`
- **Notes**: Database must exist before starting Bitwarden

### BW_DB_USERNAME
- **Description**: Database username
- **Required**: Yes (except for SQLite)
- **Example**: `bitwarden`
- **Security**: Create a dedicated user with only necessary permissions

### BW_DB_PASSWORD
- **Description**: Database password
- **Required**: Yes (except for SQLite)
- **Example**: `your_super_secure_password_min_32_chars`
- **Security**: 
  - Use minimum 32 random characters (e.g. `openssl rand -hex 32`)
  - Never commit to version control (`chmod 600 .env`)
  - Rotate regularly
- **Notes**: This is the single source of truth for the database password. `docker-compose.yml` maps it to the official postgres image's required `POSTGRES_PASSWORD` (or `MARIADB_PASSWORD`) for the database container, so there is no duplicate password variable.
  - `POSTGRES_PASSWORD` and `POSTGRES_ROOT_PASSWORD` from older templates are **not used**: the previous Compose file already passed `BW_DB_PASSWORD` as `POSTGRES_PASSWORD`, and the official `postgres` image does not support `POSTGRES_ROOT_PASSWORD` (only `POSTGRES_PASSWORD`, `POSTGRES_USER`, `POSTGRES_DB`, `POSTGRES_INITDB_ARGS`, `POSTGRES_HOST_AUTH_METHOD`; `POSTGRES_USER` is the superuser). They can be deleted from `.env`; existing volumes keep the password set at first initialization.

### BW_DB_PORT
- **Description**: Custom database port
- **Required**: No
- **Default**: Depends on provider (PostgreSQL: 5432, MySQL: 3306, MSSQL: 1433)
- **Example**: `5432`
- **Notes**: Only needed if using non-standard port

### BW_DB_FILE
- **Description**: Path to SQLite database file
- **Required**: No (only for SQLite)
- **Default**: `/etc/bitwarden/vault.db`
- **Example**: `/etc/bitwarden/custom_vault.db`
- **Notes**: Path must be within mounted volume

---

## Port Configuration

Configure which ports Bitwarden uses for HTTP/HTTPS traffic.

### BW_BIND_ADDRESS
- **Description**: Host address to bind the published HTTP port to
- **Required**: No
- **Default**: `127.0.0.1`
- **Example**: `127.0.0.1`, `0.0.0.0`
- **Notes**:
  - `127.0.0.1` (recommended) keeps the container reachable only by a reverse proxy running on the same host
  - Set `0.0.0.0` only when nginx runs on another host and the port is protected by a firewall/TLS
  - Traffic on `BW_PORT_HTTP` is plain HTTP unless `BW_ENABLE_SSL=true`

### BW_PORT_HTTP
- **Description**: HTTP port used by Bitwarden Lite inside the container and published on the host
- **Required**: No
- **Default**: `8080`
- **Example**: `8080`, `8081`, `8082`
- **Notes**: 
  - Map this port to host for nginx reverse proxy
  - Different instances should use different ports
  - Do not use port 80 when behind reverse proxy

### BW_PORT_HTTPS
- **Description**: Port for HTTPS traffic inside the container
- **Required**: No
- **Default**: `8443`
- **Example**: `8443`, `8444`
- **Notes**: 
  - Only needed if SSL is handled by Bitwarden container
  - Typically not used when behind nginx reverse proxy

---

## SSL/TLS Configuration

SSL/TLS settings for Bitwarden container. When using nginx reverse proxy, these are typically not needed.

### BW_ENABLE_SSL
- **Description**: Enable SSL/TLS in Bitwarden container
- **Required**: No
- **Allowed values**: `true`, `false`
- **Default**: `false`
- **Notes**: 
  - Set to `false` when using nginx reverse proxy (recommended)
  - Set to `true` only if handling SSL within container

### BW_SSL_CERT
- **Description**: Name of SSL certificate file
- **Required**: No (only if BW_ENABLE_SSL=true)
- **Default**: `ssl.crt`
- **Example**: `bitwarden.crt`
- **Notes**: File must be in `/etc/bitwarden` directory

### BW_SSL_KEY
- **Description**: Name of SSL private key file
- **Required**: No (only if BW_ENABLE_SSL=true)
- **Default**: `ssl.key`
- **Example**: `bitwarden.key`
- **Notes**: File must be in `/etc/bitwarden` directory

### BW_ENABLE_SSL_CA
- **Description**: Use SSL with Certificate Authority
- **Required**: No
- **Allowed values**: `true`, `false`
- **Default**: `false`

### BW_SSL_CA_CERT
- **Description**: Name of SSL CA certificate file
- **Required**: No (only if BW_ENABLE_SSL_CA=true)
- **Default**: `ca.crt`
- **Notes**: File must be in `/etc/bitwarden` directory

### BW_ENABLE_SSL_DH
- **Description**: Use SSL with Diffie-Hellman key exchange
- **Required**: No
- **Allowed values**: `true`, `false`
- **Default**: `false`

### BW_SSL_DH_CERT
- **Description**: Name of Diffie-Hellman parameters file
- **Required**: No (only if BW_ENABLE_SSL_DH=true)
- **Default**: `dh.pem`
- **Notes**: File must be in `/etc/bitwarden` directory

### BW_SSL_PROTOCOLS
- **Description**: SSL/TLS protocols to enable
- **Required**: No
- **Default**: System default (recommended)
- **Example**: `TLSv1.2 TLSv1.3`
- **Notes**: Leave empty for recommended defaults

### BW_SSL_CIPHERS
- **Description**: SSL cipher suites to enable
- **Required**: No
- **Default**: System default (recommended)
- **Notes**: Leave empty for recommended defaults. Advanced users only.

---

## Service Toggles

Enable or disable optional Bitwarden services to optimize resource usage.

### BW_ENABLE_IPV6
- **Description**: Enable IPv6 listener in the bundled nginx
- **Required**: No
- **Allowed values**: `true`, `false`
- **Default**: `true` (image default)
- **Notes**: Set to `false` only if your host/network has broken IPv6 routing

### BW_ENABLE_ADMIN
- **Description**: Enable admin panel
- **Required**: No
- **Allowed values**: `true`, `false`
- **Default**: `true`
- **Notes**: **Do not disable** - Required for administration tasks
- **Access**: `https://yourdomain.com/admin`

### BW_ENABLE_API
- **Description**: Enable API service
- **Required**: No
- **Allowed values**: `true`, `false`
- **Default**: `true`
- **Notes**: **Do not disable** - Required for client applications

### BW_ENABLE_IDENTITY
- **Description**: Enable identity service
- **Required**: No
- **Allowed values**: `true`, `false`
- **Default**: `true`
- **Notes**: **Do not disable** - Required for authentication

### BW_ENABLE_ICONS
- **Description**: Enable website icon service
- **Required**: No
- **Allowed values**: `true`, `false`
- **Default**: `true`
- **Notes**: 
  - Shows website favicons for login items
  - Disabling saves memory but removes icons
  - See `BW_ICONS_PROXY_TO_CLOUD` for alternative

### BW_ICONS_PROXY_TO_CLOUD
- **Description**: Proxy icon requests to Bitwarden cloud services
- **Required**: No
- **Allowed values**: `true`, `false`
- **Default**: `false`
- **Notes**: 
  - Reduces memory usage by offloading to cloud
  - Set `BW_ENABLE_ICONS=false` when using this option
  - Requires outbound internet access

### BW_ENABLE_NOTIFICATIONS
- **Description**: Enable push notification service
- **Required**: No
- **Allowed values**: `true`, `false`
- **Default**: `true`
- **Notes**: 
  - Required for mobile push notifications
  - Required for "Login with Device" feature
  - Required for automatic vault sync on mobile

### BW_ENABLE_EVENTS
- **Description**: Enable event logging
- **Required**: No
- **Allowed values**: `true`, `false`
- **Default**: `false`
- **Notes**: 
  - For Teams and Enterprise event monitoring
  - Creates audit logs of user actions
  - Increases database size

### BW_ENABLE_SSO
- **Description**: Enable SSO (Single Sign-On) service
- **Required**: No
- **Allowed values**: `true`, `false`
- **Default**: `false`
- **Notes**: 
  - Enterprise feature only
  - Requires valid Enterprise license

### BW_ENABLE_SCIM
- **Description**: Enable SCIM (System for Cross-domain Identity Management)
- **Required**: No
- **Allowed values**: `true`, `false`
- **Default**: `false`
- **Notes**: 
  - Enterprise feature only
  - For automated user provisioning
  - Requires valid Enterprise license

---

## Automatic Backups

Built-in backups were added in Bitwarden Lite **2026.10.1**. The container runs
a daily backup loop (supervisord) that writes a single gzipped tar archive to
`/backups`: database dump + `/etc/bitwarden` (including the `data-protection`
key ring) + manifest. **Both the database dump and the config tree are required
to restore**; a dump without the key ring cannot decrypt any account.

> **Security:** an archive contains the plaintext data-protection keys and the
> encrypted vault database. Treat it as a secret equal to the vault itself:
> keep mode `600`, store off the Docker volumes, encrypt off-site copies.
> Full procedures: [docs/backups/README.md](docs/backups/README.md).

### BW_BACKUP_PATH
- **Description**: Host directory bind-mounted to `/backups`
- **Required**: No
- **Default**: `./backups` (relative to the compose project directory)
- **Example**: `./backups`, `/mnt/backup-disk/bitwarden`
- **Notes**:
  - Must be a host path (bind mount), **not** a named volume, so archives survive `docker compose down -v`
  - Created if missing and recursively chowned to `PUID:PGID` by the root container entrypoint (custom `PUID`/`PGID` supported; default 911 only when unset). In rootless mode, pre-own it for the runtime UID/GID instead.
  - Archives are written mode `600` owned by `PUID:PGID`; keep this directory dedicated and encrypted off-site.
  - If you intentionally do not want built-in backups, set `BACKUP_DB=0`

### BACKUP_DB
- **Description**: Enable (`1`) or disable (`0`) built-in automatic backups
- **Required**: No
- **Default**: `1`
- **Notes**: With `1` and no host path mounted at `/backups`, startup warns and each backup fails (the server still runs)

### BACKUP_INTERVAL
- **Description**: Backup interval expression passed to `date -d`
- **Required**: No
- **Default**: `next day`

### BACKUP_INTERVAL_FORMAT
- **Description**: Time of day within the interval
- **Required**: No
- **Default**: `%Y-%m-%d 00:00:00`
- **Example**: `%Y-%m-%d 03:00:00` (daily at 03:00)

### BACKUP_TIMEZONE
- **Description**: Timezone used to interpret the schedule
- **Required**: No
- **Default**: `UTC`
- **Example**: `UTC`, `Europe/Paris`

### BACKUP_RETENTION_DAYS
- **Description**: Delete archives older than this many days (`0` disables the sweep)
- **Required**: No
- **Default**: `32`
- **Notes**: Old archives are deleted only after a new archive is written and verified

### BACKUP_ON_START
- **Description**: Take a backup immediately on container start when `1`
- **Required**: No
- **Default**: `0`
- **Notes**: **Not a pre-upgrade backup** — runs after the new image starts migrating the database

### BACKUP_FILE_MODE
- **Description**: Permission mode for backup archives
- **Required**: No
- **Default**: `600`
- **Notes**: Archives are owned by `PUID:PGID`. Use `640` only if an off-box copier shares the group (and set `PGID` to that shared group).

### BACKUP_INCLUDE_SETTINGS
- **Description**: Include the host settings file in each archive
- **Required**: No
- **Default**: `false`
- **Notes**:
  - Requires mounting the settings file read-only at `/settings.env` (not done by default; it holds `BW_INSTALLATION_KEY` and `BW_DB_PASSWORD`)
  - `true` increases secret exposure in every archive

### BACKUP_DB_CLIENT_ARGS
- **Description**: Extra connection options passed to every database client call (backup and restore)
- **Required**: No
- **Default**: empty
- **Example**: `--skip-ssl` for MariaDB without TLS
- **Notes**: PostgreSQL `PG*` environment variables (such as `PGSSLMODE`) set in the environment also work

### BACKUP_DB_EXTRA_ARGS
- **Description**: Extra options passed to the dump command only
- **Required**: No
- **Default**: empty
- **Notes**: Do not put connection options here (restore does not use them)

### BACKUP_MSSQL_SERVER_DIR / BACKUP_MSSQL_SHARED_DIR
- **Description**: SQL Server shared backup volume paths inside SQL Server and Lite containers
- **Required**: No (SQL Server only)
- **Default**: `/etc/bitwarden/mssql/backups` / `/mssql-backups`
- **Notes**: SQL Server backups are amd64-only and require a shared volume; SQL Server outside the compose project cannot be backed up by Lite

### BACKUP_LITE_TAG
- **Description**: Image tag recorded in backup manifests
- **Required**: No
- **Default**: set automatically by `docker-compose.yml` to `${BW_VERSION}`

---

## SMTP Configuration

Email configuration for password resets, account verification, and organization invitations.

### globalSettings__mail__replyToEmail
- **Description**: Reply-to email address for Bitwarden emails
- **Required**: Recommended
- **Example**: `no-reply@example.com`
- **Notes**: Users will see this as the sender

### globalSettings__mail__smtp__host
- **Description**: SMTP server hostname
- **Required**: For email functionality
- **Example**: `smtp.gmail.com`, `mail.example.com`

### globalSettings__mail__smtp__port
- **Description**: SMTP server port
- **Required**: For email functionality
- **Common values**: 
  - `587` - TLS (STARTTLS)
  - `465` - SSL
  - `25` - Unencrypted (not recommended)
- **Example**: `587`

### globalSettings__mail__smtp__ssl
- **Description**: Use SSL for SMTP connection
- **Required**: For email functionality
- **Allowed values**: `true`, `false`
- **Default**: `false`
- **Notes**: 
  - Set to `true` for port 465 (SSL)
  - Set to `false` for port 587 (STARTTLS/TLS)

### globalSettings__mail__smtp__username
- **Description**: SMTP authentication username
- **Required**: For email functionality (if SMTP requires auth)
- **Example**: `smtp-user@example.com`

### globalSettings__mail__smtp__password
- **Description**: SMTP authentication password
- **Required**: For email functionality (if SMTP requires auth)
- **Security**: Store securely, never commit to version control

---

## Security & Authentication

Security and authentication configuration options.

### globalSettings__disableUserRegistration
- **Description**: Disable new user registration
- **Required**: No
- **Allowed values**: `true`, `false`
- **Default**: `false`
- **Notes**: 
  - Set to `true` after creating your account to prevent unauthorized signups
  - You can still invite users via admin panel

### adminSettings__admins
- **Description**: Email addresses of admin users
- **Required**: Recommended
- **Example**: `admin@example.com,admin2@example.com`
- **Format**: Comma-separated list of email addresses
- **Notes**: These users have access to the `/admin` panel

### globalSettings__hibpApiKey
- **Description**: Have I Been Pwned API key
- **Required**: No
- **How to obtain**: Register at https://haveibeenpwned.com/API/Key
- **Example**: `xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx`
- **Notes**: 
  - Enables password breach checking
  - Free tier has rate limits
  - Paid tier for production use

### globalSettings__yubico__clientId
- **Description**: Yubico API client ID for YubiKey 2FA
- **Required**: No (only for YubiKey 2FA)
- **How to obtain**: https://upgrade.yubico.com/getapikey/
- **Example**: `12345`

### globalSettings__yubico__key
- **Description**: Yubico API secret key
- **Required**: No (only for YubiKey 2FA)
- **How to obtain**: https://upgrade.yubico.com/getapikey/
- **Security**: Keep secret

### globalSettings__identityServer__certificatePassword
- **Description**: Password used to protect `/etc/bitwarden/identity.pfx` (Identity Server token-signing certificate)
- **Required**: No
- **Default**: unset — Bitwarden Lite 2026.11.3+ generates a random password per install and stores it (mode 600) in `/etc/bitwarden/identity.pfx.password`
- **Notes**:
  - Leave unset on new installs (recommended)
  - If set, it must match the existing `identity.pfx`; changing it without re-encrypting breaks Identity/SSO signing (the rest of the server still starts and logs an error)
  - Installations **first started before 2026.11.3** with the old default password must rotate it manually — see [docs/updates.md section 10](docs/updates.md#10-identity-certificate-password-rotation)

### globalSettings__identityServer__accessTokenLifetimeSeconds
- **Description**: Override access token lifetime (seconds) for interactive clients (web, mobile, browser, desktop, CLI)
- **Required**: No
- **Default**: unset — each client's built-in value (3600 seconds / 1 hour)
- **Example**: `900` (shorter tokens reduce exposure)
- **Notes**:
  - Must be greater than `0` (invalid values prevent Identity from starting)
  - Values below `600` log a warning and cause frequent token refreshes
  - Added in Bitwarden server 2026.10.0; directory connector and API-key clients are unaffected

### globalSettings__sqlServer__migrationExecutionTimeoutSeconds
- **Description**: Maximum database migration execution timeout (seconds) for SQL Server
- **Required**: No
- **Default**: `900` (upstream default)
- **Notes**: Only relevant with `BW_DB_PROVIDER=sqlserver`

### Other server settings added in 2026.9–2026.11
These optional `GlobalSettings` keys use the `globalSettings__section__property` environment-variable convention:
- `globalSettings__organizationInviteExpirationHours` (default `120`)
- `globalSettings__organizationInviteReminderBatchSize` (default `500`; `0` disables reminders)
- `globalSettings__organizationInviteReminderIntervalHours` (default `120`)
- `globalSettings__emergencyAccessInviteExpirationHours` (default `120`)
- `globalSettings__providerInviteExpirationHours` (default `120`)
- `globalSettings__twoFactorRememberTokenLifetimeInDays` (default `30`)
- `globalSettings__enableOpenInviteLinkEmailVerification` (default `true`)
- `globalSettings__mail__supportReplyToEmail`
- `globalSettings__sso__rsa15DeprecationDate` (default displayed date `January 19, 2027`)
- `globalSettings__sso__rsa15DeprecationEmailCooldownInDays` (default `7`; `<= 0` disables emails)

---

## Advanced Configuration

Advanced settings for specific use cases.

### BW_REAL_IPS
- **Description**: Define real client IPs from proxy servers
- **Required**: No
- **Example**: `192.168.1.1,10.0.0.1`
- **Format**: Comma-separated list of IP addresses or CIDR ranges
- **Notes**: 
  - Useful when behind reverse proxy
  - Helps with accurate IP logging and rate limiting
  - Add your nginx server IP here

### BW_CSP
- **Description**: Content Security Policy header
- **Required**: No
- **Default**: Bitwarden's default CSP
- **Notes**: 
  - **Warning**: Modifying may break features
  - Only change if you understand CSP implications
  - You become responsible for maintaining this value

### Docker Compose Specific Variables

These variables are specific to this Docker Compose configuration and not part of Bitwarden Lite itself.

#### POSTGRES_VERSION
- **Description**: PostgreSQL Docker image version
- **Default**: `16.16-alpine`
- **Example**: `16.16-alpine`, `18.7-alpine` (only after a dump/restore major migration)
- **Notes**:
  - `16.16-alpine` is the latest 16.x patch and safe for existing 16.x data volumes
  - Major upgrades 16 → 17/18 require a dump/restore migration (see [docs/updates.md section 11](docs/updates.md#11-postgresql-major-upgrade-path-16-to-18))
  - Bitwarden Lite 2026.11.3 supports PostgreSQL up to 18; PostgreSQL 19 is refused by its PostgreSQL 18 backup client
  - PostgreSQL 18+ official images changed `PGDATA` to `/var/lib/postgresql/18/docker` and mount `/var/lib/postgresql`

#### MARIADB_VERSION
- **Description**: MariaDB Docker image version for the optional MariaDB service
- **Default**: `11.4.14`
- **Example**: `11.4.14`
- **Notes**:
  - MariaDB 11.4 LTS (supported until May 2029) avoids the `utf8mb4_uca1400_ai_ci` default collation introduced in MariaDB 11.5+, which can cause `Illegal mix of collations` on upgraded Bitwarden databases ([bitwarden/server#7600](https://github.com/bitwarden/server/issues/7600))
  - MariaDB 12.3 LTS exists; test a dump/restore before adopting it
  - Stock MySQL 8/9 is not supported by Lite's built-in backups (`caching_sha2_password`)
  - The service uses `MARIADB_RANDOM_ROOT_PASSWORD=true` (no static root secret)

#### ALPINE_VERSION
- **Description**: Alpine image tag used by the backup/restore helper containers
- **Default**: `3.25.1`
- **Example**: `3.25.1`, `3.24.4`
- **Notes**: Pinned to avoid floating `alpine` tags in `scripts/backup.sh` and `scripts/restore.sh`

#### BW_MEMORY_LIMIT / DB_MEMORY_LIMIT
- **Description**: Container memory limits (and swap limits) for Bitwarden Lite and the database
- **Default**: `1g` / `256m`
- **Notes**:
  - Bitwarden Lite 2026.11.x runs several .NET services in one container (~650 MiB anonymous RAM, ~870 MiB peak measured during startup/migration); `512m` causes OOM kills of the Admin service, which can look like a stuck migration
  - An explicit `BW_MEMORY_LIMIT=512m` in an older `.env` overrides the new `1g` default; raise it to at least `1g` (or `2g` for large attachments)

#### BW_TMPFS_SIZE
- **Description**: Size of the `/tmp` tmpfs mounted in the Bitwarden Lite container (`noexec,nosuid,nodev`)
- **Default**: `768m`
- **Example**: `768m`, `256m`, `1g`
- **Notes**:
  - `/tmp` is used by nginx for request-body/temp files (attachments up to ~505 MB)
  - tmpfs memory counts against `BW_MEMORY_LIMIT`; for very large attachments, raise `BW_MEMORY_LIMIT` (e.g. `2g`) or lower `BW_TMPFS_SIZE`
  - Unlike the previous template (which wrote temp files to the container filesystem), this is RAM-backed

#### RESTART_POLICY
- **Description**: Docker restart policy for all services
- **Default**: `unless-stopped`
- **Allowed values**: `no`, `always`, `on-failure`, `unless-stopped`

#### LOG_DRIVER / LOG_MAX_SIZE / LOG_MAX_FILE
- **Description**: Container log driver and rotation settings
- **Default**: `json-file` / `10m` / `5`
- **Notes**: Keep logs bounded to avoid disk exhaustion; `max-file` is quoted in Compose because Docker expects a string

#### Script-only variables (`scripts/update.sh`)
- `BW_VERIFY_SIGNATURE`: `auto` (default — verify with Cosign when installed), `true` (require Cosign and a valid signature), or `false` (disable)
- `UPDATE_HEALTH_TIMEOUT`: seconds to wait for the container healthcheck (default `180`)
- `UPDATE_MIGRATION_TIMEOUT`: seconds to wait for the Admin startup/completion marker (`Application started.`, or `Migration successful.` on versions that log it to console) after the container is recreated (default `180`)

---

## Environment Variable Priority

Variables can be set in multiple ways. Priority order (highest to lowest):

1. Command line `docker compose` arguments (`--env` flag)
2. `.env` file in the same directory as `docker-compose.yml`
3. Environment variables exported in shell
4. Default values in Bitwarden Lite

## Security Best Practices

1. **Never commit `.env` file** - Use `.env.example` as template; `chmod 600 .env`
2. **Use strong passwords** - Minimum 32 random characters (e.g. `openssl rand -hex 32`)
3. **Rotate secrets regularly** - Especially database passwords and SMTP credentials
4. **Rotate the legacy identity certificate password** - Required for installations first started before 2026.11.3 (`default_cert_password`); see [docs/updates.md](docs/updates.md#10-identity-certificate-password-rotation)
5. **Protect backups like the vault** - Built-in archives contain plaintext `data-protection` keys; keep mode `600`, encrypt off-site copies
6. **Bind to loopback** - Keep `BW_BIND_ADDRESS=127.0.0.1`; only host nginx should reach Bitwarden's HTTP port
7. **Disable registration** - Set `globalSettings__disableUserRegistration=true` after setup
8. **Use HTTPS** - Terminate TLS at host nginx and keep nginx patched (CVE-2026-123007/123633 fixed in 1.30.7/1.31.9)
9. **Verify images** - `scripts/update.sh` verifies the Cosign signature when `cosign` is installed; keep `BW_VERIFY_SIGNATURE=auto` or `true`
10. **Limit service exposure** - Only enable services you need; consider `globalSettings__identityServer__accessTokenLifetimeSeconds` to shorten token lifetime
11. **Backup secrets** - Store `.env` securely (separately from backups by default)
12. **Monitor access** - Enable event logging for audit trails

## Example Configurations

### Minimal SQLite Setup
```env
CONFIG_VERSION=2.0.0
INSTANCE_NAME=bitwarden
BW_VERSION=2026.11.3
BW_DOMAIN=vault.example.com
BW_INSTALLATION_ID=your-installation-id
BW_INSTALLATION_KEY=your-installation-key
BW_DB_PROVIDER=sqlite
BW_PORT_HTTP=8080
BW_BACKUP_PATH=./backups
```

### Production PostgreSQL Setup
```env
CONFIG_VERSION=2.0.0
INSTANCE_NAME=bitwarden-prod
BW_VERSION=2026.11.3
BW_DOMAIN=vault.example.com
BW_INSTALLATION_ID=your-installation-id
BW_INSTALLATION_KEY=your-installation-key
BW_DB_PROVIDER=postgresql
BW_DB_SERVER=postgres
BW_DB_DATABASE=bitwarden_vault
BW_DB_USERNAME=bitwarden
BW_DB_PASSWORD=super_secure_password_min_32_chars_here
BW_DB_PORT=5432
POSTGRES_VERSION=16.16-alpine
BW_BIND_ADDRESS=127.0.0.1
BW_PORT_HTTP=8080
BW_BACKUP_PATH=/srv/bitwarden-backups
BACKUP_RETENTION_DAYS=32
BW_ENABLE_EVENTS=true
globalSettings__disableUserRegistration=true
adminSettings__admins=admin@example.com
```

### High-Performance Setup with Cloud Icons
```env
CONFIG_VERSION=2.0.0
INSTANCE_NAME=bitwarden
BW_VERSION=2026.11.3
BW_DOMAIN=vault.example.com
BW_INSTALLATION_ID=your-installation-id
BW_INSTALLATION_KEY=your-installation-key
BW_DB_PROVIDER=postgresql
BW_DB_SERVER=postgres
BW_DB_DATABASE=bitwarden_vault
BW_DB_USERNAME=bitwarden
BW_DB_PASSWORD=super_secure_password_min_32_chars_here
POSTGRES_VERSION=16.16-alpine
BW_BIND_ADDRESS=127.0.0.1
BW_PORT_HTTP=8080
BW_ENABLE_ICONS=false
BW_ICONS_PROXY_TO_CLOUD=true
```

## Resources

- [Official Bitwarden Lite Documentation](https://bitwarden.com/help/install-and-deploy-lite/)
- [Bitwarden Self-Host GitHub](https://github.com/bitwarden/self-host)
- [Bitwarden Community Forum](https://community.bitwarden.com/)
