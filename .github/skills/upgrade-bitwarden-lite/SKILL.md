---
name: upgrade-bitwarden-lite
description: 'Upgrade or review an upgrade of this Bitwarden Lite Docker Compose deployment. Use when bumping BW_VERSION or ancillary service versions, reading release notes for breaking changes, checking environment variables, handling major database upgrades, auditing security fixes and hardening opportunities, documenting version-diff particularities, or validating the stack after an upgrade.'
argument-hint: '[target version or "latest"]'
---

# Upgrading Bitwarden Lite

Maintenance runbook for this repository. Follow it for every version bump so
breaking changes, environment variables, major upgrades, ancillary services
and security fixes are never missed.

## Ground rules

- **Never use `latest`** — pin exact image tags. GHCR tags for Bitwarden Lite
  are bare (`2026.11.3`); GitHub release tags are `v2026.11.3`. Do **not**
  prefix `BW_VERSION` with `v`.
- **This repo is configuration; the operator owns `.env`.** Update
  `.env.example`, `docker-compose.yml`, docs, skills and scripts. Never commit
  or stage changes unless explicitly asked, and never put secrets in files.
- **Preserve compatibility** — keep container/network/volume names, add
  defaults in `docker-compose.yml` so existing `.env` files keep working.
- **Never upgrade a database across majors by changing a tag** — dump/restore
  migration is required (PostgreSQL, MariaDB, MySQL, MSSQL).
- **Keep all generated content in English** (project rule).

## Procedure

### 1. Identify current and target versions

1. Read the pinned version from `.env.example` (`BW_VERSION`,
   `POSTGRES_VERSION`, `MARIADB_VERSION`) and diff with the operator's `.env`
   if available (do not print secrets).
2. Fetch upstream releases and inspect the notes between current and target:

   ```bash
   curl -sS 'https://api.github.com/repos/bitwarden/self-host/releases?per_page=30' \
     | python3 -c 'import json,sys
   for r in json.load(sys.stdin):
       print("===", r["tag_name"], r["published_at"])
       print(r.get("body", ""))'
   ```

3. Verify the target image tag exists (avoid the `v` prefix mismatch):

   ```bash
   python3 - <<'EOF'
   import json, urllib.request
   tok = json.load(urllib.request.urlopen(
       "https://ghcr.io/token?scope=repository:bitwarden/lite:pull&service=ghcr.io"))["token"]
   req = urllib.request.Request(
       "https://ghcr.io/v2/bitwarden/lite/tags/list?n=2000",
       headers={"Authorization": "Bearer " + tok})
   tags = json.load(urllib.request.urlopen(req))["tags"]
   print("v-prefixed:", [t for t in tags if t.startswith("v")])
   print("latest versions:", sorted(t for t in tags if t[:4].isdigit())[-15:])
   EOF

   docker manifest inspect ghcr.io/bitwarden/lite:<version>
   ```

### 2. Diff upstream changes between the two versions

Clone/fetch `bitwarden/self-host` into a temporary directory and inspect the
actual diff (not just release-note titles):

```bash
git clone --quiet https://github.com/bitwarden/self-host.git /tmp/bitwarden-self-host
cd /tmp/bitwarden-self-host
git log --oneline --decorate v<OLD>..v<NEW>
git diff v<OLD>..v<NEW> -- bitwarden-lite/ README.md version.json
```

Check specifically:

- Dockerfile base OS/runtime/packages (Alpine, .NET, nginx, DB clients);
- `bitwarden-lite/settings.env` (new/removed/renamed environment variables);
- `bitwarden-lite/docker-compose.yml` (volumes, tmpfs, hardening, env);
- `bitwarden-lite/entrypoint.sh`, `identity-certificate.sh`, `hbs/*`,
  `backup/*`, `supervisord/*` for runtime/behaviour/security changes;
- `bitwarden/server` releases in the same window (new `GlobalSettings` keys
  become `globalSettings__section__property` env vars; look for breaking
  changes, removed endpoints, auth/crypto/SSO changes);
- web/key-connector version pins listed in the self-host release notes.

### 3. Environment variables

1. Extract keys from upstream `bitwarden-lite/settings.env`, Dockerfile `ENV`
   and the server `GlobalSettings.cs` diff; compare with `.env.example` and
   `ENVIRONMENT_VARIABLES.md`.
2. Add new variables with comments and sensible defaults; flag secrets and
   security implications. Document removed/renamed variables and their
   migration impact.
3. Verify lockstep — every `${VAR}` interpolated in `docker-compose.yml` must
   be documented in `.env.example`:

   ```bash
   comm -23 \
     <(grep -oP '(?<!\$)\$\{\K[A-Z][A-Z0-9_]*' docker-compose.yml | LC_ALL=C sort -u) \
     <(grep -oE '^#? *[A-Z][A-Z0-9_]*=' .env.example | sed -E 's/^#? *//; s/=$//' | LC_ALL=C sort -u)
   ```

   The command must print nothing.

### 4. Major versions and ancillary services

For every image and host service, decide: safe minor/patch bump, major
migration required, or not supported yet.

- **Bitwarden Lite**: pin the new tag; check base image/exposed ports/volumes
  and whether new volumes (e.g. `/backups`) are required.
- **PostgreSQL**: check max version supported by Lite (2026.11.3 ships the PG18
  client and refuses servers > 18; PostgreSQL 19 is not supported). Keep the
  current major configured for existing volumes, pin the latest matching minor
  (e.g. `16.16-alpine`), and document the dump/restore path for major bumps.
  PostgreSQL 18+ official images changed `PGDATA` to
  `/var/lib/postgresql/18/docker` and mount `/var/lib/postgresql`.
- **MariaDB/MySQL**: check EOL (MySQL 8.0 EOL April 2026) and Lite backup
  compatibility (built-in backups use `mariadb-dump`, incompatible with MySQL
  8/9 `caching_sha2_password`). MariaDB 11.5+/12.x changed the default
  collation (`utf8mb4_uca1400_ai_ci`) causing `Illegal mix of collations` on
  upgraded databases (bitwarden/server#7600); favour MariaDB 11.4 LTS unless
  you test the migration.
- **MSSQL**: upstream switched Lite's example to `ghcr.io/bitwarden/mssql`
  with `SA_PASSWORD` (not `MSSQL_SA_PASSWORD`), `LOCAL_UID`/`LOCAL_GID`
  matching Lite `PUID`/`PGID`, `BACKUP_DB=0` on the DB container, and a shared
  volume (`/etc/bitwarden/mssql/backups` ↔ `/mssql-backups`); check open
  upstream issues before adopting.
- **Host nginx**: check version against CVE-2026-123007 / CVE-2026-123633
  (HTTP/2 RCE; fixed in 1.30.7 stable / 1.31.9 mainline). Debian backports may
  carry the fix; if unpatched, disable HTTP/2 until updated.
- **Container memory**: check the combined Lite container's peak RSS after
  .NET/image updates. 2026.11.x uses ~650 MiB anonymous RAM (~870 MiB peak
  during migrations); a 512m limit OOM-kills the Admin process and looks like
  a stuck migration. Keep `BW_MEMORY_LIMIT` ≥ 1g and check
  `docker inspect ... --format '{{.State.OOMKilled}}'`.
- **Helper images** (`alpine` in scripts): pin exact tags, never floating
  `alpine`.

### 5. Security review and hardening

1. List every security fix in the release window and the required operator
   action. In 2026.8.1 → 2026.11.3 notably:
   - **SHOT-359 / 2026.11.3**: Lite identity certificate password is now
     random per install. Installs first started before 2026.11.3 that used the
     legacy public `default_cert_password` **must** rotate — the pre-upgrade
     container logs a warning; procedure is in `docs/updates.md` section 10.
   - **SHOT-272**: `/attachments/` is restricted to `/attachments/send/`
     (vault attachments use the API); custom Send paths/nginx configs must
     match.
   - **Server 2026.10.0–2026.11.2**: collection permission checks, SSO exception
     disclosure fix, account recovery/collection security, SAML OAEP-only
     encryption (RSA 1.5 deprecated; default displayed date 2027-01-19).
   - **nginx CVE-2026-123007 / CVE-2026-123633** (standard self-host image
     rebuilt; Lite 2026.11.3 ships Alpine nginx 1.30.9).
2. Look for improvements in this repo:
   - bind published ports to `127.0.0.1` (`BW_BIND_ADDRESS`), never `0.0.0.0`
     by default;
   - container hardening: `no-new-privileges`, tmpfs `/tmp` with
     `noexec,nosuid,nodev`, bounded log rotation, document optional
     rootless + read-only profile;
   - image signature verification with Cosign (releases ≥ 2026.4.1 identity:
     `https://github.com/bitwarden/deploy/.github/workflows/release-self-host.yml@.*`;
     before 2026.4.1: `.../bitwarden/self-host/.github/workflows/release.yml@.*`);
   - no secrets in argv/environment of shell scripts — use mode-600 credential
     files mounted read-only (`PGPASSFILE`, `--defaults-extra-file`), never
     export all of `.env`;
   - backups: host bind mount, mode 600, warn that archives contain plaintext
     data-protection keys and need encryption off-site;
   - disable user registration after setup, shorten token lifetime if helpful,
     keep host nginx patched and TLS-only.

### 6. Apply the update

Update together:

- `.env.example` — bump `CONFIG_VERSION`, `BW_VERSION`, pinned service images,
  add/remove variables with comments;
- `docker-compose.yml` — image tags, env mappings, volumes, hardening;
- `ENVIRONMENT_VARIABLES.md`, `README.md`, `docs/updates.md` (add a concrete
  version-diff section: release timeline, breaking/behavioural changes, env
  vars, ancillary services, security fixes), `docs/backups/README.md`;
- `scripts/update.sh`, `scripts/backup.sh`, `scripts/restore.sh` if needed;
- `CHANGELOG.md` — date, old → new versions, links to release notes,
  Added/Changed/Removed/Security/Upgrade-notes sections.

### 7. Validate (static + deployment)

From the repository (never run the production stack from the dev host):

```bash
# Compose interpolation + schema (use a temp .env copied from .env.example)
tmp=$(mktemp -d); cp docker-compose.yml "$tmp/"; cp .env.example "$tmp/.env"
(cd "$tmp" && docker compose config --quiet) && echo "compose OK"; rm -rf "$tmp"

# Shell syntax + shellcheck
bash -n scripts/*.sh
docker run --rm -v "$PWD/scripts:/mnt:ro" koalaman/shellcheck:stable /mnt/backup.sh /mnt/restore.sh /mnt/update.sh

# Lockstep check (must print nothing)
comm -23 \
  <(grep -oP '(?<!\$)\$\{\K[A-Z][A-Z0-9_]*' docker-compose.yml | LC_ALL=C sort -u) \
  <(grep -oE '^#? *[A-Z][A-Z0-9_]*=' .env.example | sed -E 's/^#? *//; s/=$//' | LC_ALL=C sort -u)

# Image tag and signature
docker manifest inspect ghcr.io/bitwarden/lite:<version>
cosign verify ghcr.io/bitwarden/lite:<version> \
  --certificate-identity-regexp='https://github\.com/(bitwarden/deploy/\.github/workflows/release-self-host\.yml|bitwarden/self-host/\.github/workflows/release\.yml)@.*' \
  --certificate-oidc-issuer='https://token.actions.githubusercontent.com'

# No stale old-version references
grep -rn "v<OLD>\|<OLD>" README.md ENVIRONMENT_VARIABLES.md docs/ .env.example docker-compose.yml scripts/
```

On the deployment host (document for the operator):

1. Edit `.env` (`BW_VERSION=<new>`); take a backup with the **old** image
   running (`/backup-db.sh` on 2026.10.1+, or `./scripts/backup.sh`).
2. `./scripts/update.sh` → confirm health, migration completion
   (`Application started.` in `admin.log`; `Migration successful.` may be
   filtered from console), running image tag, `OOMKilled=false`, no legacy
   identity-password warning, no `/backups` warning.
3. Test login, decrypt a vault item, mobile sync; check backups exist in
   `/backups` and `backup.log` has no errors.
4. For installs first started before 2026.11.3: rotate `identity.pfx`
   password (`docs/updates.md` section 10) and verify the check returns
   `Install-specific password.`.
5. If ancillary services changed, apply their documented migration separately
   (never bump a database major without dump/restore).

### 8. Rollback

Set `BW_VERSION` back to the previous tag, restore **both** the database dump
and `/etc/bitwarden` (data-protection key ring) from the pre-upgrade backup,
then `docker compose up -d --force-recreate bitwarden`. A newer database
schema is not readable by an older application.
