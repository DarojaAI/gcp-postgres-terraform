#!/bin/bash
# =============================================================================
# pg-replacement.sh - owner-run helper for a PLANNED Postgres VM replacement
# =============================================================================
# Runs on the OWNER's machine (or a main-only workflow) with the owner's gcloud
# credentials. Nothing here is run by CI; CI only tests it with DRY_RUN=1.
#
#   PROJECT=p ZONE=us-central1-b INSTANCE=rag-pg-prod BUCKET=rag-postgres-backups \
#   DB_NAME=mlflow scripts/pg-replacement.sh <command>
#
# Commands (in runbook order):
#   preflight   read-only checks: data disk is not auto-delete, disk label/layout, hand-edited
#               /etc/postgresql files, recent snapshots, newest backup
#   snapshot    CHECKPOINT, then an on-demand snapshot of the data disk; waits for READY
#   backup      on-demand pg_dump + globals + row-count manifest to the backup bucket
#               (pipes terraform/scripts/postgres-backup.sh to the VM; nothing is installed)
#   latest      newest backups in the bucket with age (daily-backup confirmation)
#   fresh       fail unless the newest dump is at most MAX_AGE_HOURS (default 26) old (part of preflight)
#   counts F    exact row counts of DB_NAME into local file F (save before AND after)
#   drill       restore the newest dump into a THROWAWAY database on the VM, compare counts, time it
#   verify F    after the replacement: boot flags, disk label, cluster reuse, sync timer, role login
#               with the Secret Manager value, row counts vs file F from `counts`
#
# Env: PROJECT ZONE INSTANCE BUCKET DB_NAME (required); DISK (default INSTANCE-data), PGPORT (5432),
#      BACKUP_PREFIX (pgbackup), IAP=1 to tunnel through IAP, DRY_RUN=1 to print instead of run.
# =============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_SCRIPT="$HERE/../terraform/scripts/postgres-backup.sh"

: "${PROJECT:?set PROJECT}" "${ZONE:?set ZONE}" "${INSTANCE:?set INSTANCE}" "${DB_NAME:?set DB_NAME}"
BUCKET="${BUCKET:-}"
DISK="${DISK:-${INSTANCE}-data}"
PGPORT="${PGPORT:-5432}"
BACKUP_PREFIX="${BACKUP_PREFIX:-pgbackup}"
DRY_RUN="${DRY_RUN:-0}"
DEV=/dev/disk/by-id/google-postgres-data

say() { echo "== $*" >&2; }
die() { echo "ERROR: $*" >&2; exit 1; }

run() { # print, and execute unless DRY_RUN
  if [[ "$DRY_RUN" == "1" ]]; then printf 'DRY-RUN:'; printf ' %q' "$@"; printf '\n'; else "$@"; fi
}

ssh_cmd() { # remote command string; stdin passes through
  local iap=()
  [[ "${IAP:-0}" == "1" ]] && iap=(--tunnel-through-iap)
  run gcloud compute ssh "$INSTANCE" --zone "$ZONE" --project "$PROJECT" "${iap[@]}" --command "$1"
}

remote_backup_env() { echo "sudo env BACKUP_BUCKET=$BUCKET DB_NAME=$DB_NAME PGPORT=$PGPORT BACKUP_PREFIX=$BACKUP_PREFIX bash -s --"; }
need_bucket() { [[ -n "$BUCKET" ]] || die "set BUCKET (terraform output backup_bucket_name)"; }

cmd_preflight() {
  say "1/5 data disk must NOT be auto-deleted with the instance"
  run gcloud compute instances describe "$INSTANCE" --zone "$ZONE" --project "$PROJECT" \
    --format='table(disks[].deviceName,disks[].autoDelete,disks[].boot)'
  if [[ "$DRY_RUN" != "1" ]]; then
    gcloud compute instances describe "$INSTANCE" --zone "$ZONE" --project "$PROJECT" --format=json | python3 -c '
import json, sys
d = [x for x in json.load(sys.stdin)["disks"] if x.get("deviceName") == "postgres-data"]
if len(d) != 1: sys.exit("FAIL: no attached disk with deviceName postgres-data")
if d[0].get("autoDelete"): sys.exit("FAIL: data disk has autoDelete=true: it would be deleted with the VM. STOP.")
print("ok: postgres-data autoDelete=false")'
  fi
  say "2/5 disk status and recent snapshots"
  run gcloud compute disks describe "$DISK" --zone "$ZONE" --project "$PROJECT" --format='value(name,status,sizeGb,type)'
  run gcloud compute snapshots list --project "$PROJECT" --filter="sourceDisk~$DISK" --sort-by=~creationTimestamp --limit=5 \
    --format='table(name,status,creationTimestamp,storageBytes)'
  say "3/5 on-VM layout (expect TYPE=ext4, no LABEL before v5; PG_VERSION present)"
  ssh_cmd "sudo blkid -o export $DEV; echo; cat /mnt/postgres-data/pg_data/PG_VERSION; sudo -u postgres psql -p $PGPORT -Atc 'show data_directory'; sudo -u postgres psql -p $PGPORT -Atc 'select version()'"
  say "4/5 hand-edited cluster config (NOT carried over: /etc lives on the boot disk). Files listed were changed after setup:"
  ssh_cmd "sudo find /etc/postgresql -type f -newer /var/lib/postgres-setup/step-9-done 2>/dev/null; echo '(end of list)'; sudo grep -A14 'EAI Custom Configuration' /etc/postgresql/*/main/postgresql.conf"
  say "5/5 newest backups, and freshness (newest dump must be at most ${MAX_AGE_HOURS:-26} hours old)"
  cmd_latest
  if ! cmd_fresh; then
    echo "FAIL: no fresh dump in gs://$BUCKET. Take one with '$0 backup' (old VMs have no daily cron), then run preflight again." >&2
    return 1
  fi
}

cmd_snapshot() {
  local name
  name="${DISK}-pre-replace-$(date -u +%Y%m%d-%H%M%S)"
  say "CHECKPOINT so crash recovery on the snapshot is short"
  ssh_cmd "sudo -u postgres psql -p $PGPORT -qc CHECKPOINT"
  say "snapshot $name"
  run gcloud compute disks snapshot "$DISK" --zone "$ZONE" --project "$PROJECT" --snapshot-names "$name" \
    --description "pre-replacement snapshot of $DISK" --labels purpose=pre-replacement
  say "must report READY"
  run gcloud compute snapshots describe "$name" --project "$PROJECT" --format='value(name,status,diskSizeGb,storageBytes,creationTimestamp)'
  echo "SNAPSHOT_NAME=$name"
}

cmd_backup() {
  need_bucket
  [[ -f "$BACKUP_SCRIPT" ]] || die "missing $BACKUP_SCRIPT"
  say "pg_dump -> gs://$BUCKET (script piped over ssh; prints BACKUP_OK and the object names)"
  if [[ "$DRY_RUN" == "1" ]]; then
    echo "DRY-RUN: gcloud compute ssh $INSTANCE ... --command '$(remote_backup_env) backup' < $BACKUP_SCRIPT"
  else
    ssh_cmd "$(remote_backup_env) backup" < "$BACKUP_SCRIPT"
  fi
}

cmd_latest() {
  need_bucket
  say "newest dumps for $DB_NAME (daily backups exist iff the newest is < ~26h old)"
  run gcloud storage ls -l "gs://$BUCKET/${BACKUP_PREFIX}_${DB_NAME}_*.dump"
}

cmd_fresh() { # check-fresh MAX_AGE_HOURS on the VM (script piped over ssh): non-zero if the newest dump is older
  need_bucket
  local max="${MAX_AGE_HOURS:-26}"
  if [[ "$DRY_RUN" == "1" ]]; then
    echo "DRY-RUN: gcloud compute ssh $INSTANCE ... --command '$(remote_backup_env) check-fresh $max' < $BACKUP_SCRIPT"
  else
    ssh_cmd "$(remote_backup_env) check-fresh $max" < "$BACKUP_SCRIPT"
  fi
}

cmd_counts() {
  local out="${1:?usage: counts OUTFILE}"
  say "exact row counts of $DB_NAME -> $out"
  if [[ "$DRY_RUN" == "1" ]]; then
    echo "DRY-RUN: gcloud compute ssh $INSTANCE ... --command '$(remote_backup_env) counts' < $BACKUP_SCRIPT > $out"
  else
    ssh_cmd "$(remote_backup_env) counts" < "$BACKUP_SCRIPT" > "$out"
    wc -l "$out" >&2
  fi
}

cmd_drill() {
  need_bucket
  say "restore drill into a throwaway database (dropped afterwards); record the DRILL_RESULT line"
  if [[ "$DRY_RUN" == "1" ]]; then
    echo "DRY-RUN: gcloud compute ssh $INSTANCE ... --command '$(remote_backup_env) drill' < $BACKUP_SCRIPT"
  else
    ssh_cmd "$(remote_backup_env) drill" < "$BACKUP_SCRIPT"
  fi
}

cmd_verify() {
  local before="${1:?usage: verify COUNTS_FILE_FROM_BEFORE}" after
  say "boot result, disk guard decisions, label, cluster origin"
  ssh_cmd "cat /var/lib/postgres-setup/READY; cat /var/lib/postgres-setup/cluster-origin; grep -h 'disk-guard' /var/log/postgres-setup.log | tail -5; sudo blkid -o value -s LABEL $DEV; pg_lsclusters"
  say "sync timer active and role authenticates with the Secret Manager value"
  ssh_cmd "systemctl is-active postgres-sync-password.timer && sudo /usr/local/sbin/postgres-sync-password.sh && echo ROLE_LOGIN_OK"
  say "row counts vs $before"
  if [[ "$DRY_RUN" == "1" ]]; then
    echo "DRY-RUN: ssh ... '/opt/postgres-backup/backup.sh counts' | diff $before -"
    return 0
  fi
  after="$(mktemp)"
  ssh_cmd "sudo env DB_NAME=$DB_NAME PGPORT=$PGPORT /opt/postgres-backup/backup.sh counts" > "$after"
  if diff -u "$before" "$after"; then echo "ROW_COUNTS_MATCH"; else rm -f "$after"; die "row counts differ from $before"; fi
  rm -f "$after"
}

case "${1:-}" in
  preflight) cmd_preflight ;;
  snapshot) cmd_snapshot ;;
  backup) cmd_backup ;;
  latest) cmd_latest ;;
  fresh) cmd_fresh ;;
  counts) shift; cmd_counts "$@" ;;
  drill) cmd_drill ;;
  verify) shift; cmd_verify "$@" ;;
  *) sed -n '2,26p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
