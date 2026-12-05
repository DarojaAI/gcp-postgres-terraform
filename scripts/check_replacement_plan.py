#!/usr/bin/env python3
"""Allowlist gate for a Terraform plan before a planned Postgres VM replacement is applied.

  terraform plan -out=tfplan ... && terraform show -json tfplan > plan.json
  scripts/check_replacement_plan.py plan.json [--allow-vm-replace] [--allow-secret-version-delete]

Anything that is not explicitly allowed below FAILS (exit 1). Resources are matched by their
address with the module prefix stripped (module.a.module.b.TYPE.NAME[key] -> TYPE.NAME), so
module nesting does not matter.

  always allowed      actions ["no-op"] and ["read"] on anything
  never changed       google_compute_disk.postgres_data, the IAM members cross_project_grants,
                      dev_nexus_secret_viewer and postgres_vm_secret_access, the five
                      google_secret_manager_secret.postgres_* containers: ANY other action fails
                      (so does the bucket, the IPs and the snapshot attachment: not allowlisted)
  instance            google_compute_instance.postgres:
                        --allow-vm-replace given: exactly ONE replacement, actions
                          ["delete","create"] (create-before-destroy ["create","delete"] fails, #69)
                        not given: any delete/replace fails
                        an in-place ["update"] is always unexpected and fails
                      any other google_compute_instance fails
  secret versions     create of the five postgres_{password,user,db,host,port}_wo versions;
                      delete/replace only for postgres_password_wo and only with
                      --allow-secret-version-delete (a rotation plan)
  forget              only the five old versions google_secret_manager_secret_version.postgres_
                      {password,user,db,host,port} (the `removed` blocks, destroy = false)
  monitoring          create/update of google_monitoring_dashboard.postgres and
                      google_monitoring_alert_policy.postgres_disk_usage;
                      update of google_compute_resource_policy.postgres_snapshot_policy
  plan itself         format_version and a non-empty resource_changes must be present, and the
                      plan must not be marked errored: an empty or foreign JSON fails

A plan that creates the password _wo version also prints a reminder: confirm the consumer still
passes postgres_db_password and postgres_db_password_version UNCHANGED, or the role is rotated
on the first apply.
"""
import json
import re
import sys

SECRET_KEYS = ("password", "user", "db", "host", "port")
SECRET_CONTAINERS = {f"google_secret_manager_secret.postgres_{k}" for k in SECRET_KEYS}
WO_VERSIONS = {f"google_secret_manager_secret_version.postgres_{k}_wo" for k in SECRET_KEYS}
PASSWORD_WO = "google_secret_manager_secret_version.postgres_password_wo"
FORGOTTEN = {f"google_secret_manager_secret_version.postgres_{k}" for k in SECRET_KEYS}
INSTANCE = "google_compute_instance.postgres"
DATA_DISK = "google_compute_disk.postgres_data"

# Never any action other than no-op/read (named for a clear message).
FROZEN = {
    DATA_DISK: "data disk",
    "google_secret_manager_secret_iam_member.cross_project_grants": "cross-project secret IAM grant",
    "google_project_iam_member.dev_nexus_secret_viewer": "dev-nexus secret viewer grant",
    "google_secret_manager_secret_iam_member.postgres_vm_secret_access": "VM secret accessor grant",
    **{a: "secret container" for a in SECRET_CONTAINERS},
}
# address -> set of exact action lists allowed (as tuples)
ALLOWED = {
    **{a: {("create",)} for a in WO_VERSIONS},
    "google_monitoring_dashboard.postgres": {("create",), ("update",)},
    "google_monitoring_alert_policy.postgres_disk_usage": {("create",), ("update",)},
    "google_compute_resource_policy.postgres_snapshot_policy": {("update",)},
    **{a: {("forget",)} for a in FORGOTTEN},
}
ROTATION = {("create", "delete"), ("delete", "create")}

_MODULE_PREFIX = re.compile(r"^(?:module\.[^.\[]+(?:\[[^\]]*\])?\.)*")
_INDEX = re.compile(r"\[[^\]]*\]$")


def local_address(addr):
    """module.a.module.b.TYPE.NAME[key] -> TYPE.NAME"""
    return _INDEX.sub("", _MODULE_PREFIX.sub("", addr))


def check(plan, allow_vm_replace=False, allow_version_delete=False):
    problems, notes = [], []
    if not isinstance(plan, dict):
        return ["plan is not a JSON object"], notes
    if not plan.get("format_version"):
        problems.append("plan has no format_version: not the output of `terraform show -json`")
    if plan.get("errored"):
        problems.append("plan is marked errored")
    changes = plan.get("resource_changes")
    if not changes:
        problems.append("plan has no resource_changes (missing or empty): refusing to pass a plan that shows nothing")
        return problems, notes
    replaced_instances = []
    for rc in changes:
        try:
            addr = rc["address"]
            actions = tuple(rc["change"]["actions"])
        except (KeyError, TypeError):
            problems.append(f"malformed resource_changes entry: {str(rc)[:120]}")
            continue
        if actions in (("no-op",), ("read",)):
            continue
        key = local_address(addr)
        if key in FROZEN:
            problems.append(f"{addr}: {FROZEN[key]} must not change, got {list(actions)}")
        elif key == INSTANCE:
            if actions == ("create", "delete"):
                problems.append(f"{addr}: create-before-destroy replacement {list(actions)}; the data disk cannot attach to two instances (#69)")
            elif actions == ("delete", "create"):
                if allow_vm_replace:
                    replaced_instances.append(addr)
                    notes.append(f"{addr}: replaced destroy-then-create (expected, planned window)")
                else:
                    problems.append(f"{addr}: would be replaced but --allow-vm-replace was not given")
            elif actions == ("update",):
                problems.append(f"{addr}: unexpected in-place update {list(actions)} (a planned replacement plan must not also edit the instance)")
            else:
                problems.append(f"{addr}: instance action {list(actions)} is not allowed")
        elif key.startswith("google_compute_instance."):
            problems.append(f"{addr}: unexpected change to another instance {list(actions)}")
        elif key in WO_VERSIONS and actions in ROTATION:
            if key == PASSWORD_WO and allow_version_delete:
                notes.append(f"{addr}: password version rotation {list(actions)} (--allow-secret-version-delete)")
            elif key == PASSWORD_WO:
                problems.append(f"{addr}: password version would be deleted/replaced {list(actions)}; only expected in a rotation plan (--allow-secret-version-delete)")
            else:
                problems.append(f"{addr}: secret version would be deleted/replaced {list(actions)}; --allow-secret-version-delete covers the password version only")
        elif actions in ALLOWED.get(key, ()):
            notes.append(f"{addr}: {list(actions)}")
            if key == PASSWORD_WO and actions == ("create",):
                notes.append(
                    "REMINDER: the password _wo version is created at cutover. Confirm the consumer still passes "
                    "postgres_db_password AND postgres_db_password_version UNCHANGED; if either changed (or the "
                    "password was dropped), a new password becomes `latest` and the database role is rotated on the first apply"
                )
        else:
            problems.append(f"{addr}: action {list(actions)} is not on the allowlist")
    if allow_vm_replace and len(replaced_instances) != 1:
        problems.append(f"expected exactly one {INSTANCE} replacement with --allow-vm-replace, found {len(replaced_instances)}")
    return problems, notes


def main(argv):
    args = [a for a in argv[1:] if not a.startswith("--")]
    flags = {a for a in argv[1:] if a.startswith("--")}
    if len(args) != 1 or flags - {"--allow-vm-replace", "--allow-secret-version-delete"}:
        print(__doc__)
        return 2
    try:
        with open(args[0]) as fh:
            plan = json.load(fh)
    except (OSError, ValueError) as exc:
        print(f"FAIL  cannot read plan JSON {args[0]}: {exc}")
        return 1
    problems, notes = check(plan, "--allow-vm-replace" in flags, "--allow-secret-version-delete" in flags)
    for n in notes:
        print("ok   " if not n.startswith("REMINDER") else "NOTE ", n)
    for p in problems:
        print("FAIL ", p)
    print(f"{len(problems)} blocking finding(s)")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
