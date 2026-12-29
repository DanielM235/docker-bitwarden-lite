#!/usr/bin/env bash
# ============================================
# Bitwarden Lite - Backup Script
# ============================================
# Creates timestamped backups of the Bitwarden data volume and database.
# Run as a user with Docker permissions.
#
# Usage:
#   ./backup.sh                   # Uses default paths
#   ./backup.sh /custom/backup    # Override backup directory
#
# Schedule with cron (daily at 02:00):
#   0 2 * * * /opt/bitwarden-lite/scripts/backup.sh >> /var/log/bitwarden-backup.log 2>&1

set -euo pipefail
umask 077

# ============================================
# Configuration
# ============================================
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
ENV_FILE="${PROJECT_DIR}/.env"

# Load only the settings this script needs from .env. Secrets are kept in local
# shell variables and written to mode-600 credential files, never exported to
# the process environment or passed on a command line (shell-secrets rules).
INSTANCE_NAME=""
BW_DB_PROVIDER=""
BW_DB_SERVER=""
BW_DB_DATABASE=""
BW_DB_USERNAME=""
BW_DB_PASSWORD=""
BW_DB_PORT=""
BW_DB_FILE="/etc/bitwarden/vault.db"
POSTGRES_VERSION="16.16-alpine"
MARIADB_VERSION="11.4.14"
BACKUP_RETENTION_DAYS="14"
ALPINE_VERSION="3.25.1"

if [[ -f "$ENV_FILE" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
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
                BW_DB_PROVIDER) BW_DB_PROVIDER="$value" ;;
                BW_DB_SERVER) BW_DB_SERVER="$value" ;;
                BW_DB_DATABASE) BW_DB_DATABASE="$value" ;;
                BW_DB_USERNAME) BW_DB_USERNAME="$value" ;;
                BW_DB_PASSWORD) BW_DB_PASSWORD="$value" ;;
                BW_DB_PORT) BW_DB_PORT="$value" ;;
                BW_DB_FILE) BW_DB_FILE="$value" ;;
                POSTGRES_VERSION) POSTGRES_VERSION="$value" ;;
                MARIADB_VERSION) MARIADB_VERSION="$value" ;;
                BACKUP_RETENTION_DAYS) BACKUP_RETENTION_DAYS="$value" ;;
                ALPINE_VERSION) ALPINE_VERSION="$value" ;;
            esac
        fi
    done < "$ENV_FILE"
else
    echo "ERROR: .env file not found at $ENV_FILE"
    exit 1
fi

# Backup destination (can be overridden via first argument)
BACKUP_DIR="${1:-/opt/bitwarden-backups}"
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-14}"
VOLUME_NAME="${INSTANCE_NAME}-bitwarden-data"
NETWORK_NAME="${INSTANCE_NAME}-bitwarden-network"
ALPINE_IMAGE="alpine:${ALPINE_VERSION}"

CRED_DIR=""
PARTIAL_FILE=""
STOPPED_BITWARDEN=false

cleanup() {
    local status=$?
    if [[ "$STOPPED_BITWARDEN" == true ]]; then
        echo "Restarting Bitwarden service after backup interruption/failure..."
        docker compose start bitwarden || true
    fi
    if [[ -n "$PARTIAL_FILE" ]]; then
        rm -f "$PARTIAL_FILE"
    fi
    if [[ -n "$CRED_DIR" ]]; then
        rm -rf "$CRED_DIR"
    fi
    unset BW_DB_PASSWORD
    exit "$status"
}
trap cleanup EXIT

# Ensure backup directory exists with restrictive permissions
mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"

echo "============================================"
echo "Bitwarden Lite Backup - $TIMESTAMP"
echo "============================================"
echo "Instance:   ${INSTANCE_NAME}"
echo "Volume:     ${VOLUME_NAME}"
echo "DB Provider: ${BW_DB_PROVIDER}"
echo "Backup Dir: ${BACKUP_DIR}"
echo "Retention:  ${RETENTION_DAYS} days"
echo "============================================"
echo ""
echo "NOTE: Bitwarden Lite 2026.10.1+ also has built-in daily backups"
echo "      (/backup-db.sh -> /backups). See docs/backups/README.md."

# ============================================
# Stop the Bitwarden service to quiesce writes
# ============================================
echo "[1/5] Stopping Bitwarden service..."
cd "$PROJECT_DIR"
docker compose stop bitwarden
STOPPED_BITWARDEN=true

# ============================================
# Backup data volume
# ============================================
DATA_ARCHIVE="${BACKUP_DIR}/bitwarden_data_${TIMESTAMP}.tar.gz"

echo "[2/5] Backing up data volume: $VOLUME_NAME"
docker run --rm \
    -e HOST_UID="$(id -u)" \
    -e HOST_GID="$(id -g)" \
    -v "${VOLUME_NAME}":/data:ro \
    -v "${BACKUP_DIR}":/backup \
    "$ALPINE_IMAGE" sh -c "umask 077 && echo 'Contents of /data:' && ls -la /data && echo 'Creating archive...' && tar czf /backup/bitwarden_data_${TIMESTAMP}.tar.gz -C /data . && chown \"\$HOST_UID:\$HOST_GID\" /backup/bitwarden_data_${TIMESTAMP}.tar.gz && echo 'Archive created' && ls -la /backup/bitwarden_data_${TIMESTAMP}.tar.gz"
echo "       -> ${DATA_ARCHIVE}"

# ============================================
# Backup database
# ============================================
echo "[3/5] Backing up database (${BW_DB_PROVIDER})..."

CRED_DIR="$(mktemp -d)"
chmod 700 "$CRED_DIR"

case "${BW_DB_PROVIDER}" in
    postgresql)
        # PostgreSQL: dump using pg_dump and a mode-600 .pgpass file
        DB_DUMP="${BACKUP_DIR}/postgres_${TIMESTAMP}.sql.gz"
        PARTIAL_FILE="${DB_DUMP}.partial"
        pgpass_pw="${BW_DB_PASSWORD//\\/\\\\}"
        pgpass_pw="${pgpass_pw//:/\\:}"
        printf '%s:%s:%s:%s:%s\n' \
            "$BW_DB_SERVER" "${BW_DB_PORT:-5432}" "$BW_DB_DATABASE" \
            "$BW_DB_USERNAME" "$pgpass_pw" > "${CRED_DIR}/pgpass"
        chmod 600 "${CRED_DIR}/pgpass"
        unset pgpass_pw
        docker run --rm --user 0:0 \
            --network "${NETWORK_NAME}" \
            -e PGPASSFILE=/run/bitwarden-credentials/pgpass \
            -v "${CRED_DIR}:/run/bitwarden-credentials:ro" \
            "postgres:${POSTGRES_VERSION}" \
            pg_dump --host="${BW_DB_SERVER}" --port="${BW_DB_PORT:-5432}" \
            --username="${BW_DB_USERNAME}" --no-password "${BW_DB_DATABASE}" \
            | gzip > "${PARTIAL_FILE}"
        mv "${PARTIAL_FILE}" "${DB_DUMP}"
        PARTIAL_FILE=""
        echo "       -> ${DB_DUMP}"
        ;;
    mysql|mariadb)
        # MariaDB: dump using mariadb-dump and a temporary option file
        DB_DUMP="${BACKUP_DIR}/mysql_${TIMESTAMP}.sql.gz"
        PARTIAL_FILE="${DB_DUMP}.partial"
        cnf_pw="${BW_DB_PASSWORD//\\/\\\\}"
        cnf_pw="${cnf_pw//\"/\\\"}"
        printf '[client]\npassword="%s"\n' "$cnf_pw" > "${CRED_DIR}/client.cnf"
        chmod 600 "${CRED_DIR}/client.cnf"
        unset cnf_pw
        docker run --rm --user 0:0 \
            --network "${NETWORK_NAME}" \
            -v "${CRED_DIR}:/run/bitwarden-credentials:ro" \
            "mariadb:${MARIADB_VERSION}" \
            mariadb-dump \
            --defaults-extra-file=/run/bitwarden-credentials/client.cnf \
            --host="${BW_DB_SERVER}" --port="${BW_DB_PORT:-3306}" \
            --user="${BW_DB_USERNAME}" "${BW_DB_DATABASE}" \
            | gzip > "${PARTIAL_FILE}"
        mv "${PARTIAL_FILE}" "${DB_DUMP}"
        PARTIAL_FILE=""
        echo "       -> ${DB_DUMP}"
        ;;
    sqlite)
        # SQLite: copy the database file from the data volume
        DB_DUMP="${BACKUP_DIR}/vault_${TIMESTAMP}.db"
        db_path="${BW_DB_FILE:-/etc/bitwarden/vault.db}"
        prefix="/etc/bitwarden/"
        if [[ "$db_path" != "${prefix}"* ]]; then
            echo "ERROR: BW_DB_FILE must start with ${prefix} for SQLite backups." >&2
            exit 1
        fi
        db_rel="${db_path#"$prefix"}"
        if [[ -z "$db_rel" || "$db_rel" == /* || "$db_rel" == */ ||
              "$db_rel" == ".." || "$db_rel" == ../* ||
              "$db_rel" == */.. || "$db_rel" == */../* ]]; then
            echo "ERROR: BW_DB_FILE must be a relative file path inside /etc/bitwarden without '..' components." >&2
            exit 1
        fi
        docker run --rm \
            -e HOST_UID="$(id -u)" \
            -e HOST_GID="$(id -g)" \
            -v "${VOLUME_NAME}":/data:ro \
            -v "${BACKUP_DIR}":/backup \
            "$ALPINE_IMAGE" sh -c 'umask 077 && cp "/data/$1" "/backup/$2" && chown "$HOST_UID:$HOST_GID" "/backup/$2"' \
            sh "$db_rel" "vault_${TIMESTAMP}.db"
        echo "       -> ${DB_DUMP}"
        ;;
    *)
        echo "WARNING: Unknown database provider '${BW_DB_PROVIDER}', skipping database backup."
        ;;
esac

# ============================================
# Restart the Bitwarden service
# ============================================
echo "[4/5] Restarting Bitwarden service..."
docker compose start bitwarden
STOPPED_BITWARDEN=false

# ============================================
# Cleanup old backups
# ============================================
echo "[5/5] Cleaning up backups older than ${RETENTION_DAYS} days..."
find "$BACKUP_DIR" -name "bitwarden_data_*.tar.gz" -mtime +"${RETENTION_DAYS}" -delete
find "$BACKUP_DIR" -name "postgres_*.sql.gz" -mtime +"${RETENTION_DAYS}" -delete
find "$BACKUP_DIR" -name "mysql_*.sql.gz" -mtime +"${RETENTION_DAYS}" -delete
find "$BACKUP_DIR" -name "vault_*.db" -mtime +"${RETENTION_DAYS}" -delete

echo "============================================"
echo "Backup completed successfully!"
echo "Data:     ${DATA_ARCHIVE}"
[[ -n "${DB_DUMP:-}" ]] && echo "Database: ${DB_DUMP}"
echo "============================================"
