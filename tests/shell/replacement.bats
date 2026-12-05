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
