#!/usr/bin/env bash
# ============================================
# Bitwarden Lite - Update Script
# ============================================
# Safely updates the Bitwarden Lite container to the version
# pinned in BW_VERSION and verifies that database migrations
# completed successfully.
#
# Bitwarden Lite runs database migrations automatically when the
# Admin service starts (DatabaseMigrationHostedService). There is
# no separate "setup" step and no need for the official run.sh /
# bitwarden.sh scripts (those target the standard MSSQL deployment).
# This script waits for that automatic migration and fails loudly
# if it did not complete.
#
# Usage:
#   ./update.sh               # backup + verify + pull + recreate + checks
#   ./update.sh --no-backup   # skip the pre-update backup
#
# Optional settings (in .env or shell):
#   BW_VERIFY_SIGNATURE=auto  # auto (default: verify if cosign is installed),
#                             # true (require cosign + valid signature), or false
#   UPDATE_HEALTH_TIMEOUT=180
#   UPDATE_MIGRATION_TIMEOUT=180
#
# Updates are intentionally manual: pin BW_VERSION (GHCR tags have no 'v'
# prefix), review the release notes with the upgrade-bitwarden-lite skill,
# then run this script.

set -euo pipefail

# ============================================
# Configuration
# ============================================
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
ENV_FILE="${PROJECT_DIR}/.env"

NO_BACKUP=false
if [[ "${1:-}" == "--no-backup" ]]; then
    NO_BACKUP=true
fi

# Load only the non-secret settings this script needs from .env.
# Secrets must not be exported into the process environment (shell-secrets).
INSTANCE_NAME=""
BW_VERSION=""
BW_ENABLE_ADMIN="true"
BW_DB_PROVIDER=""
BW_DB_USERNAME=""
BW_DB_DATABASE=""
BW_PORT_HTTP="8080"
BW_BACKUP_PATH="./backups"
UPDATE_HEALTH_TIMEOUT="180"
UPDATE_MIGRATION_TIMEOUT="180"
BW_VERIFY_SIGNATURE="auto"

if [[ -f "$ENV_FILE" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
        # Skip empty lines and comments
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
        # Parse key=value
        if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
            key="${BASH_REMATCH[1]}"
            value="${BASH_REMATCH[2]}"
            if [[ ${#value} -ge 2 ]]; then
                if [[ "${value:0:1}" == '"' && "${value: -1}" == '"' ]]; then
                    value="${value:1:${#value}-2}"
                elif [[ "${value:0:1}" == "'" && "${value: -1}" == "'" ]]; then
                    value="${value:1:${#value}-2}"
                fi
            fi
            case "$key" in
                INSTANCE_NAME) INSTANCE_NAME="$value" ;;
                BW_VERSION) BW_VERSION="$value" ;;
                BW_ENABLE_ADMIN) BW_ENABLE_ADMIN="$value" ;;
                BW_DB_PROVIDER) BW_DB_PROVIDER="$value" ;;
                BW_DB_USERNAME) BW_DB_USERNAME="$value" ;;
                BW_DB_DATABASE) BW_DB_DATABASE="$value" ;;
                BW_PORT_HTTP) BW_PORT_HTTP="$value" ;;
                BW_BACKUP_PATH) BW_BACKUP_PATH="$value" ;;
                UPDATE_HEALTH_TIMEOUT) UPDATE_HEALTH_TIMEOUT="$value" ;;
                UPDATE_MIGRATION_TIMEOUT) UPDATE_MIGRATION_TIMEOUT="$value" ;;
                BW_VERIFY_SIGNATURE) BW_VERIFY_SIGNATURE="$value" ;;
            esac
        fi
    done < "$ENV_FILE"
else
    echo "ERROR: .env file not found at $ENV_FILE"
    exit 1
fi

# Derived values (match docker-compose.yml conventions)
CONTAINER_NAME="${INSTANCE_NAME}-bitwarden-prod"
LOGS_VOLUME="${INSTANCE_NAME}-bitwarden-logs"
HEALTH_TIMEOUT="${UPDATE_HEALTH_TIMEOUT:-180}"       # seconds
MIGRATION_TIMEOUT="${UPDATE_MIGRATION_TIMEOUT:-180}" # seconds
POLL_INTERVAL=5
TARGET_IMAGE="ghcr.io/bitwarden/lite:${BW_VERSION}"

echo "============================================"
echo "Bitwarden Lite Update"
echo "============================================"
echo "Instance:     ${INSTANCE_NAME:-<unset>}"
echo "DB Provider:  ${BW_DB_PROVIDER:-<unset>}"
echo "Target image: ${TARGET_IMAGE}"
echo "Backup:       $([ "$NO_BACKUP" = true ] && echo 'skipped (--no-backup)' || echo 'yes')"
echo "Signature:    ${BW_VERIFY_SIGNATURE}"
echo "============================================"

# ============================================
# Pre-flight checks
# ============================================
if [[ -z "${BW_VERSION:-}" || "$BW_VERSION" == "latest" ]]; then
    echo "ERROR: BW_VERSION must be pinned to a specific image tag (e.g. 2026.11.3)."
    echo "       'latest' and empty values are not allowed."
    exit 1
fi

if [[ "$BW_VERSION" == v* ]]; then
    echo "ERROR: BW_VERSION='${BW_VERSION}' starts with 'v'."
    echo "       GHCR image tags have no 'v' prefix; use e.g. 2026.11.3"
    echo "       (GitHub release tags are v2026.11.3)."
    exit 1
fi

if [[ "${BW_ENABLE_ADMIN:-true}" == "false" ]]; then
    echo "ERROR: BW_ENABLE_ADMIN=false. The Admin service is required to run"
    echo "       database migrations. Re-enable it, then re-run this script."
    exit 1
fi

verify_image_signature() {
    local image="$1"
    case "$BW_VERIFY_SIGNATURE" in
        false|0|no)
            echo "       -> Image signature verification disabled."
            return 0
            ;;
        true|1|yes)
            if ! command -v cosign >/dev/null 2>&1; then
                echo "ERROR: BW_VERIFY_SIGNATURE=${BW_VERIFY_SIGNATURE} requires cosign in PATH."
                exit 1
            fi
            ;;
        auto)
            if ! command -v cosign >/dev/null 2>&1; then
                echo "WARNING: cosign not installed; skipping image signature verification."
                echo "         Install cosign or set BW_VERIFY_SIGNATURE=true to enforce."
                return 0
            fi
            ;;
        *)
            echo "ERROR: invalid BW_VERIFY_SIGNATURE='${BW_VERIFY_SIGNATURE}' (use auto, true, or false)."
            exit 1
            ;;
    esac
    echo "       Verifying Cosign signature for ${image}..."
    # Releases before 2026.4.1 were signed by self-host/release.yml; newer
    # releases by deploy/release-self-host.yml.
    cosign verify "$image" \
        --certificate-identity-regexp='https://github\.com/(bitwarden/deploy/\.github/workflows/release-self-host\.yml|bitwarden/self-host/\.github/workflows/release\.yml)@.*' \
        --certificate-oidc-issuer='https://token.actions.githubusercontent.com' >/dev/null
    echo "       -> Image signature verified."
}

# ============================================
# 1. Backup
# ============================================
if [ "$NO_BACKUP" = true ]; then
    echo "[1/7] Skipping backup (--no-backup)."
else
    echo "[1/7] Backing up before update..."
    bash "${SCRIPT_DIR}/backup.sh"
fi

# ============================================
# 2. Verify signature and pull the new image
# ============================================
echo "[2/7] Verifying and pulling new image..."
cd "$PROJECT_DIR"
verify_image_signature "$TARGET_IMAGE"
if ! docker manifest inspect "$TARGET_IMAGE" >/dev/null 2>&1; then
    echo "ERROR: image ${TARGET_IMAGE} was not found in the registry."
    echo "       Check BW_VERSION (and read docs/updates.md)."
    exit 1
fi
docker compose pull bitwarden

compose_project_name() {
    local name=""
    name="$(docker compose config --format json 2>/dev/null |
        sed -n 's/^[[:space:]]*"name":[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
    if [[ -z "$name" ]]; then
        name="$(docker compose config 2>/dev/null |
            sed -n 's/^name:[[:space:]]*//p' | head -n 1 | tr -d "\"'")"
    fi
    printf '%s\n' "$name"
}

warn_unmanaged_logs_volume() {
    docker volume inspect "$LOGS_VOLUME" >/dev/null 2>&1 || return 0
    local expected_project actual_project actual_volume
    expected_project="$(compose_project_name)"
    actual_project="$(docker volume inspect \
        --format '{{index .Labels "com.docker.compose.project"}}' \
        "$LOGS_VOLUME" 2>/dev/null || true)"
    actual_volume="$(docker volume inspect \
        --format '{{index .Labels "com.docker.compose.volume"}}' \
        "$LOGS_VOLUME" 2>/dev/null || true)"
    if [[ -z "$actual_project" || -z "$actual_volume" ]]; then
        echo "WARNING: volume ${LOGS_VOLUME} exists but was not created by Docker Compose."
    elif [[ -n "$expected_project" && "$actual_project" != "$expected_project" ]]; then
        echo "WARNING: volume ${LOGS_VOLUME} belongs to Compose project '${actual_project}',"
        echo "         but this invocation uses project '${expected_project}' (Compose will warn)."
    elif [[ "$actual_volume" != "bitwarden-logs" ]]; then
        echo "WARNING: volume ${LOGS_VOLUME} has Compose volume label '${actual_volume}', expected 'bitwarden-logs'."
    else
        return 0
    fi
    echo "         After this update, recreate this logs-only volume to silence it"
    echo "         (admin logs will be lost; do NOT use 'docker compose down -v'):"
    echo "           docker compose rm -sf bitwarden"
    echo "           docker volume rm ${LOGS_VOLUME}"
    echo "           docker compose up -d bitwarden"
}

capture_admin_log_size() {
    local raw=""
    # Do not let `docker run -v` create the volume: it would exist without
    # Compose labels, making every later `docker compose up` warn. On a first
    # update there is no previous admin.log to skip.
    if ! docker volume inspect "$LOGS_VOLUME" >/dev/null 2>&1; then
        printf '0\n'
        return 0
    fi
    # Read the persisted logs volume from a throwaway container (the main
    # container is stopped at this point). No network or writable rootfs needed.
    # Volume name must match docker-compose.yml (volumes.bitwarden-logs.name).
    raw="$(docker run --rm --read-only --network none \
        --entrypoint sh \
        -v "${LOGS_VOLUME}:/logs:ro" \
        "$TARGET_IMAGE" -c '
            if [ -f /logs/admin.log ]; then
                wc -c < /logs/admin.log
            else
                echo 0
            fi
        ' 2>/dev/null | tail -n 1)"
    raw="${raw//[[:space:]]/}"
    if [[ ! "$raw" =~ ^[0-9]+$ ]]; then
        echo "ERROR: could not read admin.log size from volume ${LOGS_VOLUME}." >&2
        return 1
    fi
    printf '%s\n' "$raw"
}

read_new_admin_log() {
    docker compose exec -T bitwarden sh -c '
        file=/var/log/bitwarden/admin.log
        [ -f "$file" ] || exit 0
        size=$(wc -c < "$file")
        offset="$1"
        if [ "$size" -lt "$offset" ]; then offset=0; fi
        tail -c +$((offset + 1)) "$file"
    ' sh "${PRE_ADMIN_LOG_SIZE}"
}

# ============================================
# 3. Recreate the container
# ============================================
# /var/log/bitwarden is persisted in a named volume, so admin.log may still
# contain startup/migration markers from earlier deployments. Stop the old
# container FIRST so it cannot append another line between the offset capture
# and re-creation; only entries appended after that point are inspected during
# migration verification.
warn_unmanaged_logs_volume
echo "[3/7] Stopping old Bitwarden container..."
docker compose stop bitwarden
if ! PRE_ADMIN_LOG_SIZE="$(capture_admin_log_size)"; then
    echo "Restarting previous Bitwarden container..."
    docker compose start bitwarden || true
    exit 1
fi
echo "[3/7] Recreating Bitwarden container (ignoring ${PRE_ADMIN_LOG_SIZE} bytes of previous admin.log)..."
docker compose up -d --force-recreate bitwarden

# ============================================
# 4. Wait for the container to become healthy
# ============================================
echo "[4/7] Waiting for container health..."
HEALTHY=false
for _ in $(seq 1 $((HEALTH_TIMEOUT / POLL_INTERVAL))); do
    STATUS="$(docker inspect --format='{{.State.Health.Status}}' "$CONTAINER_NAME" 2>/dev/null || echo 'starting')"
    if [ "$STATUS" = "healthy" ]; then
        HEALTHY=true
        break
    fi
    sleep "$POLL_INTERVAL"
done
if [ "$HEALTHY" != true ]; then
    echo "ERROR: container did not become healthy within ${HEALTH_TIMEOUT}s."
    docker compose logs --tail=50 bitwarden
    exit 1
fi
echo "       -> Container is healthy."

CONTAINER_STARTED_AT="$(docker inspect --format='{{.State.StartedAt}}' "$CONTAINER_NAME" 2>/dev/null || true)"
STARTUP_LOGS=""
if [[ -n "$CONTAINER_STARTED_AT" ]]; then
    STARTUP_LOGS="$(docker compose logs --no-color --since "$CONTAINER_STARTED_AT" bitwarden 2>/dev/null || true)"
fi
if [[ "$(docker inspect --format='{{.State.OOMKilled}}' "$CONTAINER_NAME" 2>/dev/null || echo false)" == "true" ]] ||
   grep -qE "terminated by SIGKILL|Out of memory|oom-kill" <<<"$STARTUP_LOGS"; then
    echo "WARNING: a process in the container was killed by SIGKILL/OOM during startup."
    echo "         Bitwarden Lite 2026.11.x needs more than 512m; raise"
    echo "         BW_MEMORY_LIMIT (e.g. 1g) in .env and recreate the container."
fi

# Verify the running image actually matches the requested version
RUNNING_IMAGE="$(docker inspect --format='{{.Config.Image}}' "$CONTAINER_NAME" 2>/dev/null || echo '')"
if [ "$RUNNING_IMAGE" != "$TARGET_IMAGE" ]; then
    echo "ERROR: running image '$RUNNING_IMAGE' does not match BW_VERSION"
    echo "       '${TARGET_IMAGE}'. Check .env and re-run."
    exit 1
fi

# ============================================
# 5. Verify database migration completed
# ============================================
echo "[5/7] Verifying database migration..."
MIGRATED=false
for _ in $(seq 1 $((MIGRATION_TIMEOUT / POLL_INTERVAL))); do
    if ! ADMIN_LOG="$(read_new_admin_log)"; then
        echo "ERROR: could not read /var/log/bitwarden/admin.log from the container."
        docker compose logs --tail=50 bitwarden || true
        exit 1
    fi
    if grep -qE "Database failed to migrate|Migration failed" <<<"$ADMIN_LOG"; then
        echo "ERROR: database migration failed."
        printf '%s\n' "$ADMIN_LOG" | tail -50
        exit 1
    fi
    # Admin's appsettings.Production.json sets the Console provider to Warning
    # (except Microsoft.Hosting.Lifetime), so the Information-level
    # "Migration successful." line is filtered out of admin.log in 2026.11.x.
    # "Application started." is emitted only after all IHostedService.StartAsync
    # calls (including DatabaseMigrationHostedService) have completed.
    if grep -qE "Migration successful|Application started" <<<"$ADMIN_LOG"; then
        MIGRATED=true
        break
    fi
    sleep "$POLL_INTERVAL"
done

if [ "$MIGRATED" != true ]; then
    echo "ERROR: migration did not complete within ${MIGRATION_TIMEOUT}s."
    echo "Last admin log lines from this run:"
    { read_new_admin_log || true; } | tail -50
    echo "Container logs (look for OOM/SIGKILL or startup errors):"
    docker compose logs --tail=50 bitwarden || true
    echo "Hint: raise BW_MEMORY_LIMIT to at least 1g if the Admin service was OOM-killed."
    exit 1
fi
echo "       -> Database migration completed."

# ============================================
# 6. (Optional) show applied EF migrations
# ============================================
echo "[6/7] Latest applied migrations:"
case "${BW_DB_PROVIDER:-}" in
    postgresql)
        docker compose exec -T postgres psql -U "${BW_DB_USERNAME}" -d "${BW_DB_DATABASE}" \
            -c 'SELECT "MigrationId" FROM "__EFMigrationsHistory" ORDER BY "MigrationId" DESC LIMIT 5;' 2>/dev/null \
            || echo "       (unable to query migration history)"
        ;;
    *)
        echo "       (migration history query not supported for '${BW_DB_PROVIDER:-}')"
        ;;
esac

# ============================================
# 7. Post-upgrade security checks
# ============================================
echo "[7/7] Post-upgrade security checks..."

IDENTITY_STATUS="$(docker compose exec -T bitwarden sh -c '
  [ -f /etc/bitwarden/identity.pfx ] || { echo missing; exit 0; }
  for flag in "" -legacy; do
    printf "%s\n" default_cert_password |
      openssl pkcs12 $flag -in /etc/bitwarden/identity.pfx -noout -passin stdin 2>/dev/null &&
      { echo legacy; exit 0; }
  done
  echo rotated
' 2>/dev/null || echo unknown)"

if [[ "$IDENTITY_STATUS" == "legacy" ]]; then
    echo "WARNING: /etc/bitwarden/identity.pfx still uses the legacy default password."
    echo "         Rotate it now: see docs/updates.md (Identity certificate password rotation)."
elif [[ "$IDENTITY_STATUS" == "rotated" ]]; then
    echo "       -> Identity certificate uses an install-specific password."
elif [[ "$IDENTITY_STATUS" == "missing" ]]; then
    echo "       -> No identity certificate found yet (created on first start)."
else
    echo "WARNING: could not verify the identity certificate password state."
fi

BITWARDEN_LOGS="$(docker compose logs --tail=200 bitwarden 2>&1 || true)"
if [[ "$BITWARDEN_LOGS" =~ nothing\ is\ mounted\ at\ /backups ]] ||
   [[ "$BITWARDEN_LOGS" =~ no\ directory\ writable ]]; then
    echo "WARNING: automatic backups are not operational (/backups missing or not writable)."
    echo "         Check BW_BACKUP_PATH in .env and see docs/backups/README.md."
elif docker compose exec -T bitwarden test -x /backup-db.sh 2>/dev/null; then
    echo "       -> Built-in backup script is available (host path: ${BW_BACKUP_PATH})."
fi

echo "============================================"
echo "Update completed successfully!"
echo "Target: ${TARGET_IMAGE}"
echo "============================================"
echo ""
echo "Verify the installation:"
echo "  curl http://localhost:${BW_PORT_HTTP:-8080}/alive"
echo "  docker compose logs --tail=50"
echo ""
echo "To roll back:"
echo "  1. Set BW_VERSION back to the previous version in .env"
echo "  2. Restore BOTH the database dump and /etc/bitwarden (data-protection keys)"
echo "     from the pre-update backup (scripts/restore.sh or /restore-db.sh)"
echo "  3. docker compose up -d --force-recreate bitwarden"
