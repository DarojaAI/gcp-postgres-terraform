#!/usr/bin/env python3
"""Gate a Terraform plan before a planned Postgres VM replacement is applied.

  terraform plan -out=tfplan ... && terraform show -json tfplan > plan.json
  scripts/check_replacement_plan.py plan.json [--allow-vm-replace] [--allow-secret-version-delete]

Exit 1 (and print why) when the plan would:
  * delete or replace the data disk, the backup bucket, the snapshot schedule or its disk
    attachment, the reserved internal/external IP, or any of the five secrets (containers)
  * replace the instance create-before-destroy (["create","delete"]: cannot work with the
    data disk, issue #69)
  * replace the instance while --allow-vm-replace is not given
  * delete a secret version (rotation replaces *_wo versions; pass --allow-secret-version-delete
    only for a rotation plan)
Anything else is reported but allowed. Matching is by resource type and name, so module
prefixes (module.postgres.module.postgres_module....) do not matter.
"""
import json
import sys

PROTECTED = {
    ("google_compute_disk", "postgres_data"): "data disk",
    ("google_storage_bucket", "postgres_backups"): "backup bucket",
    ("google_compute_resource_policy", "postgres_snapshot_policy"): "snapshot schedule",
    ("google_compute_disk_resource_policy_attachment", "postgres_snapshots"): "snapshot schedule attachment",
    ("google_compute_address", "postgres_ip"): "reserved internal IP",
    ("google_compute_address", "postgres_external_ip"): "reserved external IP",
}
SECRET_CONTAINERS = {f"postgres_{k}" for k in ("password", "user", "db", "host", "port")}
INSTANCE = ("google_compute_instance", "postgres")


def destroys(actions):
    return "delete" in actions


def check(plan, allow_vm_replace=False, allow_version_delete=False):
    problems, notes = [], []
    for rc in plan.get("resource_changes", []):
        key = (rc["type"], rc["name"])
        actions = rc["change"]["actions"]
        addr = rc["address"]
        if actions in (["no-op"], ["read"]):
            continue
        if key in PROTECTED and destroys(actions):
            problems.append(f"{addr}: {PROTECTED[key]} would be destroyed/replaced ({actions})")
        elif rc["type"] == "google_secret_manager_secret" and rc["name"] in SECRET_CONTAINERS and destroys(actions):
            problems.append(f"{addr}: secret container would be destroyed/replaced ({actions}); consumers reference it by name")
        elif rc["type"] == "google_secret_manager_secret_version" and destroys(actions) and not allow_version_delete:
            problems.append(f"{addr}: secret version would be destroyed ({actions}); only expected in a rotation plan")
        elif key == INSTANCE:
            if actions == ["create", "delete"]:
                problems.append(f"{addr}: create-before-destroy replacement ({actions}); the data disk cannot attach to two instances (#69)")
            elif actions == ["delete", "create"]:
                if allow_vm_replace:
                    notes.append(f"{addr}: replaced destroy-then-create (expected, planned window)")
                else:
                    problems.append(f"{addr}: would be replaced but --allow-vm-replace was not given")
            elif destroys(actions):
                problems.append(f"{addr}: would be destroyed ({actions})")
            else:
                notes.append(f"{addr}: {actions}")
        else:
            notes.append(f"{addr}: {actions}")
    return problems, notes


def main(argv):
    args = [a for a in argv[1:] if not a.startswith("--")]
    flags = {a for a in argv[1:] if a.startswith("--")}
    if len(args) != 1 or flags - {"--allow-vm-replace", "--allow-secret-version-delete"}:
        print(__doc__)
        return 2
    plan = json.load(open(args[0]))
    problems, notes = check(plan, "--allow-vm-replace" in flags, "--allow-secret-version-delete" in flags)
    for n in notes:
        print("ok   ", n)
    for p in problems:
        print("FAIL ", p)
    print(f"{len(problems)} blocking finding(s)")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
