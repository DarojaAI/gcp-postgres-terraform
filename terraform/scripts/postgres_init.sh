#!/bin/bash
# =============================================================================
# PostgreSQL Initialization Script for GCP Compute Engine
# =============================================================================
# This script runs on first boot to install and configure PostgreSQL with
# optional pgvector extension.
#
# Usage: This script is called by the Terraform metadata_startup_script.
# All configuration comes from Terraform template variables.
#
# CRITICAL: This script must exit with status 0 on success or non-zero on failure.
# Failures are visible in GCP Cloud Logging and trigger validation alerts.
#
# =============================================================================

set -Eeuo pipefail
trap 'echo "[$(date -Iseconds)] ERROR: startup script failed at line $LINENO" >&2' ERR

# Prevent interactive prompts during package installation
export DEBIAN_FRONTEND=noninteractive

# Idempotent sentinel directory
SENTINEL_DIR="/var/lib/postgres-setup"
mkdir -p "$SENTINEL_DIR"

# Helper function to run a step idempotently
# Usage: run_step <step-number> <step-name> <command>
run_step() {
  local step_num="$1"
  local step_name="$2"
  local step_cmd="$3"
  local sentinel_file="$SENTINEL_DIR/step-$step_num-done"

  if [[ -f "$sentinel_file" ]]; then
    echo "[$(date -Iseconds)] ⏭️  Step $step_num ($step_name): skipping (already completed)"
    return 0
  fi

  echo "[$(date -Iseconds)] ===== Step $step_num: $step_name ====="
  eval "$step_cmd"
  local result=$?

  if [[ $result -eq 0 ]]; then
    touch "$sentinel_file"
    echo "[$(date -Iseconds)] ✅ Step $step_num ($step_name): completed"
  else
    echo "[$(date -Iseconds)] ❌ Step $step_num ($step_name): failed with exit code $result"
    return $result
  fi
}

# Retry function for apt-get with exponential backoff
# Usage: apt_retry <command>
apt_retry() {
  local max_attempts=3
  local attempt=1
  local delay=10

  while [[ $attempt -le $max_attempts ]]; do
    echo "[$(date -Iseconds)] apt-get attempt $attempt of $max_attempts..."
    if eval "$@"; then
      return 0
    fi

    if [[ $attempt -lt $max_attempts ]]; then
      local sleep_time=$((delay * attempt))  # 10s, 30s, 90s
      echo "[$(date -Iseconds)] apt-get failed, retrying in $${sleep_time}s..."
      sleep "$sleep_time"
    fi

    ((attempt++))
  done

  echo "[$(date -Iseconds)] ERROR: apt-get failed after $max_attempts attempts"
  return 1
}

# Logging setup - capture all output with timestamps
LOG_FILE="/var/log/postgres-setup.log"
exec 1> >(tee -a "$LOG_FILE")
exec 2> >(tee -a "$LOG_FILE" >&2)

# Template variables (injected by Terraform)
DB_NAME='${db_name}'
DB_USER='${db_user}'
# The DB password is NOT handled by this script at all: the role is created without a
# password and postgres-sync-password.service (installed below, every boot) sets it from
# Secret Manager using the VM service account.
DB_PASSWORD_SECRET_ID='${db_password_secret_id}'
POSTGRES_VERSION='${postgres_version}'
BACKUP_BUCKET='${backup_bucket}'
DATA_DISK_DEVICE='${data_disk_device}'
PGVECTOR_ENABLED='${pgvector_enabled}'
INIT_SQL='${init_sql}'
LOG_ALL_STATEMENTS='${log_all_statements}'
MAX_CONNECTIONS='${max_connections}'
SHARED_BUFFERS='${shared_buffers}'
WORK_MEM='${work_mem}'
MAINTENANCE_WORK_MEM='${maintenance_work_mem}'
INTERNAL_IP='${internal_ip}'
SUBNET_CIDR='${subnet_cidr}'
POSTGRES_PORT='${postgres_port}'
ENABLE_BACKUPS='${enable_backups}'
BACKUP_SCHEDULE='${backup_schedule}'
MOUNT_POINT="/mnt/postgres-data"
DATA_LABEL="pgdata"
PG_DATA_DIR="$MOUNT_POINT/pg_data"

echo "[$(date -Iseconds)] ========================================="
echo "[$(date -Iseconds)] PostgreSQL Setup Starting"
echo "[$(date -Iseconds)] ========================================="
echo "[$(date -Iseconds)] DB_NAME: $DB_NAME"
echo "[$(date -Iseconds)] DB_USER: $DB_USER"
echo "[$(date -Iseconds)] POSTGRES_VERSION: $POSTGRES_VERSION"
echo "[$(date -Iseconds)] PGVECTOR_ENABLED: $PGVECTOR_ENABLED"
echo "[$(date -Iseconds)] DATA_DISK_DEVICE: $DATA_DISK_DEVICE"
echo "[$(date -Iseconds)] LOG_FILE: $LOG_FILE"
echo ""

# ============================================
# Embedded helper files (written on every boot; plain files, not templates)
# ============================================
mkdir -p /usr/local/lib/postgres-setup /opt/postgres-backup
cat > /usr/local/lib/postgres-setup/disk_guard.sh <<'EOF_DISK_GUARD'
${disk_guard_lib}
EOF_DISK_GUARD
cat > /usr/local/sbin/pg-scram-verifier.py <<'EOF_SCRAM'
${scram_helper}
EOF_SCRAM
cat > /usr/local/sbin/postgres-sync-password.sh <<'EOF_SYNC'
${sync_script}
EOF_SYNC
cat > /opt/postgres-backup/backup.sh <<'EOF_BACKUP'
${backup_script}
EOF_BACKUP
chmod 0755 /usr/local/sbin/pg-scram-verifier.py /usr/local/sbin/postgres-sync-password.sh /opt/postgres-backup/backup.sh
# shellcheck disable=SC1091
source /usr/local/lib/postgres-setup/disk_guard.sh

# ============================================
# Password sync service (EVERY boot, installed FIRST; not sentinel-guarded)
# ============================================
# Installed before any step that can fail so a failing earlier step on a reboot can never
# leave the role without its rotation timer (review finding S4). The role is created
# WITHOUT a password in step 14; this service sets it from the latest Secret Manager
# version by sending only a client-computed SCRAM verifier (plaintext never reaches the
# server or its logs). Rotation: write a new secret version -> role follows within ~1 min.
install_password_sync() {
  cat > /etc/postgres-password-sync.env <<EOF_ENV
DB_USER='${db_user}'
DB_NAME='${db_name}'
DB_PASSWORD_SECRET_ID='${db_password_secret_id}'
POSTGRES_PORT='${postgres_port}'
EOF_ENV
  chmod 0644 /etc/postgres-password-sync.env
  cat > /etc/systemd/system/postgres-sync-password.service <<'EOF_SVC'
[Unit]
Description=Sync PostgreSQL role password with Secret Manager
After=postgresql.service network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/postgres-sync-password.sh
EOF_SVC
  cat > /etc/systemd/system/postgres-sync-password.timer <<'EOF_TMR'
[Unit]
Description=Periodic PostgreSQL role password sync
[Timer]
OnBootSec=30s
OnUnitActiveSec=30s
AccuracySec=5s
[Install]
WantedBy=timers.target
EOF_TMR
  systemctl daemon-reload
  systemctl enable --now postgres-sync-password.timer
}
install_password_sync

# Daily backups (EVERY boot, idempotent): a cron entry for the embedded backup script.
install_backup_cron() {
  if [[ "$ENABLE_BACKUPS" == "true" ]] && [[ -n "$BACKUP_BUCKET" ]] && [[ "$BACKUP_BUCKET" != "null" ]]; then
    apt-get install -y cron openssl >/dev/null 2>&1 || true
    cat > /etc/postgres-backup.env <<EOF_BENV
BACKUP_BUCKET='$BACKUP_BUCKET'
DB_NAME='$DB_NAME'
PGPORT='$POSTGRES_PORT'
EOF_BENV
    cat > /etc/cron.d/postgres-backup <<EOF_CRON
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
$BACKUP_SCHEDULE root set -a; . /etc/postgres-backup.env; set +a; /opt/postgres-backup/backup.sh cron-run >> /var/log/postgres-backup.log 2>&1
EOF_CRON
    chmod 0644 /etc/cron.d/postgres-backup
    echo "[$(date -Iseconds)] backup cron installed: $BACKUP_SCHEDULE -> gs://$BACKUP_BUCKET"
  else
    rm -f /etc/cron.d/postgres-backup
    echo "[$(date -Iseconds)] backups disabled (enable_backups=false or no bucket)"
  fi
}

# ============================================
# Step 1: System Updates (with retry)
# ============================================
run_step 1 "System Updates" '
  echo "Updating package lists with retry...";
  apt_retry "apt-get update";
  echo "Upgrading packages...";
  apt-get upgrade -y
'

# ============================================
# Step 2: Add PostgreSQL Repository (with retry)
# ============================================
run_step 2 "Add PostgreSQL Repository" '
  apt-get install -y lsb-release curl gnupg2;
  curl https://www.postgresql.org/media/keys/ACCC4CF8.asc | gpg --dearmor | tee /usr/share/keyrings/postgresql-archive-keyring.gpg >/dev/null;
  echo "deb [signed-by=/usr/share/keyrings/postgresql-archive-keyring.gpg] http://apt.postgresql.org/pub/repos/apt $(lsb_release -cs)-pgdg main" | tee /etc/apt/sources.list.d/postgresql.list;
  echo "Updating package lists with PostgreSQL repository...";
  apt_retry "apt-get update"
'

# ============================================
# Step 2b: Never let the package auto-create a cluster
# ============================================
# The package would initdb into a default location (or fail on a pre-seeded data
# directory). Step 7 creates or adopts the cluster explicitly.
run_step 2b "Disable automatic main cluster creation" '
  mkdir -p /etc/postgresql-common;
  echo "create_main_cluster = false" > /etc/postgresql-common/createcluster.conf;
  chmod 644 /etc/postgresql-common/createcluster.conf
'

# ============================================
# Step 3: Prepare and mount the data disk (EVERY boot; never formats a disk that has a filesystem)
# ============================================
# See /usr/local/lib/postgres-setup/disk_guard.sh. A blank disk is formatted and labelled;
# a labelled (or pre-v5 unlabelled-but-contains-pg_data) ext4 disk is reused untouched;
# anything else aborts the script with exit 3 and changes nothing.
echo "[$(date -Iseconds)] ===== Step 3: Prepare data disk $DATA_DISK_DEVICE ====="
if ! pg_disk_prepare "$DATA_DISK_DEVICE" "$DATA_LABEL" "$MOUNT_POINT"; then
  echo "[$(date -Iseconds)] FATAL: data disk guard refused; not touching the disk, not starting PostgreSQL" >&2
  exit 3
fi
touch "$SENTINEL_DIR/step-3-done"
install_backup_cron

# ============================================
# Step 4: Install PostgreSQL
# ============================================
run_step 4 "Install PostgreSQL" '
  echo "Installing PostgreSQL $POSTGRES_VERSION...";
  apt-get install -y "postgresql-$POSTGRES_VERSION" "postgresql-contrib-$POSTGRES_VERSION";
  if ! command -v psql &>/dev/null; then
    echo "ERROR: psql command not found after installation";
    exit 1;
  fi;
  echo "PostgreSQL installed: $(psql --version)"
'

# ============================================
# Step 5: Install pgvector (conditional, with retry)
# ============================================
if [[ "$PGVECTOR_ENABLED" == "true" ]] || [[ "$PGVECTOR_ENABLED" == "1" ]]; then
  run_step 5 "Install pgvector" '
    echo "Installing pgvector extension...";
    apt-get install -y "postgresql-$POSTGRES_VERSION-pgvector"
  '
else
  echo "[$(date -Iseconds)] ===== Step 5: pgvector SKIPPED (disabled) ====="
  touch "$SENTINEL_DIR/step-5-done"
fi

# ============================================
# Step 7: Create a NEW cluster, or ADOPT the one on the data disk
# ============================================
# fresh  -> data dir empty: pg_createcluster (initdb) into it
# reuse  -> PG_VERSION matches: NO initdb. A config-only cluster is created in the default
#           boot-disk location, then its data_directory is pointed at the existing data.
# anything else (other major version, unknown files) -> abort loudly.
setup_cluster() {
  local state interrupted
  local conf="$${PG_CONF_ROOT:-/etc/postgresql}/$POSTGRES_VERSION/main/postgresql.conf"
  local default_dir="/var/lib/postgresql/$POSTGRES_VERSION/main"
  local marker="$MOUNT_POINT/.pg-initdb-in-progress"
  local ctl="/usr/lib/postgresql/$POSTGRES_VERSION/bin/pg_controldata"
  if [[ -x "$ctl" ]]; then export PG_CONTROLDATA="$ctl"; fi

  # An interrupted initdb (this script died or the VM was reset mid-initdb) can leave a partial
  # data directory, even a PG_VERSION, that would otherwise look like a cluster to adopt. The
  # marker is written on the data disk only when the directory was empty, and removed when
  # initdb succeeded; see pg_initdb_marker_state in disk_guard.sh.
  interrupted="$(pg_initdb_marker_state "$PG_DATA_DIR" "$marker")"
  case "$interrupted" in
    foreign)
      echo "ERROR: $marker exists (an initdb was interrupted) but $PG_DATA_DIR holds more than initdb creates; refusing to touch it." >&2
      exit 4 ;;
    partial|empty)
      echo "Interrupted initdb detected ($interrupted): retrying on a disk that was empty when initdb started."
      if [[ "$interrupted" == "partial" ]]; then
        # Move aside, never delete: the evidence stays on the disk for the owner.
        mv "$PG_DATA_DIR" "$MOUNT_POINT/pg_data.incomplete-initdb.$(date +%Y%m%dT%H%M%S)"
      fi
      if [[ -f "$conf" ]]; then
        # pg_createcluster ran before the interruption: drop its config so it is created again.
        # Only if it points at this directory (our own fresh cluster), never anything else.
        grep -q "^data_directory = '$PG_DATA_DIR'" "$conf" || { echo "ERROR: $conf does not point at $PG_DATA_DIR; refusing to drop it." >&2; exit 4; }
        mkdir -p "$PG_DATA_DIR"
        pg_dropcluster "$POSTGRES_VERSION" main
      fi
      rm -f "$marker" ;;
  esac

  state="$(pg_data_state "$PG_DATA_DIR" "$POSTGRES_VERSION")"
  echo "[$(date -Iseconds)] data directory state: $state ($PG_DATA_DIR)"
  case "$state" in
    version-mismatch)
      echo "ERROR: $PG_DATA_DIR holds PostgreSQL $(cat "$PG_DATA_DIR/PG_VERSION"), module is configured for $POSTGRES_VERSION. pg_upgrade is a manual job; refusing." >&2
      exit 4 ;;
    foreign)
      echo "ERROR: $PG_DATA_DIR is not empty and has no PG_VERSION; refusing to initdb or adopt it." >&2
      exit 4 ;;
  esac
  mkdir -p "$PG_DATA_DIR"
  # A new boot disk can have a different postgres uid than the old one: fix ownership (metadata only).
  if [[ "$(stat -c %U "$PG_DATA_DIR")" != "postgres" ]] || [[ "$state" == "reuse" && -n "$(find "$PG_DATA_DIR" -maxdepth 1 -not -user postgres -print -quit)" ]]; then
    echo "Fixing ownership of $MOUNT_POINT for the local postgres user..."
    chown -R postgres:postgres "$MOUNT_POINT"
  fi
  chmod 700 "$PG_DATA_DIR"
  if [[ -f "$conf" ]]; then
    echo "Cluster config already present: $conf"
  elif [[ "$state" == "fresh" ]]; then
    echo "Creating a new cluster in $PG_DATA_DIR"
    echo "initdb started $(date -Iseconds) for PostgreSQL $POSTGRES_VERSION on an empty $PG_DATA_DIR" > "$marker"
    sync
    pg_createcluster "$POSTGRES_VERSION" main -d "$PG_DATA_DIR"
    rm -f "$marker"
    sync
  else
    echo "Adopting the existing cluster in $PG_DATA_DIR (no initdb)"
    pg_createcluster "$POSTGRES_VERSION" main -d "$default_dir"
    sed -i "s|^data_directory = .*|data_directory = '$PG_DATA_DIR'|" "$conf"
  fi
  if [[ "$state" == "reuse" ]] && ! grep -q "^data_directory = '$PG_DATA_DIR'" "$conf"; then
    # Existing config (e.g. an earlier boot of this VM) points elsewhere, but the data on the disk
    # is verified (same major version, PG_VERSION present): repoint it. Idempotent.
    echo "Repairing data_directory in $conf: now $(grep -E '^data_directory' "$conf" || echo unset), expected $PG_DATA_DIR"
    if grep -q "^data_directory = " "$conf"; then
      sed -i "s|^data_directory = .*|data_directory = '$PG_DATA_DIR'|" "$conf"
    else
      echo "data_directory = '$PG_DATA_DIR'" >> "$conf"
    fi
  fi
  grep -q "^data_directory = '$PG_DATA_DIR'" "$conf" || { echo "ERROR: $conf does not point at $PG_DATA_DIR" >&2; exit 4; }
  echo "$state" > "$SENTINEL_DIR/cluster-origin"
}
run_step 7 "Create or adopt PostgreSQL cluster" setup_cluster

# ============================================
# Step 9: Configure PostgreSQL
# ============================================
configure_postgres() {
  local conf="/etc/postgresql/$POSTGRES_VERSION/main/postgresql.conf" hba="/etc/postgresql/$POSTGRES_VERSION/main/pg_hba.conf"
  if ! grep -q "EAI Custom Configuration" "$conf"; then
    {
      echo ""
      echo "# ===== EAI Custom Configuration ====="
      echo "port = $POSTGRES_PORT"
      echo "max_connections = $MAX_CONNECTIONS"
      echo "shared_buffers = $SHARED_BUFFERS"
      echo "effective_cache_size = 2GB"
      echo "work_mem = $WORK_MEM"
      echo "maintenance_work_mem = $MAINTENANCE_WORK_MEM"
      echo "random_page_cost = 1.1"
      echo "effective_io_concurrency = 200"
      if [[ "$LOG_ALL_STATEMENTS" == "true" ]] || [[ "$LOG_ALL_STATEMENTS" == "1" ]]; then echo "log_statement = 'all'"; fi
      echo "log_duration = true"
      echo "log_min_duration_statement = 1000"
      echo "log_line_prefix = '%t [%p]: [%l-1] user=%u,db=%d,app=%a,client=%h '"
      echo "listen_addresses = '*'"
    } >> "$conf"
  fi
  if ! grep -q "$SUBNET_CIDR" "$hba"; then
    printf '\n# Allow VPC subnet (Cloud Run Jobs, internal services)\nhost  all  all  %s  scram-sha-256\n' "$SUBNET_CIDR" >> "$hba"
  fi
  if ! grep -q "0.0.0.0/0" "$hba"; then
    printf '\n# Allow external access (GitHub Actions, other applications)\nhost  all  all  0.0.0.0/0  scram-sha-256\n' >> "$hba"
  fi
  systemctl restart "postgresql@$POSTGRES_VERSION-main"
}
run_step 9 "Configure PostgreSQL" configure_postgres

# ============================================
# Step 10: Start PostgreSQL Service
# ============================================
start_postgres() {
  systemctl start "postgresql@$POSTGRES_VERSION-main"
  systemctl enable "postgresql@$POSTGRES_VERSION-main"
  sleep 3
  if ! systemctl is-active --quiet "postgresql@$POSTGRES_VERSION-main"; then
    echo "ERROR: PostgreSQL service is not running after startup"
    systemctl status "postgresql@$POSTGRES_VERSION-main" || true
    journalctl -u "postgresql@$POSTGRES_VERSION-main" -n 100 || true
    exit 1
  fi
  # Serial-log marker waited for by consumers' deploy workflows (dev-nexus scans for
  # "PostgreSQL Cluster 15-main"); the same text systemd uses for this unit.
  echo "[  OK  ] Started PostgreSQL Cluster $POSTGRES_VERSION-main."
}
run_step 10 "Start PostgreSQL Service" start_postgres

# ============================================
# Step 12: Enable Extensions
# ============================================
run_step 12 "Enable Extensions" '
  if [[ "$PGVECTOR_ENABLED" == "true" ]] || [[ "$PGVECTOR_ENABLED" == "1" ]]; then
    sudo -u postgres psql -p "$POSTGRES_PORT" -c "CREATE EXTENSION IF NOT EXISTS vector;";
  fi;
  sudo -u postgres psql -p "$POSTGRES_PORT" << SQL
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE EXTENSION IF NOT EXISTS hstore;
SQL
'

# ============================================
# Step 14: Create database and role (idempotent; role has NO password here)
# ============================================
# Safe on a fresh cluster AND on a re-attached cluster that already has them.
# The password is set by postgres-sync-password.service (never by this script), so a
# failing statement can never log it. psql variables quote the identifiers.
create_db_and_role() {
  sudo -u postgres psql -p "$POSTGRES_PORT" -X -v ON_ERROR_STOP=1 -v db_name="$DB_NAME" -v db_user="$DB_USER" <<'EOSQL'
SELECT format('CREATE ROLE %I LOGIN', :'db_user')
 WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'db_user') \gexec
SELECT format('CREATE DATABASE %I', :'db_name')
 WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'db_name') \gexec
ALTER ROLE :"db_user" SET search_path = public;
GRANT CONNECT ON DATABASE :"db_name" TO :"db_user";
GRANT ALL PRIVILEGES ON DATABASE :"db_name" TO :"db_user";
\connect :"db_name"
GRANT USAGE ON SCHEMA public TO :"db_user";
GRANT CREATE ON SCHEMA public TO :"db_user";
EOSQL
}
run_step 14 "Create Database and Role" create_db_and_role

# Set the role password now (also done by the timer). Warn-only: the timer retries.
/usr/local/sbin/postgres-sync-password.sh \
  || echo "[$(date -Iseconds)] WARNING: initial password sync failed; the timer will retry"

# ============================================
# Step 15: Custom init SQL, ONLY for a brand-new cluster
# ============================================
# init_sql seeds an empty database. When an existing cluster was adopted from the data
# disk it must not run again (it is not required to be idempotent).
if [[ -n "$INIT_SQL" ]] && [[ "$INIT_SQL" != "null" ]]; then
  if [[ "$(cat "$SENTINEL_DIR/cluster-origin" 2>/dev/null || echo fresh)" == "reuse" ]]; then
    echo "[$(date -Iseconds)] ===== Step 15: init_sql SKIPPED (existing data adopted from the data disk) ====="
  else
    run_step 15 "Run Custom Init SQL" '
      sudo -u postgres psql -p "$POSTGRES_PORT" -d "$DB_NAME" << SQL
$INIT_SQL
SQL
    '
  fi
fi

# ============================================
# Step 17: Health Checks
# ============================================
health_checks() {
  local out dir
  echo "Health Check 1: version query"
  out="$(sudo -u postgres psql -p "$POSTGRES_PORT" -Atc 'SELECT version()' 2>&1)"
  [[ "$out" == *PostgreSQL* ]] || { echo "ERROR: version query failed: $out"; exit 1; }

  echo "Health Check 2: application database accessible"
  [[ "$(sudo -u postgres psql -p "$POSTGRES_PORT" -d "$DB_NAME" -Atc 'SELECT 1' 2>&1)" == "1" ]] || { echo "ERROR: cannot query $DB_NAME"; exit 1; }

  echo "Health Check 3: application role authenticates with the Secret Manager value"
  if /usr/local/sbin/postgres-sync-password.sh; then
    echo "role $DB_USER accepts the latest secret version"
  else
    echo "WARNING: could not confirm the role password; the timer keeps retrying"
  fi

  if [[ "$PGVECTOR_ENABLED" == "true" ]] || [[ "$PGVECTOR_ENABLED" == "1" ]]; then
    echo "Health Check 4: pgvector"
    [[ "$(sudo -u postgres psql -p "$POSTGRES_PORT" -Atc "SELECT count(*) FROM pg_available_extensions WHERE name = 'vector'")" == "1" ]] \
      || echo "WARNING: pgvector extension is not available"
  fi

  echo "Health Check 5: data directory on the persistent disk"
  dir="$(sudo -u postgres psql -p "$POSTGRES_PORT" -Atc 'SHOW data_directory')"
  [[ "$dir" == "$PG_DATA_DIR" ]] || { echo "ERROR: PostgreSQL NOT using data disk! Current: $dir Expected: $PG_DATA_DIR"; exit 1; }
  mountpoint -q "$MOUNT_POINT" || { echo "ERROR: $MOUNT_POINT is not a mount point"; exit 1; }

  echo "Health Check 6: listening on port $POSTGRES_PORT"
  ss -tln | grep -q ":$POSTGRES_PORT " || { echo "ERROR: PostgreSQL is not listening on port $POSTGRES_PORT"; exit 1; }
}
run_step 17 "Health Checks" health_checks

# ============================================
# Write READY sentinel (always runs, even if script re-run)
# ============================================
echo "[$(date -Iseconds)] Writing READY sentinel..."
echo "READY" > "$SENTINEL_DIR/READY"

echo ""
echo "[$(date -Iseconds)] ================================================================"
echo "[$(date -Iseconds)] PostgreSQL Setup COMPLETED SUCCESSFULLY"
echo "[$(date -Iseconds)]   PostgreSQL Version: $POSTGRES_VERSION  Database: $DB_NAME  User: $DB_USER  Port: $POSTGRES_PORT"
echo "[$(date -Iseconds)]   Data disk: label $DATA_LABEL at $MOUNT_POINT (cluster origin: $(cat "$SENTINEL_DIR/cluster-origin" 2>/dev/null || echo unknown))"
echo "[$(date -Iseconds)]   Log File: $LOG_FILE"
echo "[$(date -Iseconds)] ================================================================"

exit 0
