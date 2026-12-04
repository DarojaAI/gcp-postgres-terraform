# Proves no secret value reaches planned/applied resource attributes (state) or the
# VM startup script. google/http/null are mocked (no credentials needed); random is
# real so the ephemeral random_password path is exercised. Run: terraform test (>= 1.11).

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
