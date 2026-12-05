#!/usr/bin/env python3
"""Render terraform/scripts/postgres_init.sh like templatefile() does (single pass:
`$${` -> literal `${`, `${name}` -> value, substituted text is never re-scanned).
Usage: render_init.py OUT_FILE [name=value ...]"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
S = ROOT / "terraform/scripts"
VARS = {
    "db_name": "appdb", "db_user": "appuser", "db_password_secret_id": "projects/p/secrets/s",
    "postgres_version": "15", "backup_bucket": "bkt", "data_disk_device": "/dev/disk/by-id/google-postgres-data",
    "pgvector_enabled": "true", "init_sql": "", "max_connections": "20", "shared_buffers": "128MB",
    "work_mem": "4MB", "maintenance_work_mem": "32MB", "log_all_statements": "false", "retry_delay": "2",
    "internal_ip": "10.0.0.5", "INTERNAL_IP": "10.0.0.5", "subnet_cidr": "10.0.0.0/24", "postgres_port": "5432",
    "enable_backups": "true", "backup_schedule": "0 2 * * *",
    "disk_guard_lib": (S / "disk_guard.sh").read_text(), "scram_helper": (S / "pg_scram_verifier.py").read_text(),
    "sync_script": (S / "postgres-sync-password.sh").read_text(), "backup_script": (S / "postgres-backup.sh").read_text(),
}


def render(overrides=None):
    v = dict(VARS, **(overrides or {}))
    return re.sub(r"\$\$\{|\$\{(\w+)\}", lambda m: "${" if m.group(1) is None else v[m.group(1)],
                  (S / "postgres_init.sh").read_text())


if __name__ == "__main__":
    pathlib.Path(sys.argv[1]).write_text(render(dict(a.split("=", 1) for a in sys.argv[2:])))
