#!/usr/bin/env bats
# Disk-guard logic of terraform/scripts/disk_guard.sh against REAL ext4 images
# (sparse files; blkid/mkfs.ext4/e2label/debugfs are the real tools). Only `mount`,
# `umount` and `mountpoint` are stubbed, so no root or loop devices are needed.
# The load-bearing assertions: a disk that already has a filesystem is NEVER passed to mkfs.

setup() {
  LIB="$BATS_TEST_DIRNAME/../../terraform/scripts/disk_guard.sh"
  T="$BATS_TEST_TMPDIR"
  IMG="$T/disk.img"
  MP="$T/mnt"
  export PG_DISK_ALLOW_FILE=1 PG_FSTAB="$T/fstab" PG_DISK_WAIT_SECONDS=2 PG_DISK_POLL_SECONDS=1 UDEVADM=true
  : > "$PG_FSTAB"
  mkdir -p "$T/bin"

  # mkfs stub that records the call, then really formats (so "blank disk" tests still work)
  cat > "$T/bin/mkfs" <<STUB
#!/bin/bash
echo "\$*" >> "$T/mkfs.calls"
exec mkfs.ext4 "\$@"
STUB
  # mount stub: read-only probe mounts extract pg_data/PG_VERSION with debugfs; real mounts just drop a marker
  cat > "$T/bin/mount" <<STUB
#!/bin/bash
if [[ "\$1" == "-o" && "\$2" == "ro,noload" ]]; then
  mkdir -p "\$4/pg_data"
  debugfs -R "dump /pg_data/PG_VERSION \$4/pg_data/PG_VERSION" "\$3" >/dev/null 2>&1
  [[ -s "\$4/pg_data/PG_VERSION" ]] || rm -rf "\$4/pg_data"
  exit 0
fi
echo "\$*" >> "$T/mount.calls"
mkdir -p "$MP"; touch "$MP/.mounted"
STUB
  printf '#!/bin/bash\nexit 0\n' > "$T/bin/umount"
  printf '#!/bin/bash\n[[ -e "$2/.mounted" ]]\n' > "$T/bin/mountpoint"
  chmod +x "$T/bin/"*
  export MKFS="$T/bin/mkfs" MOUNT="$T/bin/mount" UMOUNT="$T/bin/umount" MOUNTPOINT_CMD="$T/bin/mountpoint"
  # shellcheck disable=SC1090
  source "$LIB"
}

new_img() { truncate -s 64M "$IMG"; }
sum() { sha256sum "$IMG" | cut -d' ' -f1; }
mkfs_called() { [[ -s "$T/mkfs.calls" ]]; }

@test "blank disk: formatted ext4 with label and mounted by label" {
  new_img
  run pg_disk_prepare "$IMG" pgdata "$MP"
  [ "$status" -eq 0 ]
  mkfs_called
  [ "$(blkid -p -o value -s LABEL "$IMG")" = "pgdata" ]
  grep -q "^LABEL=pgdata $MP ext4 defaults,nofail" "$PG_FSTAB"
  [ -e "$MP/.mounted" ]
}

@test "labelled ext4 disk with data: reused byte-for-byte, mkfs never called" {
  new_img
  mkfs.ext4 -q -F -L pgdata "$IMG"
  before="$(sum)"
  run pg_disk_prepare "$IMG" pgdata "$MP"
  [ "$status" -eq 0 ]
  ! mkfs_called
  [ "$(sum)" = "$before" ]
}

@test "pre-v5 disk (unlabelled ext4 holding pg_data/PG_VERSION): adopted by adding the label only" {
  new_img
  mkdir -p "$T/seed/pg_data" && echo 15 > "$T/seed/pg_data/PG_VERSION" && head -c 100000 /dev/urandom > "$T/seed/pg_data/base"
  mkfs.ext4 -q -F -d "$T/seed" "$IMG"
  [ -z "$(blkid -p -o value -s LABEL "$IMG")" ]
  run pg_disk_prepare "$IMG" pgdata "$MP"
  [ "$status" -eq 0 ]
  ! mkfs_called
  [ "$(blkid -p -o value -s LABEL "$IMG")" = "pgdata" ]
  # data still there and identical
  debugfs -R "dump /pg_data/base $T/base.out" "$IMG" >/dev/null 2>&1
  cmp "$T/seed/pg_data/base" "$T/base.out"
}

@test "unlabelled ext4 WITHOUT pg_data/PG_VERSION: refuse (3), disk untouched" {
  new_img
  mkdir -p "$T/seed" && echo hello > "$T/seed/precious.txt"
  mkfs.ext4 -q -F -d "$T/seed" "$IMG"
  before="$(sum)"
  run pg_disk_prepare "$IMG" pgdata "$MP"
  [ "$status" -eq 3 ]
  [[ "$output" == *REFUSING* ]]
  ! mkfs_called
  [ "$(sum)" = "$before" ]
  [ ! -s "$PG_FSTAB" ]
}

@test "ext4 with a different label: refuse (3), disk untouched" {
  new_img
  mkfs.ext4 -q -F -L somethingelse "$IMG"
  before="$(sum)"
  run pg_disk_prepare "$IMG" pgdata "$MP"
  [ "$status" -eq 3 ]
  ! mkfs_called
  [ "$(sum)" = "$before" ]
}

@test "non-ext4 filesystem (ext2): refuse (3), disk untouched" {
  new_img
  mke2fs -q -t ext2 -F -L pgdata "$IMG"
  before="$(sum)"
  run pg_disk_prepare "$IMG" pgdata "$MP"
  [ "$status" -eq 3 ]
  ! mkfs_called
  [ "$(sum)" = "$before" ]
}

@test "no filesystem signature but non-blank contents: refuse (3), mkfs never called" {
  new_img
  head -c 4096 /dev/urandom | dd of="$IMG" conv=notrunc 2>/dev/null
  before="$(sum)"
  run pg_disk_prepare "$IMG" pgdata "$MP"
  [ "$status" -eq 3 ]
  ! mkfs_called
  [ "$(sum)" = "$before" ]
}

@test "partition table present: refuse (3)" {
  new_img
  python3 - "$IMG" <<'PY'
import struct, sys
with open(sys.argv[1], "r+b") as f:
    mbr = bytearray(512)
    mbr[446:462] = struct.pack("<B3sB3sII", 0x80, b"\x00\x02\x00", 0x83, b"\xff\xff\xff", 2048, 100000)
    mbr[510:512] = b"\x55\xaa"
    f.write(mbr)
PY
  [ -n "$(blkid -p -o value -s PTTYPE "$IMG")" ] || skip "blkid does not detect the synthetic MBR here"
  run pg_disk_prepare "$IMG" pgdata "$MP"
  [ "$status" -eq 3 ]
  ! mkfs_called
}

@test "missing device: refuse (3)" {
  run pg_disk_prepare "$T/does-not-exist" pgdata "$MP"
  [ "$status" -eq 3 ]
  [[ "$output" == *"does not exist"* ]]
}

@test "device that appears during the bounded wait is used (and formatted only if blank)" {
  new_img
  mv "$IMG" "$T/late.img"
  ( sleep 1; mv "$T/late.img" "$IMG" ) &
  PG_DISK_WAIT_SECONDS=10 run pg_disk_prepare "$IMG" pgdata "$MP"
  wait
  [ "$status" -eq 0 ]
  [[ "$output" == *"waiting for udev"* ]]
}

@test "device that never appears: refuse (3) after the bounded wait, nothing formatted" {
  start=$SECONDS
  run pg_disk_prepare "$T/never" pgdata "$MP"
  [ "$status" -eq 3 ]
  [[ "$output" == *"after waiting"* ]]
  [ $((SECONDS - start)) -ge 2 ]
  ! mkfs_called
}

@test "second run after a successful one is a no-op (no second mkfs, single fstab line)" {
  new_img
  pg_disk_prepare "$IMG" pgdata "$MP"
  : > "$T/mkfs.calls"
  run pg_disk_prepare "$IMG" pgdata "$MP"
  [ "$status" -eq 0 ]
  [ "$(wc -c < "$T/mkfs.calls")" -eq 0 ]
  [ "$(grep -c "$MP" "$PG_FSTAB")" -eq 1 ]
}

@test "pg_data_state: fresh / reuse / version-mismatch / foreign" {
  d="$T/pg"
  [ "$(pg_data_state "$d" 15)" = fresh ]
  mkdir -p "$d"; [ "$(pg_data_state "$d" 15)" = fresh ]
  echo 15 > "$d/PG_VERSION"; [ "$(pg_data_state "$d" 15)" = reuse ]
  [ "$(pg_data_state "$d" 16)" = version-mismatch ]
  rm "$d/PG_VERSION"; touch "$d/stray"; [ "$(pg_data_state "$d" 15)" = foreign ]
}

@test "rendered startup script: no mkfs outside the guard, password never handled, sync installed before step 1" {
  python3 "$BATS_TEST_DIRNAME/render_init.py" "$T/init.sh"
  bash -n "$T/init.sh"
  # the init script never calls mkfs itself (only the guarded library does); comments excepted
  run bash -c "grep -n 'mkfs' '$BATS_TEST_DIRNAME/../../terraform/scripts/postgres_init.sh' | grep -v -E '^[0-9]+:[[:space:]]*#' || true"
  [ -z "$output" ]
  ! grep -qE 'DB_PASSWORD="|DB_PASSWORD=.\$|PASSWORD '"'"'\$' "$T/init.sh"
  sync_line="$(grep -n '^install_password_sync$' "$T/init.sh" | cut -d: -f1)"
  step1_line="$(grep -n '^run_step 1 ' "$T/init.sh" | cut -d: -f1)"
  [ "$sync_line" -lt "$step1_line" ]
  grep -q 'Started PostgreSQL Cluster \$POSTGRES_VERSION-main' "$T/init.sh"
}

@test "pg-replacement.sh dry-run prints the documented gcloud commands and never executes them" {
  export PROJECT=p ZONE=us-central1-b INSTANCE=pg-1 DB_NAME=mlflow BUCKET=bkt DRY_RUN=1
  run "$BATS_TEST_DIRNAME/../../scripts/pg-replacement.sh" snapshot
  [ "$status" -eq 0 ]
  [[ "$output" == *"gcloud compute disks snapshot pg-1-data"* ]]
  [[ "$output" == *"--snapshot-names pg-1-data-pre-replace-"* ]]
  run "$BATS_TEST_DIRNAME/../../scripts/pg-replacement.sh" backup
  [ "$status" -eq 0 ]
  [[ "$output" == *"BACKUP_BUCKET=bkt DB_NAME=mlflow"* && "$output" == *"postgres-backup.sh"* ]]
  run "$BATS_TEST_DIRNAME/../../scripts/pg-replacement.sh" latest
  [[ "$output" == *"gcloud storage ls -l gs://bkt/pgbackup_mlflow_"* ]]
  run "$BATS_TEST_DIRNAME/../../scripts/pg-replacement.sh" bogus
  [ "$status" -eq 2 ]
}

# ---- pg_initdb_marker_state ---------------------------------------------------------------

@test "initdb marker: none without a marker, even for a populated directory" {
  d="$T/pg"; mkdir -p "$d/base/16384"; touch "$d/PG_VERSION"
  [ "$(pg_initdb_marker_state "$d" "$T/marker")" = none ]
}

@test "initdb marker: empty when the marker exists and the directory is missing or empty" {
  touch "$T/marker"
  [ "$(pg_initdb_marker_state "$T/pg" "$T/marker")" = empty ]
  mkdir "$T/pg"; [ "$(pg_initdb_marker_state "$T/pg" "$T/marker")" = empty ]
}

@test "initdb marker: partial only for what initdb creates" {
  touch "$T/marker"; d="$T/pg"
  mkdir -p "$d/base/1" "$d/global" "$d/pg_wal"; echo 15 > "$d/PG_VERSION"; touch "$d/postgresql.conf"
  [ "$(pg_initdb_marker_state "$d" "$T/marker")" = partial ]
  mkdir -p "$d/base/4" "$d/base/5"
  [ "$(pg_initdb_marker_state "$d" "$T/marker")" = partial ]
}

@test "initdb marker: foreign for a user database, an unknown file or a started server" {
  touch "$T/marker"; d="$T/pg"
  mkdir -p "$d/base/1"; echo 15 > "$d/PG_VERSION"
  mkdir "$d/base/16384"
  [ "$(pg_initdb_marker_state "$d" "$T/marker")" = foreign ]
  rmdir "$d/base/16384"; touch "$d/precious.txt"
  [ "$(pg_initdb_marker_state "$d" "$T/marker")" = foreign ]
  rm "$d/precious.txt"; touch "$d/postmaster.pid"
  [ "$(pg_initdb_marker_state "$d" "$T/marker")" = foreign ]
}

# Hardening: a bare initdb must be told apart from a real cluster whose data sits in base/5.

bare_initdb() { # DIR : what initdb leaves (one WAL segment, template databases only)
  mkdir -p "$1/base/1" "$1/base/4" "$1/base/5" "$1/global" "$1/pg_wal/archive_status"
  echo 15 > "$1/PG_VERSION"; touch "$1/global/pg_control" "$1/pg_wal/000000010000000000000001"
}

@test "initdb marker: a bare initdb is partial; postmaster.opts, a second WAL segment or a WAL history file make it foreign" {
  touch "$T/marker"; d="$T/pg"; bare_initdb "$d"
  [ "$(pg_initdb_marker_state "$d" "$T/marker")" = partial ]
  touch "$d/postmaster.opts"
  [ "$(pg_initdb_marker_state "$d" "$T/marker")" = foreign ]
  rm "$d/postmaster.opts"
  touch "$d/pg_wal/000000010000000000000002"
  [ "$(pg_initdb_marker_state "$d" "$T/marker")" = foreign ]
  rm "$d/pg_wal/000000010000000000000002"; touch "$d/pg_wal/00000002.history"
  [ "$(pg_initdb_marker_state "$d" "$T/marker")" = foreign ]
}

fake_controldata() { # STATE CHECKPOINT_LOCATION
  cat > "$T/pg_controldata" <<STUB
#!/bin/bash
echo "Database cluster state:               $1"
echo "Latest checkpoint location:           $2"
echo "Bytes per WAL segment:                16777216"
STUB
  chmod +x "$T/pg_controldata"; export PG_CONTROLDATA="$T/pg_controldata"
}

@test "initdb marker: pg_controldata - shut down at the initdb checkpoint is partial; any other state or a later checkpoint is foreign" {
  touch "$T/marker"; d="$T/pg"; bare_initdb "$d"
  fake_controldata "shut down" "0/1B2C3D8"
  [ "$(pg_initdb_marker_state "$d" "$T/marker")" = partial ]
  fake_controldata "in production" "0/1B2C3D8"
  [ "$(pg_initdb_marker_state "$d" "$T/marker")" = foreign ]
  fake_controldata "shut down" "0/3000028"
  [ "$(pg_initdb_marker_state "$d" "$T/marker")" = foreign ]
  fake_controldata "shut down" "1/1000028"
  [ "$(pg_initdb_marker_state "$d" "$T/marker")" = foreign ]
  unset PG_CONTROLDATA   # not available: the check is skipped, the other checks still apply
  [ "$(pg_initdb_marker_state "$d" "$T/marker")" = partial ]
}

@test "initdb marker: marker older than this boot AND the cluster was ever started is foreign" {
  touch "$T/marker"; d="$T/pg"; bare_initdb "$d"
  export PG_BTIME=$(( $(date +%s) + 100 ))   # boot is after the marker
  [ "$(pg_initdb_marker_state "$d" "$T/marker")" = partial ]   # never started: still a bare initdb
  touch "$d/global/pg_internal.init"
  [ "$(pg_initdb_marker_state "$d" "$T/marker")" = foreign ]
  rm "$d/global/pg_internal.init"; mkdir -p "$d/pg_stat"; touch "$d/pg_stat/pgstat.stat"
  [ "$(pg_initdb_marker_state "$d" "$T/marker")" = foreign ]
  export PG_BTIME=1                           # marker is from this boot: those files cannot be from before it
  [ "$(pg_initdb_marker_state "$d" "$T/marker")" = partial ]
}

# ---- setup_cluster (step 7 of postgres_init.sh) with stubbed pg_* tools ---------------------

# Extract setup_cluster from the rendered startup script and run it in a subshell with fake
# /etc/postgresql, fake pg_createcluster / pg_dropcluster, and chown disabled.
run_setup_cluster() {
  python3 "$BATS_TEST_DIRNAME/render_init.py" "$T/init.sh"
  awk '/^setup_cluster\(\) \{/,/^\}/' "$T/init.sh" > "$T/setup_cluster.fn"
  cat > "$T/harness.sh" <<HARNESS
set -Eeuo pipefail
source "$LIB"
export PG_CONF_ROOT="$T/etc-postgresql"
POSTGRES_VERSION=15
MOUNT_POINT="$T/mnt"
PG_DATA_DIR="\$MOUNT_POINT/pg_data"
SENTINEL_DIR="$T/sentinel"
mkdir -p "\$SENTINEL_DIR" "\$MOUNT_POINT"
chown() { :; }
pg_createcluster() { # V main -d DIR : fake initdb
  echo "\$*" >> "$T/createcluster.calls"
  mkdir -p "\$PG_CONF_ROOT/\$1/main"
  if [[ "\$4" == "\$PG_DATA_DIR" ]]; then # initdb into the data disk; an adopt call only writes config
    mkdir -p "\$4/base/1" "\$4/global"
    echo "\$1" > "\$4/PG_VERSION"
  fi
  echo "data_directory = '\$4'" > "\$PG_CONF_ROOT/\$1/main/postgresql.conf"
}
pg_dropcluster() { echo "\$*" >> "$T/dropcluster.calls"; rm -rf "\$PG_CONF_ROOT/\$1/main" "\$PG_DATA_DIR"; }
source "$T/setup_cluster.fn"
$1
setup_cluster
HARNESS
  run bash "$T/harness.sh"
}

@test "setup_cluster: fresh disk runs initdb once, writes then removes the marker" {
  run_setup_cluster ""
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$T/createcluster.calls")" -eq 1 ]
  [ ! -e "$T/mnt/.pg-initdb-in-progress" ]
  [ "$(cat "$T/sentinel/cluster-origin")" = fresh ]
}

@test "setup_cluster: existing cluster, conf pointing elsewhere: repaired with sed, no initdb, exit 0" {
  mkdir -p "$T/mnt/pg_data/base/16384" "$T/etc-postgresql/15/main"
  echo 15 > "$T/mnt/pg_data/PG_VERSION"; echo precious > "$T/mnt/pg_data/base/16384/data"
  echo "data_directory = '/var/lib/postgresql/15/main'" > "$T/etc-postgresql/15/main/postgresql.conf"
  run_setup_cluster ""
  [ "$status" -eq 0 ]
  [[ "$output" == *"Repairing data_directory"* ]]
  grep -q "^data_directory = '$T/mnt/pg_data'" "$T/etc-postgresql/15/main/postgresql.conf"
  [ ! -e "$T/createcluster.calls" ]
  [ "$(cat "$T/mnt/pg_data/base/16384/data")" = precious ]
  [ "$(cat "$T/sentinel/cluster-origin")" = reuse ]
  # idempotent: a second run changes nothing and does not repair again
  run bash "$T/harness.sh"
  [ "$status" -eq 0 ]
  [[ "$output" != *"Repairing data_directory"* ]]
}

@test "setup_cluster: version mismatch and foreign data still refuse (4), nothing touched" {
  mkdir -p "$T/mnt/pg_data"; echo 14 > "$T/mnt/pg_data/PG_VERSION"
  run_setup_cluster ""
  [ "$status" -eq 4 ]
  [ "$(cat "$T/mnt/pg_data/PG_VERSION")" = 14 ]
  rm "$T/mnt/pg_data/PG_VERSION"; echo x > "$T/mnt/pg_data/stray"
  run bash "$T/harness.sh"
  [ "$status" -eq 4 ]
  [ -f "$T/mnt/pg_data/stray" ]
  [ ! -e "$T/createcluster.calls" ]
}

@test "setup_cluster: interrupted initdb (marker + partial dir + stale conf) is moved aside and retried" {
  mkdir -p "$T/mnt/pg_data/base/1" "$T/mnt/pg_data/global" "$T/etc-postgresql/15/main"
  echo 15 > "$T/mnt/pg_data/PG_VERSION"; touch "$T/mnt/.pg-initdb-in-progress"
  echo "data_directory = '$T/mnt/pg_data'" > "$T/etc-postgresql/15/main/postgresql.conf"
  run_setup_cluster ""
  [ "$status" -eq 0 ]
  ls -d "$T"/mnt/pg_data.incomplete-initdb.* >/dev/null
  [ "$(wc -l < "$T/createcluster.calls")" -eq 1 ]
  [ -f "$T/mnt/pg_data/PG_VERSION" ]
  [ ! -e "$T/mnt/.pg-initdb-in-progress" ]
  [ "$(cat "$T/sentinel/cluster-origin")" = fresh ]
}

@test "setup_cluster: marker but a disk that holds real data (user database): refuse (4), nothing moved" {
  mkdir -p "$T/mnt/pg_data/base/1" "$T/mnt/pg_data/base/16384" "$T/etc-postgresql/15/main"
  echo 15 > "$T/mnt/pg_data/PG_VERSION"; touch "$T/mnt/.pg-initdb-in-progress"
  run_setup_cluster ""
  [ "$status" -eq 4 ]
  [ -d "$T/mnt/pg_data/base/16384" ]
  ! ls -d "$T"/mnt/pg_data.incomplete-initdb.* 2>/dev/null
  [ ! -e "$T/createcluster.calls" ]
}

@test "setup_cluster: without a marker a populated directory is adopted, never wiped (PG_VERSION only)" {
  mkdir -p "$T/mnt/pg_data/base/1" "$T/mnt/pg_data/global"; echo 15 > "$T/mnt/pg_data/PG_VERSION"
  run_setup_cluster ""
  [ "$status" -eq 0 ]
  [ "$(cat "$T/sentinel/cluster-origin")" = reuse ]
  ! ls -d "$T"/mnt/pg_data.incomplete-initdb.* 2>/dev/null
  [ ! -e "$T/dropcluster.calls" ]
}

@test "setup_cluster: marker + a started cluster (postmaster.opts, user data in base/5): refuse (4), nothing moved" {
  mkdir -p "$T/mnt/pg_data/base/1" "$T/mnt/pg_data/base/5" "$T/etc-postgresql/15/main"
  echo 15 > "$T/mnt/pg_data/PG_VERSION"; echo precious > "$T/mnt/pg_data/base/5/16999"; touch "$T/mnt/pg_data/postmaster.opts" "$T/mnt/.pg-initdb-in-progress"
  run_setup_cluster ""
  [ "$status" -eq 4 ]
  [ "$(cat "$T/mnt/pg_data/base/5/16999")" = precious ]
  ! ls -d "$T"/mnt/pg_data.incomplete-initdb.* 2>/dev/null
  [ ! -e "$T/createcluster.calls" ] && [ ! -e "$T/dropcluster.calls" ]
}
