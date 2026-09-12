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
#   ./update.sh               # backup + pull + recreate + verify
#   ./update.sh --no-backup   # skip the pre-update backup
#
# Updates are intentionally manual: pin BW_VERSION, review the
# release notes, then run this script.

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

# Load environment variables
if [[ -f "$ENV_FILE" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
        # Skip empty lines and comments
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
        # Parse key=value
        if [[ "$line" =~ ^[[:space:]]*([^=]+)=(.*)$ ]]; then
            key="${BASH_REMATCH[1]}"
            value="${BASH_REMATCH[2]}"
            export "$key"="$value"
        fi
    done < "$ENV_FILE"
else
    echo "ERROR: .env file not found at $ENV_FILE"
    exit 1
fi

# Derived values (match docker-compose.yml conventions)
CONTAINER_NAME="${INSTANCE_NAME}-bitwarden-prod"
HEALTH_TIMEOUT="${UPDATE_HEALTH_TIMEOUT:-180}"      # seconds
MIGRATION_TIMEOUT="${UPDATE_MIGRATION_TIMEOUT:-180}" # seconds
POLL_INTERVAL=5

echo "============================================"
echo "Bitwarden Lite Update"
echo "============================================"
echo "Instance:     ${INSTANCE_NAME}"
echo "DB Provider:  ${BW_DB_PROVIDER}"
echo "Target image: ghcr.io/bitwarden/lite:${BW_VERSION}"
echo "Backup:       $([ "$NO_BACKUP" = true ] && echo 'skipped (--no-backup)' || echo 'yes')"
echo "============================================"

# ============================================
# Pre-flight checks
# ============================================
if [[ -z "${BW_VERSION:-}" || "${BW_VERSION:-}" == "latest" ]]; then
    echo "WARNING: BW_VERSION is '${BW_VERSION:-<empty>}'. Pin a specific"
    echo "         version (e.g. v2026.8.1) for reproducible updates."
fi

if [[ "${BW_ENABLE_ADMIN:-true}" == "false" ]]; then
    echo "ERROR: BW_ENABLE_ADMIN=false. The Admin service is required to run"
    echo "       database migrations. Re-enable it, then re-run this script."
    exit 1
fi

# ============================================
# 1. Backup
# ============================================
if [ "$NO_BACKUP" = true ]; then
    echo "[1/6] Skipping backup (--no-backup)."
else
    echo "[1/6] Backing up before update..."
    bash "${SCRIPT_DIR}/backup.sh"
fi

# ============================================
# 2. Pull the new image
# ============================================
echo "[2/6] Pulling new image..."
cd "$PROJECT_DIR"
docker compose pull bitwarden

# ============================================
# 3. Recreate the container
# ============================================
echo "[3/6] Recreating Bitwarden container..."
docker compose up -d --force-recreate bitwarden

# ============================================
# 4. Wait for the container to become healthy
# ============================================
echo "[4/6] Waiting for container health..."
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

# Verify the running image actually matches the requested version
RUNNING_IMAGE="$(docker inspect --format='{{.Config.Image}}' "$CONTAINER_NAME" 2>/dev/null || echo '')"
EXPECTED_IMAGE="ghcr.io/bitwarden/lite:${BW_VERSION}"
if [ "$RUNNING_IMAGE" != "$EXPECTED_IMAGE" ]; then
    echo "ERROR: running image '$RUNNING_IMAGE' does not match BW_VERSION"
    echo "       '$EXPECTED_IMAGE'. Check .env and re-run."
    exit 1
fi

# ============================================
# 5. Verify database migration completed
# ============================================
echo "[5/6] Verifying database migration..."
MIGRATED=false
for _ in $(seq 1 $((MIGRATION_TIMEOUT / POLL_INTERVAL))); do
    ADMIN_LOG="$(docker compose exec -T bitwarden cat /var/log/bitwarden/admin.log 2>/dev/null || true)"
    if echo "$ADMIN_LOG" | grep -q "Migration successful"; then
        MIGRATED=true
        break
    fi
    if echo "$ADMIN_LOG" | grep -qE "Database failed to migrate|Migration failed"; then
        echo "ERROR: database migration failed."
        echo "$ADMIN_LOG" | tail -50
        exit 1
    fi
    sleep "$POLL_INTERVAL"
done

if [ "$MIGRATED" != true ]; then
    echo "ERROR: migration did not complete within ${MIGRATION_TIMEOUT}s."
    echo "Last admin log lines:"
    docker compose exec -T bitwarden cat /var/log/bitwarden/admin.log 2>/dev/null | tail -50 || true
    exit 1
fi
echo "       -> Migration successful."

# ============================================
# 6. (Optional) show applied EF migrations
# ============================================
echo "[6/6] Latest applied migrations:"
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

echo "============================================"
echo "Update completed successfully!"
echo "Target: ghcr.io/bitwarden/lite:${BW_VERSION}"
echo "============================================"
echo ""
echo "Verify the installation:"
echo "  curl http://localhost:${BW_PORT_HTTP:-8080}/alive"
echo "  docker compose logs --tail=50"
echo ""
echo "To roll back:"
echo "  1. Set BW_VERSION back to the previous version in .env"
echo "  2. Restore the database from the pre-update backup (scripts/restore.sh)"
echo "  3. docker compose up -d --force-recreate bitwarden"
