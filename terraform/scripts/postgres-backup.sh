#!/bin/bash
# =============================================================================
# postgres-backup.sh - on-VM backup, row counts, listing and restore drill
# =============================================================================
# One self-contained file so it can be installed on the VM (cron) AND piped to an
# existing VM that has nothing installed:
#   gcloud compute ssh VM ... --command 'sudo env BACKUP_BUCKET=b DB_NAME=d bash -s -- backup' < postgres-backup.sh
#
#   backup   pg_dump -Fc + globals (roles WITHOUT passwords) + row-count manifest,
#            verified with pg_restore --list, uploaded to gs://BUCKET and re-checked (size, md5)
#   counts   print "schema.table<TAB>exact_count" for DB_NAME (sorted)
#   latest   list the newest backups in the bucket with age
#   check-fresh H  exit non-zero (and print POSTGRES_BACKUP_STALE) unless the newest dump in the
#            bucket is at most H hours old (runbook preflight; usable from any cron/monitor)
#   cron-run run `backup` as cron does; on failure log POSTGRES_BACKUP_FAILED to the journal and
#            the serial console so a log-based alert can match it (docs/SECRETS-OUT-OF-STATE.md)
#   drill    restore the newest (or DUMP_OBJECT) dump into a THROWAWAY database
#            restore_drill_<ts> on this server, compare row counts, record timings, drop it
#
# Env: BACKUP_BUCKET (required except counts), DB_NAME (default postgres), PGPORT (5432),
#      BACKUP_PREFIX (pgbackup), WORK_DIR (default /mnt/postgres-data/backup-work on the DATA disk:
#      the 20 GB boot disk must never hold a dump), DUMP_OBJECT, KEEP_DRILL_DB=1, MAX_AGE_HOURS.
# Uploads use the VM service account (roles/storage.objectCreator + objectViewer) through
# the JSON API: no gcloud CLI needed on the VM. Not a Terraform template: plain `$`.
# =============================================================================
set -euo pipefail
umask 077

DATA_MOUNT="${DATA_MOUNT:-/mnt/postgres-data}"
DB_NAME="${DB_NAME:-postgres}"
PGPORT="${PGPORT:-5432}"
BACKUP_PREFIX="${BACKUP_PREFIX:-pgbackup}"
WORK_DIR="${WORK_DIR:-$DATA_MOUNT/backup-work}"
BUCKET="${BACKUP_BUCKET:-}"

log() { echo "[$(date -u +%FT%TZ)] postgres-backup: $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

as_pg() {
  if [[ "$(id -u)" == "0" ]]; then sudo -u postgres "$@"; else "$@"; fi
}
psql_pg() { as_pg psql -p "$PGPORT" -X -q -At -v ON_ERROR_STOP=1 "$@"; }

gcs_token() {
  curl -fsS -H 'Metadata-Flavor: Google' \
    'http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token' \
    | python3 -c 'import sys,json;print(json.load(sys.stdin)["access_token"])'
}
urlq() { python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1],safe=""))' "$1"; }

gcs_upload() { # file object
  curl -fsS -X POST -H "Authorization: Bearer $(gcs_token)" -H 'Content-Type: application/octet-stream' \
    --data-binary @"$1" \
    "https://storage.googleapis.com/upload/storage/v1/b/$BUCKET/o?uploadType=media&ifGenerationMatch=0&name=$(urlq "$2")" >/dev/null
}
gcs_meta() { # object -> json
  curl -fsS -H "Authorization: Bearer $(gcs_token)" "https://storage.googleapis.com/storage/v1/b/$BUCKET/o/$(urlq "$1")"
}
gcs_download() { # object file
  curl -fsS -H "Authorization: Bearer $(gcs_token)" -o "$2" "https://storage.googleapis.com/storage/v1/b/$BUCKET/o/$(urlq "$1")?alt=media"
}
gcs_list() { # prefix -> json
  curl -fsS -H "Authorization: Bearer $(gcs_token)" "https://storage.googleapis.com/storage/v1/b/$BUCKET/o?prefix=$(urlq "$1")&fields=items(name,size,timeCreated,md5Hash)"
}

row_counts() { # db -> sorted TSV
  psql_pg -d "$1" -F $'\t' -c "
    select format('%I.%I', schemaname, tablename),
           (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', schemaname, tablename), false, true, '')))[1]::text
    from pg_tables
    where schemaname not in ('pg_catalog', 'information_schema')
    order by 1" | LC_ALL=C sort
}

need_bucket() { [[ -n "$BUCKET" ]] || die "BACKUP_BUCKET is required"; }

free_kb() { df -Pk "$1" | awk 'NR==2{print $4}'; }
total_kb() { df -Pk "$1" | awk 'NR==2{print $2}'; }

# The work dir shares the disk with the database: after writing NEED_KB more, at least 20% of the
# filesystem must stay free, or the database itself could run out of space. Returns non-zero if not.
floor_ok() { # dir need_kb
  local free total
  free="$(free_kb "$1")"; total="$(total_kb "$1")"
  [[ $(( free - $2 )) -ge $(( total / 5 )) ]]
}

# Orphans of a SIGKILL, OOM or reboot mid-run: private temp dirs older than 24h. Only direct
# children of WORK_DIR named pgbackup.* / pgdrill.*, and only real directories (-type d does not
# match, and find does not follow, symlinks).
sweep_orphans() {
  [[ -n "$WORK_DIR" && "$WORK_DIR" != "/" && -d "$WORK_DIR" ]] || return 0
  find "$WORK_DIR" -mindepth 1 -maxdepth 1 -type d \( -name 'pgbackup.*' -o -name 'pgdrill.*' \) -mmin +1440 \
    -exec rm -rf -- {} + 2>/dev/null || true
}

# Work directory for dumps: on the data disk, 0700, owned by postgres. Refuses to fall back to the
# boot disk (default location only: an explicit WORK_DIR is the caller's decision).
prepare_work_dir() {
  if [[ "$WORK_DIR" == "$DATA_MOUNT/backup-work" ]] && ! mountpoint -q "$DATA_MOUNT"; then
    die "$DATA_MOUNT is not a mount point: refusing to write a dump to the boot disk (set WORK_DIR to override)"
  fi
  mkdir -p "$WORK_DIR"
  if [[ "$(id -u)" == "0" ]]; then chown postgres:postgres "$WORK_DIR"; fi
  chmod 0700 "$WORK_DIR"
  sweep_orphans
}

# Private temp dir inside WORK_DIR, readable only by postgres (and root).
private_tmpdir() { # prefix
  local d
  prepare_work_dir
  d="$(mktemp -d "$WORK_DIR/$1.XXXXXX")"
  if [[ "$(id -u)" == "0" ]]; then chown postgres:postgres "$d"; fi
  chmod 0700 "$d"
  echo "$d"
}

cmd_backup() {
  need_bucket
  local ts base dir size_bytes
  ts="$(date -u +%Y-%m-%dT%H-%M-%SZ)"
  base="${BACKUP_PREFIX}_${DB_NAME}_${ts}"
  size_bytes="$(psql_pg -d "$DB_NAME" -c "select pg_database_size(current_database())")"
  prepare_work_dir
  [[ "$(free_kb "$WORK_DIR")" -gt $(( size_bytes / 1024 * 2 )) ]] || die "not enough free space in $WORK_DIR for a dump of ~$size_bytes bytes (the data disk also holds the database; need ~2x)"
  floor_ok "$WORK_DIR" $(( size_bytes / 1024 )) || die "a ${size_bytes}-byte dump would leave less than 20% of the filesystem under $WORK_DIR free (the database shares it): skipping this backup. Free space or grow the disk"
  dir="$(private_tmpdir pgbackup)"
  # shellcheck disable=SC2064  # expand now: $dir is function-scoped by the time the trap fires
  trap "rm -rf '$dir'" EXIT
  log "dumping $DB_NAME (db size $size_bytes bytes) to $dir"
  as_pg pg_dump -p "$PGPORT" -Fc -d "$DB_NAME" > "$dir/$base.dump"
  as_pg pg_dumpall -p "$PGPORT" --globals-only --no-role-passwords > "$dir/$base.globals.sql"
  row_counts "$DB_NAME" > "$dir/$base.counts.tsv"
  pg_restore --list "$dir/$base.dump" > /dev/null || die "pg_restore --list rejected the dump"
  [[ -s "$dir/$base.counts.tsv" ]] || log "WARNING: row-count manifest is empty (database has no user tables)"
  local f local_md5 local_size remote
  for f in "$base.dump" "$base.globals.sql" "$base.counts.tsv"; do
    gcs_upload "$dir/$f" "$f"
    remote="$(gcs_meta "$f")"
    local_size="$(stat -c %s "$dir/$f")"
    local_md5="$(openssl md5 -binary "$dir/$f" | base64)"
    python3 - "$remote" "$local_size" "$local_md5" "$f" <<'PY' || die "upload verification failed for $f"
import json, sys
m = json.loads(sys.argv[1])
ok = int(m["size"]) == int(sys.argv[2]) and m.get("md5Hash") == sys.argv[3]
sys.exit(0 if ok else 1)
PY
    echo "gs://$BUCKET/$f"
  done
  echo "BACKUP_OK gs://$BUCKET/$base.dump"
}

cmd_counts() { row_counts "$DB_NAME"; }

cmd_latest() {
  need_bucket
  gcs_list "${BACKUP_PREFIX}_${DB_NAME}_" | python3 -c '
import datetime, json, sys
items = [i for i in json.load(sys.stdin).get("items", []) if i["name"].endswith(".dump")]
items.sort(key=lambda i: i["timeCreated"], reverse=True)
now = datetime.datetime.now(datetime.timezone.utc)
for i in items[:10]:
    t = datetime.datetime.fromisoformat(i["timeCreated"].replace("Z", "+00:00"))
    print("%s\t%s bytes\t%s\tage_hours=%.1f" % (i["name"], i["size"], i["timeCreated"], (now - t).total_seconds() / 3600))
if not items:
    sys.exit("no backups found")
max_age = float(sys.argv[1]) if len(sys.argv) > 1 and sys.argv[1] else None
if max_age is not None:
    t = datetime.datetime.fromisoformat(items[0]["timeCreated"].replace("Z", "+00:00"))
    if (now - t).total_seconds() / 3600 > max_age:
        sys.exit("newest backup is older than %s hours" % max_age)
' "${MAX_AGE_HOURS:-}"
}

# Newest dump must be at most MAX hours old. Exit 1 with a greppable marker otherwise.
cmd_check_fresh() {
  local max="${1:-${MAX_AGE_HOURS:-}}"
  [[ "$max" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "usage: postgres-backup.sh check-fresh MAX_AGE_HOURS (a number)"
  if MAX_AGE_HOURS="$max" cmd_latest; then
    echo "BACKUP_FRESH_OK newest dump is at most $max hours old"
  else
    echo "POSTGRES_BACKUP_STALE no dump newer than $max hours in gs://$BUCKET (prefix ${BACKUP_PREFIX}_${DB_NAME}_)" >&2
    return 1
  fi
}

# What cron runs. A re-exec (not a subshell) so `set -e` stays in force inside `backup`.
# On failure: one marker line to the journal (priority crit) and to the serial console, which is
# what a log-based alert matches. Exit status is passed through.
cmd_cron_run() {
  local rc=0 msg
  bash "${BASH_SOURCE[0]}" backup || rc=$?
  if [[ "$rc" != 0 ]]; then
    msg="POSTGRES_BACKUP_FAILED db=$DB_NAME bucket=${BUCKET:-unset} exit=$rc host=$(hostname) time=$(date -u +%FT%TZ)"
    echo "$msg" >&2
    logger -p user.crit -t postgres-backup "$msg" 2>/dev/null || true
    { echo "$msg" > /dev/ttyS0; } 2>/dev/null || true
  fi
  return "$rc"
}

cmd_drill() {
  need_bucket
  local obj base dir drill t0 t1 t2 t3 size
  obj="${DUMP_OBJECT:-}"
  if [[ -z "$obj" ]]; then
    obj="$(gcs_list "${BACKUP_PREFIX}_${DB_NAME}_" | python3 -c '
import json, sys
items = [i for i in json.load(sys.stdin).get("items", []) if i["name"].endswith(".dump")]
items.sort(key=lambda i: i["timeCreated"])
print(items[-1]["name"] if items else "")')"
  fi
  [[ -n "$obj" ]] || die "no dump found (prefix ${BACKUP_PREFIX}_${DB_NAME}_)"
  base="${obj%.dump}"
  drill="restore_drill_$(date -u +%Y%m%dT%H%M%SZ)"
  [[ "$drill" =~ ^restore_drill_[0-9TZ]+$ ]] || die "internal: bad drill db name"
  size="$(gcs_meta "$obj" | python3 -c 'import json,sys;print(json.load(sys.stdin)["size"])')"
  prepare_work_dir
  # The work dir and the data directory are normally the same disk: the downloaded dump (1x) and
  # the throwaway restore (~6x) must fit together.
  [[ "$(free_kb "$WORK_DIR")" -gt $(( size * 2 / 1024 )) ]] || die "not enough free space in $WORK_DIR for the dump"
  [[ "$(free_kb "$(as_pg psql -p "$PGPORT" -X -At -c 'show data_directory')")" -gt $(( size * 8 / 1024 )) ]] || die "not enough free space on the data disk for a throwaway restore (needs ~8x dump size); run the drill on a scratch instance instead"
  floor_ok "$WORK_DIR" $(( size * 8 / 1024 )) || die "the throwaway restore would leave less than 20% of the filesystem free (the database shares it); run the drill on a scratch instance instead"
  dir="$(private_tmpdir pgdrill)"
  # shellcheck disable=SC2064  # expand now: $dir is function-scoped by the time the trap fires
  trap "rm -rf '$dir'" EXIT
  log "drill: restoring $obj ($size bytes) into throwaway database $drill"
  t0=$(date +%s)
  gcs_download "$obj" "$dir/x.dump"
  gcs_download "$base.counts.tsv" "$dir/expected.tsv"
  t1=$(date +%s)
  # The dump stays private: the dir is 0700 and the files are owned by postgres (which runs
  # pg_restore); nothing is made world-readable.
  if [[ "$(id -u)" == "0" ]]; then chown postgres:postgres "$dir"/*; fi
  chmod 0600 "$dir"/*
  as_pg createdb -p "$PGPORT" "$drill"
  as_pg pg_restore -p "$PGPORT" --exit-on-error --no-owner -j 2 -d "$drill" "$dir/x.dump"
  t2=$(date +%s)
  row_counts "$drill" > "$dir/restored.tsv"
  t3=$(date +%s)
  local verdict=PASS
  if diff -u "$dir/expected.tsv" "$dir/restored.tsv"; then
    log "row counts of restored copy == manifest taken at backup time"
  else
    verdict=FAIL
  fi
  if psql_pg -d "$DB_NAME" -c "select 1" >/dev/null 2>&1; then
    row_counts "$DB_NAME" > "$dir/live.tsv"
    if ! diff -q "$dir/live.tsv" "$dir/restored.tsv" >/dev/null; then
      log "INFO: live $DB_NAME differs from the restored copy (expected if writers ran since the backup):"
      diff -u "$dir/restored.tsv" "$dir/live.tsv" | head -40 >&2 || true
    fi
  fi
  if [[ "${KEEP_DRILL_DB:-0}" != "1" ]]; then
    as_pg dropdb -p "$PGPORT" "$drill"   # name validated above: only ever a throwaway restore_drill_* database
  else
    log "keeping $drill (KEEP_DRILL_DB=1): drop it by hand"
  fi
  printf 'DRILL_RESULT verdict=%s dump=%s dump_bytes=%s download_s=%s restore_s=%s counts_s=%s total_s=%s tables=%s\n' \
    "$verdict" "$obj" "$size" "$((t1 - t0))" "$((t2 - t1))" "$((t3 - t2))" "$((t3 - t0))" "$(wc -l < "$dir/restored.tsv")" \
    | tee -a /var/log/postgres-restore-drill.log 2>/dev/null || true
  [[ "$verdict" == PASS ]]
}

case "${1:-backup}" in
  backup) cmd_backup ;;
  counts) cmd_counts ;;
  latest) cmd_latest ;;
  check-fresh) shift; cmd_check_fresh "$@" ;;
  cron-run) cmd_cron_run ;;
  drill) cmd_drill ;;
  *) die "usage: postgres-backup.sh backup|counts|latest|check-fresh MAX_AGE_HOURS|cron-run|drill" ;;
esac
