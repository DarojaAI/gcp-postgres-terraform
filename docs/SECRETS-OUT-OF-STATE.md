# Secrets out of state

Goal: Terraform state, plans and VM metadata hold no secret values, so a read-only planner (state read + `roles/viewer`) can preview without being able to read secrets.

| Path | Before (v4.5.0) | Now (v5.0.0) |
|---|---|---|
| Secret Manager password version | `secret_data` (value in state) | `secret_data_wo` + `secret_data_wo_version` (write-only) |
| Password generation | caller `random_password` resource (state) | `ephemeral "random_password"` in the module, or an ephemeral caller value |
| VM startup script / metadata | password templated in (readable with `compute.instances.get`) | not present; script fetches it at boot with the VM service account |
| `postgres_db_password` variable | required, sensitive | optional (default `null`), `ephemeral = true` |
| Outputs | secret IDs and redacted URIs only | unchanged (none carry values) |

Requirements: Terraform >= 1.11, google provider >= 6.23 (module pins `~> 7.0`), random >= 3.7.

## Rotate

1. Bump `postgres_db_password_version` (for example 1 to 2) and apply. Terraform generates a new password ephemerally and writes a new secret version (the old version is destroyed after the new one exists).
2. Within 5 minutes the VM timer `postgres-sync-password.timer` sees the role no longer accepts the latest version and runs `ALTER ROLE`. Force it with `sudo systemctl start postgres-sync-password.service`.
3. Restart consumers so they re-read `latest` (Cloud Run: deploy a new revision).

Between steps 1 and 2 new connections with the new password fail; plan rotations for a quiet window. Terraform cannot see the value, so a changed secret is never detected: always bump the version.

## Migrating from v4.x

- Upgrading creates five new `*_wo` secret versions and forgets the old ones with `removed` blocks (`destroy = false`): no version is destroyed, and the old versions stay enabled in Secret Manager until the owner disables or destroys them after rotation. If the caller keeps passing the current password, its value is unchanged. If the caller stops passing it, a new password is generated and the VM syncs the role to it. Later rotations replace the `*_wo` version (create-before-destroy), which is a destroy in the plan by design.
- The VM `metadata_startup_script` changes (password-free, adds the sync timer): an in-place update, which stops and starts the VM once. Steps are sentinel-guarded so data is untouched. Check the plan shows `update in-place`, never `must be replaced`, for `google_compute_instance.postgres`.
- State and its old object versions still hold the previous values: rotate every affected secret after cutover and purge old state versions (see the consumer's runbook).

## CI guard

`.github/scripts/check_secrets_out_of_state.py` fails the build on: `secret_data` in a secret version, a non-ephemeral `random_password` resource, a secret-looking variable that is not ephemeral, a password value passed to `templatefile()`, or a password interpolated into a templated script. `terraform/tests/secrets_out_of_state.tftest.hcl` plans with a canary password and asserts it appears nowhere in planned or applied attributes.
