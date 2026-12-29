# Bitwarden Lite Docker Compose

A streamlined Docker Compose configuration for self-hosting [Bitwarden Lite](https://bitwarden.com/help/install-and-deploy-lite/), optimized for personal use and home-labs.

## Overview

Bitwarden Lite is a single-container deployment of Bitwarden designed for:
- Personal use and home-lab environments
- Simplified configuration with reduced resource usage
- Support for multiple databases (SQLite, PostgreSQL, MySQL/MariaDB, MSSQL)
- ARM architecture compatibility (Raspberry Pi, NAS servers)

This Docker Compose configuration is designed to run on **Debian 12** with **nginx as a reverse proxy**.

## Features

- ✅ Single Docker Compose configuration
- ✅ Instance naming for collision avoidance (multi-instance support)
- ✅ Environment-based configuration (.env file)
- ✅ Support for multiple database backends
- ✅ Designed for nginx reverse proxy
- ✅ Built-in automatic backups (Bitwarden Lite 2026.10.1+)
- ✅ Security hardening (loopback port binding, `no-new-privileges`, tmpfs, bounded logs, Cosign verification in the update script)
- ✅ Resource limits and health checks
- ✅ Easy backup and maintenance

## Prerequisites

### System Requirements
- **OS**: Debian 12 (or compatible Linux distribution)
- **RAM**: At least 1 GB for the Bitwarden container (2 GB recommended with large attachments or PostgreSQL on the same host); 512 MB causes OOM kills in 2026.11.x
- **Storage**: Minimum 1 GB
- **Docker Engine**: Version 26+
- **nginx**: Installed and configured on the host, **patched** for HTTP/2 CVE-2026-123007 / CVE-2026-123633 (fixed in nginx ≥ 1.30.7 stable or ≥ 1.31.9 mainline; check `nginx -v` and Debian security updates)

### Installation IDs
Before deployment, obtain your Bitwarden Installation ID and Key:
1. Visit https://bitwarden.com/host/
2. Enter your email address
3. Save the **Installation ID** and **Installation Key**

## Quick Start

### 1. Clone or Download

```bash
cd /opt
git clone <repository-url> bitwarden-lite
cd bitwarden-lite
```

### 2. Configure Environment Variables

Copy the example environment file and edit it:

```bash
cp .env.example .env
nano .env
```

**Required variables:**
- `INSTANCE_NAME`: Unique name for this instance (e.g., `bitwarden`)
- `BW_DOMAIN`: Your domain (e.g., `vault.example.com`)
- `BW_INSTALLATION_ID`: From https://bitwarden.com/host/
- `BW_INSTALLATION_KEY`: From https://bitwarden.com/host/
- Database credentials (see [ENVIRONMENT_VARIABLES.md](ENVIRONMENT_VARIABLES.md))

### 3. Choose Your Database

This configuration defaults to **PostgreSQL** (recommended for production; the `postgres` service is included and started by `docker compose up`). For SQLite or MariaDB, see the database configuration section below and adjust `docker-compose.yml` accordingly.

### 4. Start the Stack

```bash
docker compose up -d
```

### 5. Configure nginx Reverse Proxy

Add this configuration to your nginx site:

```nginx
server {
    listen 80;
    server_name vault.example.com;

    # Redirect HTTP to HTTPS
    return 301 https://$server_name$request_uri;
}

server {
    # HTTP/2 is enabled by the `http2` parameter below. Ensure nginx is patched
    # for CVE-2026-123007 / CVE-2026-123633 (>= 1.30.7 or >= 1.31.9), or remove
    # `http2` until it is.
    listen 443 ssl http2;
    server_name vault.example.com;

    server_tokens off;

    # SSL certificates (managed by certbot or manual)
    ssl_certificate /etc/letsencrypt/live/vault.example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/vault.example.com/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;

    # Security headers (SAMEORIGIN is required by WebAuthn/SSO connector iframes)
    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
    add_header X-Frame-Options SAMEORIGIN;
    add_header X-Content-Type-Options nosniff;
    add_header Referrer-Policy same-origin;

    # Proxy settings
    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        
        # WebSocket support
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
    }

    # Client max body size (for attachments; Lite accepts up to 505M internally)
    client_max_body_size 505M;
}
```

> The container port is bound to `127.0.0.1` by default (`BW_BIND_ADDRESS`), so
> the `proxy_pass http://127.0.0.1:8080` above works for a host nginx. If nginx
> runs in another container or on another host, set `BW_BIND_ADDRESS=0.0.0.0`
> and protect the port with a firewall/TLS.

Reload nginx:
```bash
sudo nginx -t
sudo systemctl reload nginx
```

### 6. Access Your Vault

Navigate to `https://vault.example.com` and create your account.

## Database Configuration

### PostgreSQL (Default, Recommended for Production)
```env
BW_DB_PROVIDER=postgresql
BW_DB_SERVER=postgres
BW_DB_DATABASE=bitwarden_vault
BW_DB_USERNAME=bitwarden
BW_DB_PASSWORD=your_strong_random_password_here
BW_DB_PORT=5432
POSTGRES_VERSION=16.16-alpine
```

The `postgres` service is included and enabled by default. `BW_DB_PASSWORD`
is mapped to `POSTGRES_PASSWORD`; there is no separate duplicate variable.
`16.16-alpine` is the latest 16.x patch and safe for existing 16.x volumes.
Bitwarden Lite 2026.11.3 supports PostgreSQL up to 18 (not 19); a 16 → 17/18
major upgrade requires a dump/restore migration — see
[docs/updates.md](docs/updates.md#11-postgresql-major-upgrade-path-16-to-18).

### SQLite (Alternative)
Simple, file-based database. No additional database configuration needed.

**Pros**: Easy setup, no separate database service
**Cons**: Not ideal for high-concurrency scenarios

Set `BW_DB_PROVIDER=sqlite`. The `postgres` service in `docker-compose.yml` is
still defined (and `bitwarden` depends on it); remove it via a local override
if you do not want an unused database container.

### MariaDB (Optional)
```env
BW_DB_PROVIDER=mysql
BW_DB_SERVER=mariadb
BW_DB_DATABASE=bitwarden_vault
BW_DB_USERNAME=bitwarden
BW_DB_PASSWORD=your_strong_random_password_here
BW_DB_PORT=3306
MARIADB_VERSION=11.4.14
```

Uncomment the `mariadb` service in `docker-compose.yml` and point the
`bitwarden` service's `depends_on` entry at `mariadb` (or remove the unused
`postgres` service). MariaDB 11.4 LTS is
used instead of stock MySQL 8/9 because Bitwarden Lite's built-in backups use
`mariadb-dump`, which cannot authenticate to MySQL's `caching_sha2_password`.
MariaDB 11.5+/12.x changed the default collation and can break upgraded
databases ([bitwarden/server#7600](https://github.com/bitwarden/server/issues/7600));
test any major bump with a dump/restore.

## Maintenance

### View Logs
```bash
docker compose logs -f
```

### Restart Services
```bash
docker compose restart
```

### Stop Services
```bash
docker compose down
```

### Update Bitwarden

Use the update script, which backs up, optionally verifies the Cosign
signature, pulls, recreates the container, **verifies that database migrations
completed**, and checks for the legacy identity-password / backup warnings:

```bash
./scripts/update.sh              # backup + verify + update + checks
./scripts/update.sh --no-backup  # skip the pre-update backup
```

For the 2026.8.1 → 2026.11.3 upgrade, set `BW_VERSION=2026.11.3` (no `v`
prefix). Database migrations run automatically when the Admin service starts
(`BW_ENABLE_ADMIN=true` — always keep it enabled). For details on how updates
and migrations work, version-diff notes, required post-upgrade actions
(identity certificate password rotation), rollback, and common log messages,
see [docs/updates.md](docs/updates.md) and the
`upgrade-bitwarden-lite` skill.

### Backup

Bitwarden Lite **2026.10.1+** has built-in daily backups. They archive the
database dump and `/etc/bitwarden` (including the `data-protection` key ring)
to `/backups`, mapped to `${BW_BACKUP_PATH:-./backups}`:

```bash
# Manual backup now (run with the old image before an upgrade)
docker compose exec --user bitwarden bitwarden /backup-db.sh

# Check backup activity
docker compose exec bitwarden tail -50 /var/log/bitwarden/backup.log
docker compose exec bitwarden supervisorctl status backup

# Restore (stop Bitwarden first; replaces database and config)
docker compose stop bitwarden
docker compose run --rm --no-deps --entrypoint /restore-db.sh bitwarden \
  /backups/bitwarden-lite_<timestamp>.tar.gz --clean --yes
docker compose up -d
```

> **Security:** backup archives contain the plaintext data-protection keys and
> the encrypted vault database. Keep them mode `600`, store them off the
> Docker volumes, and encrypt off-site copies. Archives and `BW_BACKUP_PATH`
> are owned by `PUID:PGID` (any custom numeric UID/GID from `.env` is honored;
> 911 is only the unset default). On installs first started before
> 2026.11.3, rotate the legacy `identity.pfx` password after upgrading (see
> [docs/updates.md](docs/updates.md#10-identity-certificate-password-rotation)).

`scripts/backup.sh` and `scripts/restore.sh` remain available for the legacy
volume-archive + SQL-dump workflow. Full procedures, off-site sync options
(rsync/rclone/restic), verification and security notes are in
[docs/backups/README.md](docs/backups/README.md).

## Troubleshooting

### Container won't start
```bash
# Check logs
docker compose logs bitwarden

# Check if port is already in use
sudo netstat -tlnp | grep 8080

# Verify environment variables
docker compose config
```

### Can't access through nginx
1. Verify nginx configuration: `sudo nginx -t`
2. Check if Bitwarden is responding: `curl http://localhost:8080`
3. Review nginx error logs: `sudo tail -f /var/log/nginx/error.log`

### High memory usage
Bitwarden Lite 2026.11.x uses ~650 MiB anonymous RAM and peaks around 870 MiB
during startup/migration, so the default is now `1g`. If the container was
OOM-killed (`docker inspect <container> --format '{{.State.OOMKilled}}'`) or
you use large attachments, raise `BW_MEMORY_LIMIT` (and `DB_MEMORY_LIMIT` for
the database) in `.env`:
```env
BW_MEMORY_LIMIT=2g
```

### Database connection errors
1. Verify database credentials in `.env`
2. Check if database container is running: `docker compose ps`
3. Test database connectivity from Bitwarden container

## Security Considerations

1. **Always use HTTPS** - Configure SSL/TLS on nginx and keep nginx patched (CVE-2026-123007/123633)
2. **Strong passwords** - Use minimum 32 random characters (e.g. `openssl rand -hex 32`); protect `.env` with `chmod 600`
3. **Regular updates** - Keep Bitwarden, Docker and ancillary images updated; follow the `upgrade-bitwarden-lite` skill and verify image signatures with Cosign
4. **Firewall rules** - Only expose nginx ports (80/443) to the internet; keep `BW_BIND_ADDRESS=127.0.0.1`
5. **Identity certificate password** - Installations first started before 2026.11.3 must rotate the legacy `default_cert_password` (see [docs/updates.md](docs/updates.md))
6. **Backup encryption** - Built-in backup archives contain plaintext data-protection keys; keep mode `600`, store off-volume, encrypt off-site copies
7. **Disable registration** - Set `globalSettings__disableUserRegistration=true` after creating your account
8. **Two-factor authentication** - Enable 2FA for all accounts
9. **Least privilege** - Container hardening (`no-new-privileges`, `tmpfs`) is enabled by default; see `docs/updates.md` for the optional rootless + read-only profile

## Advanced Configuration

For detailed information about all available environment variables, see [ENVIRONMENT_VARIABLES.md](ENVIRONMENT_VARIABLES.md).

### Optional Services

Enable/disable services in `.env`:
- `BW_ENABLE_ADMIN=true` - Admin panel (required)
- `BW_ENABLE_ICONS=true` - Website icons
- `BW_ENABLE_NOTIFICATIONS=true` - Push notifications
- `BW_ENABLE_SSO=false` - Enterprise SSO
- `BW_ENABLE_SCIM=false` - Enterprise SCIM

### SMTP Configuration

Configure email in `.env` for:
- Password reset emails
- Verification emails
- Organization invitations

### Multiple Instances

To run multiple instances, use different `INSTANCE_NAME` values:
```bash
# Instance 1
INSTANCE_NAME=bitwarden-prod
BW_PORT_HTTP=8080

# Instance 2
INSTANCE_NAME=bitwarden-test
BW_PORT_HTTP=8081
```

## Resources

- [Official Bitwarden Lite Documentation](https://bitwarden.com/help/install-and-deploy-lite/)
- [Bitwarden Community](https://community.bitwarden.com/)
- [Docker Compose Documentation](https://docs.docker.com/compose/)
- [Bitwarden Self-Host GitHub](https://github.com/bitwarden/self-host)
- [Bitwarden Self-Host Releases](https://github.com/bitwarden/self-host/releases)
- [Bitwarden Lite Container Versions](https://github.com/bitwarden/self-host/pkgs/container/lite/versions?filters%5Bversion_type%5D=tagged&page=1)
- [Updates, version diff notes and migrations](docs/updates.md)
- [Backup and restore procedures](docs/backups/README.md)

## License

This Docker Compose configuration is provided as-is for self-hosting Bitwarden Lite. 
Bitwarden is licensed under the [Bitwarden License](https://github.com/bitwarden/server/blob/master/LICENSE.txt).

## Contributing

Contributions are welcome! Please:
1. Write all code, comments, and documentation in English
2. Follow the Docker Compose best practices outlined in [.github/copilot-instructions.md](.github/copilot-instructions.md)
3. Test your changes with different database configurations
4. Update documentation accordingly
