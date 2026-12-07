# Proves no secret value reaches planned resource attributes (state) or the VM startup
# script, and that the data disk is attached the way a planned VM replacement needs.
# google/http/null are mocked (no credentials needed); random is real so the ephemeral
# random_password path is exercised. Run: terraform test (>= 1.11).
#
# The first run applies (as before) so later runs see known values from state. The
# prevent_destroy / create_before_destroy / auto_delete settings are asserted statically in
# tests/test_replacement_safety.py (CI: pytest -q tests).

mock_provider "google" {}
mock_provider "http" {}
mock_provider "null" {}

variables {
  project_id    = "test-project"
  instance_name = "pg-test"
  vpc_name      = "vpc-test"
  network_id    = "projects/test-project/global/networks/vpc-test"
  subnet_id     = "projects/test-project/regions/us-central1/subnetworks/sub-test"
  subnet_cidr   = "10.0.0.0/24"
}

run "caller_supplied_password_never_lands_in_state" {
  command = apply

  variables {
    postgres_db_password = "CANARY-caller-supplied-0123456789"
  }

  assert {
    condition     = !strcontains(nonsensitive(jsonencode(google_compute_instance.postgres)), "CANARY")
    error_message = "caller password leaked into the VM resource (startup script or metadata)"
  }

  assert {
    condition     = !strcontains(nonsensitive(jsonencode(google_secret_manager_secret_version.postgres_password_wo)), "CANARY")
    error_message = "caller password leaked into the secret version resource"
  }
}

# plan-only: the test framework re-applies the previous run's ephemeral variable
# during apply, which conflicts with leaving it unset here.
run "generated_password_is_not_in_state" {
  command = plan

  variables {
    postgres_db_password = null # module generates it with the ephemeral random_password
  }

  assert {
    condition     = google_secret_manager_secret_version.postgres_password_wo.secret_data == null
    error_message = "secret_data must stay null: the value is written only through secret_data_wo"
  }

  assert {
    condition     = !strcontains(nonsensitive(jsonencode(google_compute_instance.postgres)), "DB_PASSWORD='")
    error_message = "startup script must not embed a password literal (it must fetch it from Secret Manager)"
  }
}

# A planned replacement re-attaches the SAME data disk to a new instance. Nothing here may
# make the instance own (and therefore delete) that disk, and the startup script must go
# through the disk guard instead of formatting unconditionally.
run "data_disk_is_attached_not_owned_by_the_instance" {
  command = plan

  assert {
    condition     = length(google_compute_instance.postgres.attached_disk) == 1
    error_message = "the instance must have exactly one attached (non-boot) disk: the data disk"
  }

  assert {
    condition     = google_compute_instance.postgres.attached_disk[0].source == google_compute_disk.postgres_data.id
    error_message = "the attached disk must be the module's own google_compute_disk.postgres_data"
  }

  assert {
    condition     = google_compute_instance.postgres.attached_disk[0].device_name == "postgres-data"
    error_message = "device_name postgres-data creates /dev/disk/by-id/google-postgres-data, which the startup script mounts"
  }

  assert {
    condition     = length(google_compute_instance.postgres.scratch_disk) == 0
    error_message = "no scratch disk: it would be lost on replacement"
  }

  assert {
    condition     = google_compute_instance.postgres.boot_disk[0].source != google_compute_disk.postgres_data.id
    error_message = "the data disk must not be the boot disk (boot disks are deleted with the instance)"
  }
}

run "startup_script_never_formats_unconditionally" {
  command = plan

  assert {
    condition     = strcontains(nonsensitive(google_compute_instance.postgres.metadata_startup_script), "pg_disk_prepare")
    error_message = "startup script must call the disk guard"
  }

  assert {
    condition     = strcontains(nonsensitive(google_compute_instance.postgres.metadata_startup_script), "/dev/disk/by-id/google-postgres-data")
    error_message = "startup script must address the data disk by its stable by-id path, not /dev/sdX"
  }

  assert {
    condition     = !strcontains(nonsensitive(google_compute_instance.postgres.metadata_startup_script), "mkfs.ext4 -F \"/dev/")
    error_message = "the old unconditional mkfs.ext4 -F must be gone"
  }

  assert {
    condition     = strcontains(nonsensitive(google_compute_instance.postgres.metadata_startup_script), "postgres-sync-password")
    error_message = "the password sync service must be installed by the startup script"
  }
}

run "default_data_disk_is_blank_and_keeps_its_name" {
  command = plan

  assert {
    condition     = google_compute_disk.postgres_data.name == "pg-test-data" && google_compute_disk.postgres_data.snapshot == null
    error_message = "default: disk <instance>-data, no snapshot (renaming it would replace the data disk)"
  }
}

# Rollback path: a restored disk gets a new name (the old disk stays in GCP, out of state).
run "rollback_disk_from_snapshot_has_suffix" {
  command = plan

  variables {
    data_disk_snapshot    = "projects/test-project/global/snapshots/pg-test-data-pre-replace-1"
    data_disk_name_suffix = "-r1"
  }

  assert {
    condition     = google_compute_disk.postgres_data.name == "pg-test-data-r1"
    error_message = "restored disk must be named <instance>-data<suffix>"
  }

  assert {
    condition     = google_compute_disk.postgres_data.snapshot == "projects/test-project/global/snapshots/pg-test-data-pre-replace-1"
    error_message = "restored disk must be created from the given snapshot"
  }
}

run "ssh_cidrs_widen_to_slash_16_by_default" {
  command = plan

  variables {
    allow_ssh_from_cidrs = ["35.235.240.0/20"]
  }

  assert {
    condition     = google_compute_firewall.allow_ssh[0].source_ranges == toset(["35.235.0.0/16"])
    error_message = "default behaviour changed: entries must still widen to their /16"
  }
}

run "ssh_cidrs_exact_when_aggregation_off" {
  command = plan

  variables {
    allow_ssh_from_cidrs = ["35.235.240.0/20", "2001:db8::/32"]
    aggregate_ssh_cidrs  = false
  }

  assert {
    condition     = google_compute_firewall.allow_ssh[0].source_ranges == toset(["35.235.240.0/20"])
    error_message = "with aggregate_ssh_cidrs = false the rule must open exactly the given IPv4 CIDRs (IPv6 still dropped)"
  }
}
