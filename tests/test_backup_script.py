"""postgres-backup.sh: work dir off the boot disk, private dump files, freshness check, failure marker."""
import datetime
import json
import os
import pathlib
import stat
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
