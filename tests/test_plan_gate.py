import importlib.util
import pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("gate", ROOT / "scripts/check_replacement_plan.py")
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)


def rc(rtype, name, actions, prefix="module.pg.module.postgres_module."):
    return {"address": f"{prefix}{rtype}.{name}", "type": rtype, "name": name, "change": {"actions": actions}}


EXPECTED = [
    rc("google_compute_instance", "postgres", ["delete", "create"]),
    rc("google_compute_disk", "postgres_data", ["no-op"]),
    rc("google_storage_bucket", "postgres_backups", ["no-op"]),
    rc("google_secret_manager_secret_version", "postgres_user_wo", ["create"]),
    rc("google_monitoring_dashboard", "postgres", ["update"]),
]


def test_expected_planned_replacement_passes():
    problems, notes = gate.check({"resource_changes": EXPECTED}, allow_vm_replace=True)
    assert problems == []
    assert any("destroy-then-create" in n for n in notes)


def test_vm_replacement_needs_explicit_flag():
    problems, _ = gate.check({"resource_changes": EXPECTED})
    assert len(problems) == 1 and "--allow-vm-replace" in problems[0]


def test_disk_replacement_blocks_even_with_flag():
    plan = {"resource_changes": EXPECTED[:1] + [rc("google_compute_disk", "postgres_data", ["delete", "create"])]}
    problems, _ = gate.check(plan, allow_vm_replace=True)
    assert any("data disk" in p for p in problems)


def test_create_before_destroy_instance_blocks():
    plan = {"resource_changes": [rc("google_compute_instance", "postgres", ["create", "delete"])]}
    problems, _ = gate.check(plan, allow_vm_replace=True)
    assert any("create-before-destroy" in p for p in problems)


def test_bucket_secret_ip_and_version_deletes_block():
    plan = {"resource_changes": [
        rc("google_storage_bucket", "postgres_backups", ["delete"]),
        rc("google_secret_manager_secret", "postgres_password", ["delete", "create"]),
        rc("google_compute_address", "postgres_ip", ["delete", "create"]),
        rc("google_secret_manager_secret_version", "postgres_password_wo", ["create", "delete"]),
    ]}
    problems, _ = gate.check(plan, allow_vm_replace=True)
    assert len(problems) == 4
    assert gate.check(plan, allow_vm_replace=True, allow_version_delete=True)[0].__len__() == 3
