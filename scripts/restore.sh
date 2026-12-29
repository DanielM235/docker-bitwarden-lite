#!/usr/bin/env bash
# ============================================
# Bitwarden Lite - Restore Script
# ============================================
# Restores Bitwarden data volume and database from backup archives.
# Run as a user with Docker permissions.
#
# Usage:
#   ./restore.sh <data_archive> [db_dump]
#
# Examples:
#   ./restore.sh /opt/bitwarden-backups/bitwarden_data_20260201_020000.tar.gz
#   ./restore.sh /opt/bitwarden-backups/bitwarden_data_20260201_020000.tar.gz /opt/bitwarden-backups/postgres_20260201_020000.sql.gz

set -euo pipefail
umask 077

# ============================================
# Configuration
# ============================================
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
ENV_FILE="${PROJECT_DIR}/.env"

# Load only the settings this script needs from .env. Secrets stay in local
# shell variables and mode-600 credential files, never in the process
# environment or on a command line (shell-secrets rules).
INSTANCE_NAME=""
BW_DB_PROVIDER=""
BW_DB_SERVER=""
BW_DB_DATABASE=""
BW_DB_USERNAME=""
BW_DB_PASSWORD=""
BW_DB_PORT=""
BW_DB_FILE="/etc/bitwarden/vault.db"
BW_PORT_HTTP="8080"
POSTGRES_VERSION="16.16-alpine"
MARIADB_VERSION="11.4.14"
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
                BW_PORT_HTTP) BW_PORT_HTTP="$value" ;;
                POSTGRES_VERSION) POSTGRES_VERSION="$value" ;;
                MARIADB_VERSION) MARIADB_VERSION="$value" ;;
                ALPINE_VERSION) ALPINE_VERSION="$value" ;;
            esac
        fi
    done < "$ENV_FILE"
else
    echo "ERROR: .env file not found at $ENV_FILE"
    exit 1
fi

CRED_DIR=""
cleanup() {
    local status=$?
    if [[ -n "$CRED_DIR" ]]; then
        rm -rf "$CRED_DIR"
    fi
    unset BW_DB_PASSWORD
    exit "$status"
}
trap cleanup EXIT

# ============================================
# Arguments
# ============================================
DATA_ARCHIVE="${1:-}"
DB_DUMP="${2:-}"

if [[ -z "$DATA_ARCHIVE" ]]; then
    echo "Usage: $0 <data_archive.tar.gz> [db_dump]"
    echo ""
    echo "Examples:"
    echo "  $0 /opt/bitwarden-backups/bitwarden_data_20260201_020000.tar.gz"
    echo "  $0 /opt/bitwarden-backups/bitwarden_data_20260201_020000.tar.gz /opt/bitwarden-backups/postgres_20260201_020000.sql.gz"
    exit 1
fi

if [[ ! -f "$DATA_ARCHIVE" ]]; then
    echo "ERROR: Data archive not found: $DATA_ARCHIVE"
    exit 1
fi

if [[ -n "$DB_DUMP" && ! -f "$DB_DUMP" ]]; then
    echo "ERROR: Database dump not found: $DB_DUMP"
    exit 1
fi

VOLUME_NAME="${INSTANCE_NAME}-bitwarden-data"
NETWORK_NAME="${INSTANCE_NAME}-bitwarden-network"
ALPINE_IMAGE="alpine:${ALPINE_VERSION}"

echo "============================================"
echo "Bitwarden Lite Restore"
echo "============================================"
echo "Instance:     ${INSTANCE_NAME}"
echo "DB Provider:  ${BW_DB_PROVIDER}"
echo "Data Archive: ${DATA_ARCHIVE}"
echo "DB Dump:      ${DB_DUMP:-<none>}"
echo "============================================"
echo ""
echo "WARNING: This will OVERWRITE the current Bitwarden data!"
read -rp "Are you sure you want to continue? (yes/no): " CONFIRM

if [[ "$CONFIRM" != "yes" ]]; then
    echo "Restore cancelled."
    exit 0
fi

# ============================================
# Stop the stack
# ============================================
echo "[1/4] Stopping Bitwarden stack..."
cd "$PROJECT_DIR"
docker compose down

# ============================================
# Restore data volume
# ============================================
echo "[2/4] Restoring data volume: $VOLUME_NAME"

# Clear existing volume and restore
docker run --rm \
    -v "${VOLUME_NAME}":/data \
    -v "$(dirname "$DATA_ARCHIVE")":/backup:ro \
    "$ALPINE_IMAGE" sh -c "rm -rf /data/* /data/..?* /data/.[!.]* 2>/dev/null || true; tar xzf /backup/$(basename "$DATA_ARCHIVE") -C /data"

echo "       -> Data volume restored."

# ============================================
# Restore database (if dump provided)
# ============================================
if [[ -n "$DB_DUMP" ]]; then
    echo "[3/4] Restoring database (${BW_DB_PROVIDER})..."

    # Start only the database container
    docker compose up -d "${BW_DB_SERVER}"
    echo "       Waiting for database to be ready..."
    sleep 10

    CRED_DIR="$(mktemp -d)"
    chmod 700 "$CRED_DIR"

    case "${BW_DB_PROVIDER}" in
        postgresql)
            pgpass_pw="${BW_DB_PASSWORD//\\/\\\\}"
            pgpass_pw="${pgpass_pw//:/\\:}"
            printf '%s:%s:%s:%s:%s\n' \
                "$BW_DB_SERVER" "${BW_DB_PORT:-5432}" "$BW_DB_DATABASE" \
                "$BW_DB_USERNAME" "$pgpass_pw" > "${CRED_DIR}/pgpass"
            chmod 600 "${CRED_DIR}/pgpass"
            unset pgpass_pw
            PG_ARGS=(--rm -i --user 0:0
                --network "${NETWORK_NAME}"
                -e PGPASSFILE=/run/bitwarden-credentials/pgpass
                -v "${CRED_DIR}:/run/bitwarden-credentials:ro"
                "postgres:${POSTGRES_VERSION}"
                psql -h "${BW_DB_SERVER}" -p "${BW_DB_PORT:-5432}"
                -U "${BW_DB_USERNAME}" -d "${BW_DB_DATABASE}"
                -w -v ON_ERROR_STOP=1)
            if [[ "$DB_DUMP" == *.gz ]]; then
                gunzip -c "$DB_DUMP" | docker run "${PG_ARGS[@]}"
            else
                docker run "${PG_ARGS[@]}" < "$DB_DUMP"
            fi
            ;;
        mysql|mariadb)
            cnf_pw="${BW_DB_PASSWORD//\\/\\\\}"
            cnf_pw="${cnf_pw//\"/\\\"}"
            printf '[client]\npassword="%s"\n' "$cnf_pw" > "${CRED_DIR}/client.cnf"
            chmod 600 "${CRED_DIR}/client.cnf"
            unset cnf_pw
            MARIADB_ARGS=(--rm -i --user 0:0
                --network "${NETWORK_NAME}"
                -v "${CRED_DIR}:/run/bitwarden-credentials:ro"
                "mariadb:${MARIADB_VERSION}"
                mariadb --defaults-extra-file=/run/bitwarden-credentials/client.cnf
                --host="${BW_DB_SERVER}" --port="${BW_DB_PORT:-3306}"
                --user="${BW_DB_USERNAME}" "${BW_DB_DATABASE}")
            if [[ "$DB_DUMP" == *.gz ]]; then
                gunzip -c "$DB_DUMP" | docker run "${MARIADB_ARGS[@]}"
            else
                docker run "${MARIADB_ARGS[@]}" < "$DB_DUMP"
            fi
            ;;
        sqlite)
            # SQLite: copy the database file into the data volume
            db_path="${BW_DB_FILE:-/etc/bitwarden/vault.db}"
            prefix="/etc/bitwarden/"
            if [[ "$db_path" != "${prefix}"* ]]; then
                echo "ERROR: BW_DB_FILE must start with ${prefix} for SQLite restores." >&2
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
                -v "${VOLUME_NAME}":/data \
                -v "$(dirname "$DB_DUMP")":/backup:ro \
                "$ALPINE_IMAGE" cp "/backup/$(basename "$DB_DUMP")" "/data/${db_rel}"
            ;;
        *)
            echo "WARNING: Unknown database provider '${BW_DB_PROVIDER}', skipping database restore."
            ;;
    esac

    echo "       -> Database restored."
else
    echo "[3/4] Skipping database restore (no dump provided)."
fi

# ============================================
# Start the stack
# ============================================
echo "[4/4] Starting Bitwarden stack..."
docker compose up -d

# ============================================
# Verification
# ============================================
echo ""
echo "============================================"
echo "Restore completed!"
echo "============================================"
echo ""
echo "Verify the installation:"
echo "  curl http://localhost:${BW_PORT_HTTP:-8080}/alive"
echo "  docker compose logs --tail=50"
echo ""
