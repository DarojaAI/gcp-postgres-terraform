"""postgres-backup.sh: work dir off the boot disk, private dump files, freshness check, failure marker."""
import datetime
import json
import os
import pathlib
import time
import subprocess

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "terraform/scripts/postgres-backup.sh"
SRC = SCRIPT.read_text()


def code_lines():
    return [l for l in SRC.splitlines() if not l.lstrip().startswith("#")]


def test_dump_never_defaults_to_the_boot_disk():
    assert 'WORK_DIR="${WORK_DIR:-$DATA_MOUNT/backup-work}"' in SRC
    assert 'DATA_MOUNT="${DATA_MOUNT:-/mnt/postgres-data}"' in SRC
    assert not any("/var/tmp" in l for l in code_lines())
    assert "mountpoint -q" in SRC  # refuses when the data disk is not mounted


def test_dump_files_are_private_and_uploads_stay_create_only():
    code = "\n".join(code_lines())
    assert "chmod 755" not in code and "chmod 644" not in code
    assert "chmod 0700" in code and "chmod 0600" in code
    assert "umask 077" in code
    assert "ifGenerationMatch=0" in code


def _run(tmp_path, args, objects, extra_env=None):
    bin_ = tmp_path / "bin"
    bin_.mkdir(exist_ok=True)
    listing = tmp_path / "list.json"
    listing.write_text(json.dumps({"items": objects}))
    (bin_ / "curl").write_text(
        "#!/bin/bash\n"
        'case "$*" in\n'
        f'  *service-accounts*) echo \'{{"access_token":"t"}}\' ;;\n'
        f'  *"/o?prefix="*) cat {listing} ;;\n'
        "  *) exit 22 ;;\nesac\n"
    )
    (bin_ / "curl").chmod(0o755)
    env = {**os.environ, "PATH": f"{bin_}:{os.environ['PATH']}", "BACKUP_BUCKET": "bkt", "DB_NAME": "db", **(extra_env or {})}
    return subprocess.run(["bash", str(SCRIPT), *args], capture_output=True, text=True, env=env)


def _obj(hours_ago):
    t = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=hours_ago)
    return {"name": "pgbackup_db_x.dump", "size": "1", "timeCreated": t.strftime("%Y-%m-%dT%H:%M:%SZ")}


def test_check_fresh_passes_for_a_recent_dump(tmp_path):
    r = _run(tmp_path, ["check-fresh", "26"], [_obj(3)])
    assert r.returncode == 0 and "BACKUP_FRESH_OK" in r.stdout


def test_check_fresh_fails_for_an_old_dump_with_marker(tmp_path):
    r = _run(tmp_path, ["check-fresh", "26"], [_obj(40)])
    assert r.returncode != 0 and "POSTGRES_BACKUP_STALE" in r.stderr


def test_check_fresh_fails_without_any_dump_and_on_bad_argument(tmp_path):
    assert _run(tmp_path, ["check-fresh", "26"], []).returncode != 0
    assert _run(tmp_path, ["check-fresh", "abc"], [_obj(1)]).returncode != 0
    assert _run(tmp_path, ["check-fresh"], [_obj(1)]).returncode != 0


def test_cron_run_failure_logs_the_alert_marker_and_keeps_the_exit_code(tmp_path):
    r = _run(tmp_path, ["cron-run"], [], {"BACKUP_BUCKET": ""})
    assert r.returncode != 0
    assert "POSTGRES_BACKUP_FAILED" in r.stderr and "db=db" in r.stderr


# ---- orphan sweep and the 20% free-space floor (cmd_backup with stubbed tools) -------------

def _stub_env(tmp_path, avail_kb, total_kb=1_000_000, db_bytes=200_000 * 1024):
    bin_ = tmp_path / "bin"
    bin_.mkdir(exist_ok=True)

    def stub(name, body):
        (bin_ / name).write_text("#!/bin/bash\n" + body + "\n")
        (bin_ / name).chmod(0o755)

    stub("sudo", 'shift 2; exec "$@"')            # as_pg: drop "-u postgres"
    stub("chown", "exit 0")
    stub("psql", f"echo {db_bytes}")              # pg_database_size
    stub("pg_dump", "echo pg_dump stub reached >&2; exit 1")
    stub("df", f'echo "Filesystem 1024-blocks Used Available Capacity Mounted on"; echo "x {total_kb} 0 {avail_kb} 0% /"')
    stub("logger", "exit 0")
    work = tmp_path / "work"
    return {"PATH": f"{bin_}:{os.environ['PATH']}", "WORK_DIR": str(work), "BACKUP_BUCKET": "bkt", "DB_NAME": "db"}, work


def _cron(env):
    return subprocess.run(["bash", str(SCRIPT), "cron-run"], capture_output=True, text=True, env={**os.environ, **env})


def test_floor_skips_the_backup_with_the_failure_marker(tmp_path):
    # 2 GB filesystem, 500 MB free (passes the 2x check), 200 MB dump: 300 MB would stay free (< 20% = 400 MB)
    env, _ = _stub_env(tmp_path, avail_kb=500_000, total_kb=2_000_000)
    r = _cron(env)
    assert r.returncode != 0
    assert "20%" in r.stderr and "POSTGRES_BACKUP_FAILED" in r.stderr
    assert "pg_dump stub reached" not in r.stderr


def test_floor_allows_the_backup_when_enough_stays_free(tmp_path):
    env, _ = _stub_env(tmp_path, avail_kb=900_000)  # 700 MB would stay free
    r = _cron(env)
    assert "20%" not in r.stderr and "pg_dump stub reached" in r.stderr


def test_orphan_dirs_older_than_24h_are_swept_and_nothing_else(tmp_path):
    env, work = _stub_env(tmp_path, avail_kb=900_000)
    work.mkdir()
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / "precious").write_text("x")
    old = time.time() - 3 * 86400
    for name in ("pgbackup.old1", "pgdrill.old2", "keep.old3"):
        d = work / name
        d.mkdir()
        (d / "f").write_text("dump")
        os.utime(d / "f", (old, old))
        os.utime(d, (old, old))
    (work / "pgbackup.recent").mkdir()
    (work / "pgbackup.link").symlink_to(outside)
    os.utime(work / "pgbackup.link", (old, old), follow_symlinks=False)
    _cron(env)
    assert not (work / "pgbackup.old1").exists() and not (work / "pgdrill.old2").exists()
    assert (work / "keep.old3" / "f").exists()          # other names are never touched
    assert (work / "pgbackup.recent").exists()          # younger than 24h
    assert (outside / "precious").exists()              # a symlink is never followed
