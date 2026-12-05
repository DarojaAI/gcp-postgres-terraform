"""Static guards for the planned-VM-replacement design and for consumer compatibility.

These read the HCL as text (no terraform binary needed) so they run in every CI job:
  * the data disk can never be destroyed/replaced by an apply (prevent_destroy)
  * the instance never owns that disk (attached_disk, no auto_delete) and is replaced
    destroy-then-create (no create_before_destroy: issue #69)
  * the init script never formats outside the disk guard
  * what other consumers reference (secret names, outputs, IAM grants) keeps its address
"""
import importlib.util
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("chk", ROOT / ".github/scripts/check_secrets_out_of_state.py")
chk = importlib.util.module_from_spec(spec)
spec.loader.exec_module(chk)

TF = chk.strip_comments((ROOT / "terraform/postgres_module.tf").read_text())
OUT = chk.strip_comments((ROOT / "terraform/outputs.tf").read_text())
ROOT_MAIN = chk.strip_comments((ROOT / "main.tf").read_text())


def resource_body(rtype, name):
    for m, body in chk.blocks(TF, rf'resource\s+"{rtype}"\s+"{name}"\s*\{{'):
        return body
    raise AssertionError(f"{rtype}.{name} not found")


def test_data_disk_has_prevent_destroy():
    body = resource_body("google_compute_disk", "postgres_data")
    lifecycle = next(b for _, b in chk.blocks(body, r"lifecycle\s*\{"))
    assert re.search(r"(?m)^\s*prevent_destroy\s*=\s*true\s*$", lifecycle)


def test_instance_is_destroy_then_create_and_does_not_own_the_data_disk():
    body = resource_body("google_compute_instance", "postgres")
    assert "create_before_destroy" not in body, "CBD cannot work with a RW data disk (issue #69)"
    attached = [b for _, b in chk.blocks(body, r"attached_disk\s*\{")]
    assert len(attached) == 1
    assert "google_compute_disk.postgres_data" in attached[0]
    assert "auto_delete" not in attached[0], "the data disk must never be auto-deleted with the instance"
    assert 'device_name = "postgres-data"' in re.sub(r"\s+", " ", attached[0]).replace("device_name  =", "device_name =")
    assert "scratch_disk" not in body
    boot = next(b for _, b in chk.blocks(body, r"boot_disk\s*\{"))
    assert "postgres_data" not in boot
    assert "ignore_changes" not in body, "script drift detection stays on (#100)"


def test_init_script_has_no_unconditional_format():
    src = (ROOT / "terraform/scripts/postgres_init.sh").read_text()
    code = "\n".join(l for l in src.splitlines() if not l.lstrip().startswith("#"))
    assert "mkfs" not in code
    assert "pg_disk_prepare" in code and "pg_data_state" in code
    assert "/dev/sdb" not in code
    guard = (ROOT / "terraform/scripts/disk_guard.sh").read_text()
    assert guard.count("MKFS:-mkfs.ext4") == 1, "exactly one mkfs call site, behind the blank-disk check"


def test_role_is_created_without_password():
    src = (ROOT / "terraform/scripts/postgres_init.sh").read_text()
    assert not re.search(r"CREATE (USER|ROLE)[^\n]*PASSWORD", src, re.I)
    assert "IF NOT EXISTS" in src or "WHERE NOT EXISTS" in src


def test_consumer_contract_unchanged():
    # secrets consumers reference by resource name (#87): same ids, same containers
    for key in ("password", "user", "db", "host", "port"):
        body = resource_body("google_secret_manager_secret", f"postgres_{key}")
        assert f'"${{var.repo_prefix}}-${{var.environment}}-postgres-{key}"' in body
    assert 'resource "google_secret_manager_secret_iam_member" "cross_project_grants"' in TF
    assert 'resource "google_secret_manager_secret_iam_member" "postgres_vm_secret_access"' in TF
    assert 'resource "google_project_iam_member" "dev_nexus_secret_viewer"' in chk.strip_comments(
        (ROOT / "terraform/dev_nexus_secret_reader.tf").read_text())
    assert 'output "secret_full_resource_names"' in OUT
    for k in ("postgres_host", "postgres_port", "postgres_db", "postgres_user", "postgres_password"):
        assert re.search(rf"{k}\s*=\s*google_secret_manager_secret\.{k}\.id", OUT)
    assert 'output "postgres_password_secret"' in ROOT_MAIN
    assert "cross_project_iam_grants" in ROOT_MAIN


def test_secret_version_rotation_does_not_destroy_old_versions():
    for key in ("password", "user", "db", "host", "port"):
        assert 'deletion_policy = "DISABLE"' in resource_body("google_secret_manager_secret_version", f"postgres_{key}_wo")


def test_sync_script_serialises_runs_with_flock():
    src = (ROOT / "terraform/scripts/postgres-sync-password.sh").read_text()
    assert "flock -w" in src and "/run/postgres-sync-password.lock" in src
    assert src.index("flock -w") < src.index("source /etc/postgres-password-sync.env")


def test_repo_pins_lf_line_endings():
    attrs = (ROOT / ".gitattributes").read_text().split("\n")
    for pat in ("*.tf", "*.sh", "*.py"):
        assert f"{pat} text eol=lf" in attrs
    for p in ROOT.rglob("*.tf"):
        assert b"\r" not in p.read_bytes(), p
