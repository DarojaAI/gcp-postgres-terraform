import importlib.util
import json
import pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("gate", ROOT / "scripts/check_replacement_plan.py")
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)

PFX = "module.pg.module.postgres_module."


def rc(rtype, name, actions, prefix=PFX, index=""):
    return {"address": f"{prefix}{rtype}.{name}{index}", "type": rtype, "name": name, "change": {"actions": actions}}


def plan(*changes):
    return {"format_version": "1.2", "resource_changes": list(changes)}


EXPECTED = [
    rc("google_compute_instance", "postgres", ["delete", "create"]),
    rc("google_compute_disk", "postgres_data", ["no-op"]),
    rc("google_storage_bucket", "postgres_backups", ["no-op"]),
    rc("google_secret_manager_secret", "postgres_password", ["no-op"]),
    *[rc("google_secret_manager_secret_version", f"postgres_{k}_wo", ["create"]) for k in ("password", "user", "db", "host", "port")],
    *[rc("google_secret_manager_secret_version", f"postgres_{k}", ["forget"]) for k in ("password", "user", "db", "host", "port")],
    rc("google_monitoring_dashboard", "postgres", ["update"], index="[0]"),
    rc("google_monitoring_alert_policy", "postgres_disk_usage", ["update"], index="[0]"),
    rc("google_compute_resource_policy", "postgres_snapshot_policy", ["update"]),
    rc("google_secret_manager_secret_iam_member", "cross_project_grants", ["no-op"], index='["a.postgres-host"]'),
]


def fails(p, **kw):
    problems, _ = gate.check(p, **kw)
    return problems


def test_expected_planned_replacement_passes():
    problems, notes = gate.check(plan(*EXPECTED), allow_vm_replace=True)
    assert problems == []
    assert any("destroy-then-create" in n for n in notes)
    assert any(n.startswith("REMINDER") and "postgres_db_password_version" in n for n in notes)


def test_module_nesting_does_not_matter():
    flat = [dict(c, address=c["address"].split(PFX)[1]) for c in EXPECTED]
    deep = [dict(c, address="module.a.module.b[\"x.y\"].module.c." + c["address"].split(PFX)[1]) for c in EXPECTED]
    assert fails(plan(*flat), allow_vm_replace=True) == []
    assert fails(plan(*deep), allow_vm_replace=True) == []


def test_empty_plan_fails():
    assert fails({"format_version": "1.2", "resource_changes": []}, allow_vm_replace=True)
    assert fails({"format_version": "1.2"}, allow_vm_replace=True)


def test_empty_object_fails():
    assert fails({})
    assert fails({}, allow_vm_replace=True)
    assert fails([])


def test_missing_format_version_fails():
    p = plan(*EXPECTED)
    del p["format_version"]
    assert any("format_version" in x for x in fails(p, allow_vm_replace=True))


def test_vm_replacement_needs_explicit_flag():
    problems = fails(plan(*EXPECTED))
    assert any("--allow-vm-replace" in x for x in problems)


def test_disk_update_fails():
    p = plan(*EXPECTED[:1], rc("google_compute_disk", "postgres_data", ["update"]))
    assert any("data disk" in x for x in fails(p, allow_vm_replace=True))


def test_disk_replace_and_forget_fail():
    for actions in (["delete", "create"], ["delete"], ["forget"], ["create"]):
        p = plan(*EXPECTED[:1], rc("google_compute_disk", "postgres_data", actions))
        assert any("data disk" in x for x in fails(p, allow_vm_replace=True)), actions


def test_iam_member_delete_fails():
    for name, idx in (("cross_project_grants", '["a.postgres-host"]'), ("postgres_vm_secret_access", "")):
        p = plan(*EXPECTED[:1], rc("google_secret_manager_secret_iam_member", name, ["delete"], index=idx))
        assert fails(p, allow_vm_replace=True), name
    p = plan(*EXPECTED[:1], rc("google_project_iam_member", "dev_nexus_secret_viewer", ["delete"], index="[0]"))
    assert fails(p, allow_vm_replace=True)


def test_create_before_destroy_instance_fails():
    p = plan(rc("google_compute_instance", "postgres", ["create", "delete"]))
    assert any("create-before-destroy" in x for x in fails(p, allow_vm_replace=True))


def test_second_instance_destroy_fails():
    p = plan(*EXPECTED, rc("google_compute_instance", "other", ["delete"]))
    assert any("another instance" in x for x in fails(p, allow_vm_replace=True))


def test_two_postgres_replacements_fail():
    p = plan(*EXPECTED, rc("google_compute_instance", "postgres", ["delete", "create"], prefix="module.other."))
    assert any("exactly one" in x for x in fails(p, allow_vm_replace=True))


def test_zero_replacements_with_flag_fails():
    assert any("exactly one" in x for x in fails(plan(*EXPECTED[1:]), allow_vm_replace=True))


def test_unexpected_instance_update_fails():
    for flag in (True, False):
        p = plan(rc("google_compute_instance", "postgres", ["update"]))
        assert any("in-place update" in x for x in fails(p, allow_vm_replace=flag))


def test_instance_delete_without_create_fails():
    assert fails(plan(rc("google_compute_instance", "postgres", ["delete"])), allow_vm_replace=True)


def test_bucket_secret_ip_delete_fail():
    p = plan(
        rc("google_storage_bucket", "postgres_backups", ["delete"]),
        rc("google_secret_manager_secret", "postgres_password", ["delete", "create"]),
        rc("google_compute_address", "postgres_ip", ["delete", "create"]),
    )
    assert len(fails(p)) == 3


def test_unknown_resource_fails():
    p = plan(*EXPECTED, rc("google_compute_firewall", "allow_postgres", ["update"]))
    assert any("allowlist" in x for x in fails(p, allow_vm_replace=True))


def test_forget_only_for_the_five_old_versions():
    p = plan(*EXPECTED, rc("google_secret_manager_secret_version", "postgres_other", ["forget"]))
    assert fails(p, allow_vm_replace=True)
    p = plan(*EXPECTED, rc("google_storage_bucket", "postgres_backups", ["forget"]))
    assert fails(p, allow_vm_replace=True)


def test_secret_version_delete_scope():
    rot = [rc("google_secret_manager_secret_version", "postgres_password_wo", ["create", "delete"])]
    assert fails(plan(*rot))
    assert fails(plan(*rot), allow_version_delete=True) == []
    for k in ("user", "db", "host", "port"):
        other = [rc("google_secret_manager_secret_version", f"postgres_{k}_wo", ["create", "delete"])]
        assert fails(plan(*other), allow_version_delete=True), k
        other = [rc("google_secret_manager_secret_version", f"postgres_{k}_wo", ["delete"])]
        assert fails(plan(*other), allow_version_delete=True), k
    # old (forgotten) versions are never deleted either
    old = [rc("google_secret_manager_secret_version", "postgres_password", ["delete"])]
    assert fails(plan(*old), allow_version_delete=True)


def test_cli_exit_codes(tmp_path, capsys):
    good, bad, empty = tmp_path / "g.json", tmp_path / "b.json", tmp_path / "e.json"
    good.write_text(json.dumps(plan(*EXPECTED)))
    bad.write_text(json.dumps(plan(*EXPECTED[:1], rc("google_compute_disk", "postgres_data", ["delete"]))))
    empty.write_text("{}")
    assert gate.main(["x", str(good), "--allow-vm-replace"]) == 0
    assert "REMINDER" in capsys.readouterr().out
    assert gate.main(["x", str(bad), "--allow-vm-replace"]) == 1
    assert gate.main(["x", str(empty), "--allow-vm-replace"]) == 1
    assert gate.main(["x", str(tmp_path / "missing.json")]) == 1
