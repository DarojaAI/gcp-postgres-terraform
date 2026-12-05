#!/bin/bash
# =============================================================================
# disk_guard.sh - data-disk safety library for postgres_init.sh
# =============================================================================
# Sourced (embedded) by the VM startup script and by tests/shell/disk_guard.bats.
# This is NOT a Terraform template: plain shell, plain `$`.
#
# Contract: the data disk outlives the VM. A fresh boot disk (new VM) must be able
# to re-attach the old data disk and reuse it WITHOUT ever formatting it.
#
#   pg_disk_prepare DEVICE LABEL MOUNT_POINT
#     blank device                       -> mkfs.ext4 -L LABEL, mount          (first ever boot)
#     ext4, label == LABEL               -> mount                              (replacement / reboot)
#     ext4, NO label, pg_data/PG_VERSION -> label it (e2label, no data write), mount
#                                           (disk formatted by the pre-v5 script, which never labelled)
#     anything else                      -> REFUSE, return 3, touch nothing
#
#   pg_data_state DIR VERSION -> fresh | reuse | version-mismatch | foreign
#
# Every external command is overridable (BLKID, MKFS, MOUNT, UMOUNT, E2LABEL, MOUNTPOINT_CMD) so tests
# can stub them; PG_DISK_ALLOW_FILE=1 lets tests use a regular file as the "device".
# =============================================================================

PG_DISK_LABEL_DEFAULT="pgdata"

# Overridable for tests: UDEVADM, PG_DISK_WAIT_SECONDS (default 90), PG_DISK_POLL_SECONDS (default 2).
# On a fresh VM the /dev/disk/by-id/google-* symlink can appear a little after the startup
# script begins. Wait for udev, then poll, before refusing. Refusing after the timeout is still
# exit 3 with nothing formatted.
_pg_disk_wait_for_device() {
  local dev="$1" waited=0 max="${PG_DISK_WAIT_SECONDS:-90}" step="${PG_DISK_POLL_SECONDS:-2}"
  [[ -e "$dev" ]] && return 0
  _pg_disk_log "$dev not present yet: waiting for udev, then polling up to ${max}s"
  "${UDEVADM:-udevadm}" settle --timeout=30 >/dev/null 2>&1 || true
  while [[ ! -e "$dev" && "$waited" -lt "$max" ]]; do
    sleep "$step"
    waited=$((waited + step))
  done
  [[ -e "$dev" ]]
}

_pg_disk_log() { echo "[disk-guard] $*" >&2; }

_pg_disk_refuse() {
  _pg_disk_log "REFUSING: $*"
  _pg_disk_log "Nothing was formatted or modified. Inspect the disk by hand (blkid, lsblk)."
  return 3
}

# blkid prints nothing and exits 2 when it finds no signature; treat that as empty output.
_pg_blkid() { "${BLKID:-blkid}" "$@" 2>/dev/null || true; }

# Resolve the device symlink and make sure it is a real, whole, non-boot data disk.
pg_disk_resolve() {
  local dev="$1" real root_src root_disk
  if ! _pg_disk_wait_for_device "$dev"; then
    _pg_disk_refuse "data disk $dev does not exist after waiting ${PG_DISK_WAIT_SECONDS:-90}s (is the disk attached with device_name=postgres-data?)"
    return 3
  fi
  real="$(readlink -f "$dev")"
  if [[ ! -b "$real" && "${PG_DISK_ALLOW_FILE:-0}" != "1" ]]; then
    _pg_disk_refuse "$dev ($real) is not a block device"
    return 3
  fi
  # Never operate on the disk that holds /
  root_src="$(findmnt -n -o SOURCE / 2>/dev/null || true)"
  if [[ -n "$root_src" && -b "$root_src" ]]; then
    root_disk="/dev/$(lsblk -no PKNAME "$root_src" 2>/dev/null | head -1)"
    if [[ "$root_disk" != "/dev/" && "$(readlink -f "$root_disk")" == "$real" ]]; then
      _pg_disk_refuse "$dev resolves to the boot disk $real"
      return 3
    fi
  fi
  echo "$real"
}

# True when the first MiB of the device is all zero bytes.
_pg_disk_is_blank() {
  cmp -s -n 1048576 "$1" /dev/zero
}

# Read-only, no-journal-replay mount to look for an existing cluster. Writes nothing.
_pg_disk_has_cluster() {
  local dev="$1" tmp rc=1
  tmp="$(mktemp -d)"
  if "${MOUNT:-mount}" -o ro,noload "$dev" "$tmp" 2>/dev/null; then
    [[ -f "$tmp/pg_data/PG_VERSION" ]] && rc=0
    "${UMOUNT:-umount}" "$tmp" 2>/dev/null || true
  fi
  rmdir "$tmp" 2>/dev/null || true
  return $rc
}

pg_disk_prepare() {
  local dev="$1" label="${2:-$PG_DISK_LABEL_DEFAULT}" mp="$3" real fstype cur_label ptype

  real="$(pg_disk_resolve "$dev")" || return 3

  fstype="$(_pg_blkid -p -o value -s TYPE "$real")"
  cur_label="$(_pg_blkid -p -o value -s LABEL "$real")"
  ptype="$(_pg_blkid -p -o value -s PTTYPE "$real")"

  if [[ -n "$ptype" ]]; then
    _pg_disk_refuse "$real has a partition table ($ptype); expected a bare filesystem"
    return 3
  fi

  if [[ -z "$fstype" ]]; then
    # No recognised signature. Only format if the start of the device is truly zeroed.
    if ! _pg_disk_is_blank "$real"; then
      _pg_disk_refuse "$real has no known filesystem but is not blank (unknown data in the first MiB)"
      return 3
    fi
    _pg_disk_log "$real is blank: creating ext4 filesystem labelled '$label'"
    "${MKFS:-mkfs.ext4}" -F -L "$label" "$real" >&2 || return 3
  elif [[ "$fstype" != "ext4" ]]; then
    _pg_disk_refuse "$real holds a '$fstype' filesystem, expected ext4"
    return 3
  elif [[ "$cur_label" == "$label" ]]; then
    _pg_disk_log "$real already has ext4 label '$label': reusing as is"
  elif [[ -z "$cur_label" ]]; then
    if _pg_disk_has_cluster "$real"; then
      _pg_disk_log "$real is an unlabelled ext4 disk holding pg_data/PG_VERSION (pre-v5 layout): adopting it, adding label '$label' only"
      "${E2LABEL:-e2label}" "$real" "$label" >&2 || return 3
    else
      _pg_disk_refuse "$real has an unlabelled ext4 filesystem with no pg_data/PG_VERSION"
      return 3
    fi
  else
    _pg_disk_refuse "$real has ext4 label '$cur_label', expected '$label'"
    return 3
  fi

  # Mount by label (stable across device renames); keep exactly one fstab entry for the mount point.
  mkdir -p "$mp"
  local fstab="${PG_FSTAB:-/etc/fstab}"
  if ! grep -qE "[[:space:]]${mp}[[:space:]]" "$fstab" 2>/dev/null; then
    echo "LABEL=$label $mp ext4 defaults,nofail 0 2" >> "$fstab"
  fi
  if ! "${MOUNTPOINT_CMD:-mountpoint}" -q "$mp" 2>/dev/null; then
    "${MOUNT:-mount}" "$mp" || "${MOUNT:-mount}" -L "$label" "$mp" || return 3
  fi
  if ! "${MOUNTPOINT_CMD:-mountpoint}" -q "$mp" 2>/dev/null; then
    _pg_disk_refuse "mount point $mp is not mounted after mount"
    return 3
  fi
  _pg_disk_log "data disk ready at $mp (label $label)"
}

# Decide what to do with the PostgreSQL data directory.
#   fresh            missing or empty               -> initdb is allowed
#   reuse            PG_VERSION == VERSION          -> adopt the existing cluster, never initdb
#   version-mismatch PG_VERSION != VERSION          -> refuse (pg_upgrade is a separate, manual job)
#   foreign          non-empty without PG_VERSION   -> refuse
pg_data_state() {
  local dir="$1" want="$2" have
  if [[ ! -d "$dir" ]] || [[ -z "$(ls -A "$dir" 2>/dev/null)" ]]; then
    echo fresh
  elif [[ -f "$dir/PG_VERSION" ]]; then
    have="$(tr -d '[:space:]' < "$dir/PG_VERSION")"
    if [[ "$have" == "$want" ]]; then echo reuse; else echo version-mismatch; fi
  else
    echo foreign
  fi
}

# Interrupted-initdb detection.
#   pg_initdb_marker_state DIR MARKER -> none | empty | partial | foreign
# MARKER is a file the init script writes on the data disk (outside DIR) right BEFORE it runs
# initdb on a data directory that was empty, and removes right after initdb succeeded. So:
#   none     no marker: initdb never started here, or finished. Nothing to do.
#   empty    marker, DIR missing or empty: initdb was interrupted before writing anything.
#   partial  marker, and DIR holds ONLY what initdb creates (known top-level names; base/ only the
#            template databases 1, 4, 5; no postmaster.pid, no user database): an interrupted initdb
#            on a disk that was empty when it started. Safe to move aside and retry.
#   foreign  marker, but DIR holds anything else (another top-level file, a user database, a running
#            or ever-started server): NOT ours to touch. The caller must refuse.
# It never changes anything.
_PG_INITDB_NAMES=" base global pg_commit_ts pg_dynshmem pg_hba.conf pg_ident.conf pg_logical pg_multixact pg_notify pg_replslot pg_serial pg_snapshots pg_stat pg_stat_tmp pg_subtrans pg_tblspc pg_twophase PG_VERSION pg_wal pg_xact postgresql.auto.conf postgresql.conf "
pg_initdb_marker_state() {
  local dir="$1" marker="$2" n
  if [[ ! -e "$marker" ]]; then echo none; return 0; fi
  if [[ ! -d "$dir" ]] || [[ -z "$(ls -A "$dir" 2>/dev/null)" ]]; then echo empty; return 0; fi
  while IFS= read -r n; do
    [[ "$_PG_INITDB_NAMES" == *" $n "* ]] || { echo foreign; return 0; }
  done < <(find "$dir" -mindepth 1 -maxdepth 1 -printf '%f\n')
  if [[ -d "$dir/base" ]]; then
    while IFS= read -r n; do
      case "$n" in 1|4|5) ;; *) echo foreign; return 0 ;; esac
    done < <(find "$dir/base" -mindepth 1 -maxdepth 1 -printf '%f\n')
  fi
  echo partial
}
