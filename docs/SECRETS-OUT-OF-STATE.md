# Secrets out of state and the planned Postgres VM replacement

This page lets you replace the Postgres VM once, on purpose, without losing data (v5.0.0), and rotate the database password afterwards.

Status 2026-12-04: written for PR #104 plus the data-safety follow-up. v5.0.0 is not released yet; nothing here has been applied anywhere. Tools in `scripts/` run on the owner's machine with the owner's `gcloud` credentials; CI never runs them.

## Quick start

> [!IMPORTANT]
> The VM is replaced because its startup script changes. The data disk is not touched, but you take a snapshot, a dump and a passed restore drill first. Rehearse the whole thing on dev before prod.

Set these once (details in [the variables table](#the-values-you-need)), then work down the list. Every command is `scripts/pg-replacement.sh <command>` from a checkout of this repo at the version you are deploying.

```bash
export PROJECT=<gcp-project> ZONE=<zone> INSTANCE=<vm-name> BUCKET=<backup-bucket> DB_NAME=<db> DISK=<data-disk-name>
```

1. 💻 [Rehearse on dev](#rehearse-on-dev), same steps, same commands. Do not continue until it passed.
2. 💻 Days before: [`preflight`, `backup`, `drill`](#before-the-window) and write down the `DRILL_RESULT` line.
3. 💻 In the window: stop everything that writes to the database, then `counts before.tsv`, `backup`, `snapshot`, `drill`.
4. 💻 [Plan, gate, apply](#replace-the-vm): the gate must print `0 blocking finding(s)`.
5. 💻 [Verify](#verify): `verify before.tsv` must print `ROW_COUNTS_MATCH`, then start the consumers.
6. 💻 Something wrong? [Roll back](#roll-back). Never roll back by pinning an older module version.

Other jobs: [Rotate the password](#rotate-the-password) · [Upgrade other consumers](#upgrade-other-consumers) · [Why it is safe](#why-the-replacement-is-data-safe)

## Contents

- [Quick start](#quick-start)
- Task cards
  - [Rehearse on dev](#rehearse-on-dev)
  - [Before the window](#before-the-window)
  - [Replace the VM](#replace-the-vm)
  - [Verify](#verify)
  - [Roll back](#roll-back)
  - [Rotate the password](#rotate-the-password)
  - [Upgrade other consumers](#upgrade-other-consumers)
- Explanations
  - [Why the replacement is data-safe](#why-the-replacement-is-data-safe)
  - [How backups work today](#how-backups-work-today)
  - [Alert on a failed or missing backup](#alert-on-a-failed-or-missing-backup)
  - [Release version](#release-version)
  - [Secrets out of state: what changed](#secrets-out-of-state-what-changed)
- Reference
  - [The values you need](#the-values-you-need)
  - [Expected plan lines](#expected-plan-lines)
  - [Files and tests](#files-and-tests)
  - [CI guard rules](#ci-guard-rules)

## Rehearse on dev

**When to use this:** before the first prod replacement, and again for any consumer that upgrades (#99 scoped "plan/apply validation on a dev environment").

**You need:** a dev instance of this module at the **same ref prod runs today**, holding some data (MLflow tables or any test tables), and the v5.0.0 release (branch code gets no cloud credentials, so the rehearsal runs after release, not from the PR branch).

Whether a dev instance exists could not be checked from the PR session (no cloud credentials, GitHub environments API blocked). `terraform/dev.tfvars` can stand one up (e2-small, 20 GB pd-standard, Postgres 15) after two fixes made in this PR: retention was 3 days (the module requires at least 7) and a literal `postgres_db_password`. You still supply `project_id`, which is a placeholder in that file.

1. Stand dev up at the current prod ref. Load test data and note `DRILL_RESULT` timings for its size.
2. Bump dev to v5.0.0 and run [Before the window](#before-the-window), [Replace the VM](#replace-the-vm) and [Verify](#verify) exactly as for prod, with the dev values.
3. Also rehearse [Roll back](#roll-back) once: restore from the dev snapshot into a `-r1` disk.

**Check it worked:** `verify` printed `ROW_COUNTS_MATCH`, `cluster-origin` read `reuse`, the consumer's deploy workflow waited for boot (see [consumers](#upgrade-other-consumers)).

**If it fails:** dev is the place to fix it. Do not touch prod.

## Before the window

**When to use this:** days before (steps 1 to 3) and again inside the window (steps 4 to 7).

**You need:** `gcloud` logged in with access to the VM (IAP ssh if there is no external IP: add `IAP=1`), `roles/compute.storageAdmin` or equivalent for snapshots, read access to the backup bucket.

1. Read-only checks. Stop if it prints `FAIL`. The last check is a **backup freshness gate**: the newest dump in the bucket must be at most `MAX_AGE_HOURS` (default 26) old, otherwise preflight ends with `FAIL`. A VM that predates v5 has no daily dump, so on it take one first (`scripts/pg-replacement.sh backup`, step 3) and then run preflight:
   ```bash
   scripts/pg-replacement.sh preflight     # same check alone: scripts/pg-replacement.sh fresh
   ```
2. Confirm which backups exist (see [How backups work today](#how-backups-work-today): on the old VM there is no daily dump, only disk snapshots):
   ```bash
   scripts/pg-replacement.sh latest
   gcloud compute snapshots list --project "$PROJECT" --filter="sourceDisk~$DISK" --sort-by=~creationTimestamp --limit=3
   ```
3. Restore drill. It restores the newest dump into a throwaway database `restore_drill_<time>` on the VM, compares exact row counts with the manifest taken at backup time, prints timings and drops the throwaway database:
   ```bash
   scripts/pg-replacement.sh backup     # first dump, if latest showed none
   scripts/pg-replacement.sh drill      # want: DRILL_RESULT verdict=PASS ... restore_s=<n>
   ```
4. **In the window**, after stopping all writers: record the row counts, then take the final dump and snapshot.
   ```bash
   scripts/pg-replacement.sh counts before.tsv
   scripts/pg-replacement.sh backup
   scripts/pg-replacement.sh snapshot   # prints SNAPSHOT_NAME=...; status must be READY
   ```
5. Drill against that final dump. `PASS` means the restored copy has the same row counts as `before.tsv`:
   ```bash
   scripts/pg-replacement.sh drill
   ```
6. Compare MLflow tables explicitly: `grep -E 'public\.(experiments|runs|metrics|latest_metrics|params|tags|registered_models|model_versions)\b' before.tsv`.
7. Keep `before.tsv`, the `SNAPSHOT_NAME` and the dump object name.

`scripts/pg-replacement.sh` with no arguments prints every command and variable.

**If it fails:** `FAIL: ... autoDelete=true` means the data disk would be deleted with the VM: stop and ask the owner. A drill `FAIL` means the dump is not trustworthy: take another dump and investigate before going on. "not enough free space" means the drill needs about six times the dump size on the data disk: use the scratch-instance drill below.

<details>
<summary>Drill on a scratch instance instead of the prod VM</summary>

Copy the dump to a dev bucket and run the drill there, so prod takes no restore load:

```bash
gcloud storage cp "gs://$BUCKET/pgbackup_${DB_NAME}_*" gs://<dev-bucket>/
BUCKET=<dev-bucket> INSTANCE=<dev-vm> PROJECT=<dev-project> ZONE=<dev-zone> scripts/pg-replacement.sh drill
```

Also prove the disk snapshot is usable: `gcloud compute disks create "$DISK-drill" --source-snapshot <SNAPSHOT_NAME> --zone "$ZONE"`, then delete that disk yourself afterwards.
</details>

## Replace the VM

**When to use this:** the window is open, writers are stopped, [Before the window](#before-the-window) step 7 is done.

**You need:** the consumer root module (for example dev-nexus `terraform/postgres.tf`) pointing at the new module or wrapper version, Terraform 1.11 or newer, and this repo checked out for `scripts/check_replacement_plan.py`.

1. Plan to a file and gate it:
   ```bash
   terraform plan -out=tfplan
   terraform show -json tfplan > plan.json
   python3 scripts/check_replacement_plan.py plan.json --allow-vm-replace
   ```
2. Read [Expected plan lines](#expected-plan-lines). The gate is an allowlist: it must end with `0 blocking finding(s)`, and anything it does not know fails, so an empty or non-plan JSON fails too. Anything about the data disk, the backup bucket, snapshots, the IP or a secret container is a stop.
3. **Confirm there is no unintended password rotation on this first apply.** The gate prints a `NOTE REMINDER` line because the password `_wo` version is created at cutover. The write-only value cannot be read from the plan, so check the inputs instead: the consumer must keep passing **the same `postgres_db_password`** it passes today and leave **`postgres_db_password_version` unchanged** (default `1`; never lower it). If the consumer stops passing the password (or passes a different one), the module generates or writes a new password, it becomes `latest`, and within about 30 seconds the sync service changes the database role's password: every client still holding the old one fails to reconnect. If you did not intend a rotation, fix the inputs and plan again. If you did, follow [Rotate the password](#rotate-the-password) ordering for the consumers.
4. Apply exactly that plan:
   ```bash
   terraform apply tfplan
   ```
5. Wait for boot. The startup script prints `[  OK  ] Started PostgreSQL Cluster <version>-main.` to the serial console when the cluster is up, and writes `/var/lib/postgres-setup/READY` at the very end:
   ```bash
   gcloud compute instances get-serial-port-output "$INSTANCE" --zone "$ZONE" --project "$PROJECT" | grep -E 'Started PostgreSQL Cluster|disk-guard|COMPLETED SUCCESSFULLY'
   ```

**Check it worked:** [Verify](#verify).

**If it fails:** if the apply fails with a 409 on the instance, the old VM was still being deleted: plan, gate and apply again. If the guard stops the boot (`REFUSING` in the log, no READY file) the data disk is untouched: read the message, fix, and see [Roll back](#roll-back).

> [!WARNING]
> `terraform apply` of a plan that says the data disk "must be replaced" or "will be destroyed" is blocked by `prevent_destroy`. Do not remove that block to get past it.

## Verify

**When to use this:** straight after the apply, before any consumer starts.

1. One command checks the boot result, disk label, cluster reuse, the sync timer, that the role logs in with the Secret Manager value, and that row counts equal the pre-replacement file:
   ```bash
   scripts/pg-replacement.sh verify before.tsv
   ```
2. Start the consumers in this order: database is verified, then the services that read the secret (Cloud Run: deploy a new revision so they re-read `latest`), then batch jobs.
3. MLflow: open the tracking UI, check the experiment list and the newest runs, and log one test metric. From a consumer host: `psql "host=<internal-ip> user=<db-user> dbname=<db> sslmode=prefer" -c 'select count(*) from experiments'` with the password from Secret Manager.

**Expected output:** `READY`, `reuse`, `pgdata`, `active`, `ROLE_LOGIN_OK`, `ROW_COUNTS_MATCH`.

**If it fails:** `cluster-origin` reading `fresh` means the new VM created an empty cluster on a blank disk: stop and go to [Roll back](#roll-back). Row counts differing: do not start consumers.

## Roll back

**When to use this:** verification failed or data looks wrong after the replacement.

> [!WARNING]
> Never roll back by pinning a module ref older than v5.0.0 while the VM is being created. The v4.x startup script runs `mkfs.ext4 -F` on a data disk when the fresh boot disk has no fstab entry: that is the data loss this work prevents. The same applies to any consumer still on v4.x if its VM is replaced for any reason.

You need the `SNAPSHOT_NAME` from [Before the window](#before-the-window) step 4. The old data disk is kept untouched in GCP throughout.

1. Create a disk from the snapshot, to prove it is readable before changing Terraform:
   ```bash
   gcloud compute disks create "$DISK-r1" --source-snapshot <SNAPSHOT_NAME> --zone "$ZONE" --project "$PROJECT"
   ```
2. Tell Terraform to forget the old disk and its snapshot-schedule attachment. This only edits state; nothing is deleted:
   ```bash
   terraform state list | grep -E 'google_compute_disk(_resource_policy_attachment)?\.postgres'
   terraform state rm '<address of google_compute_disk.postgres_data>' '<address of google_compute_disk_resource_policy_attachment.postgres_snapshots>'
   ```
3. Set `data_disk_snapshot = "<SNAPSHOT_NAME>"` and `data_disk_name_suffix = "-r1"` on the module (the wrapper must pass both through), then plan, gate and apply as in [Replace the VM](#replace-the-vm). The new disk is created from the snapshot, named `<instance>-data-r1`, and the VM re-attaches it. The ext4 label travels with the snapshot, so the guard reuses it.
4. Run [Verify](#verify) with the original `before.tsv`.

If the snapshot is also bad, restore the dump instead: let the module create an empty cluster on a blank disk, then `pg_restore` the dump (`gs://$BUCKET/pgbackup_<db>_<time>.dump`) and apply the matching `.globals.sql` with `psql -f`.

Deleting the old disk is a separate, later, owner-only decision.

## Rotate the password

**When to use this:** scheduled rotation, or after a suspected leak.

1. Bump `postgres_db_password_version` (for example 1 to 2) and apply. Terraform generates a new password ephemerally and writes a new Secret Manager version. The previous version is **disabled**, not destroyed (`deletion_policy = "DISABLE"`).
2. Wait up to about a minute. `postgres-sync-password.timer` runs every 30 seconds; when the role no longer accepts the latest version it sends a client-computed SCRAM verifier. Confirm:
   ```bash
   gcloud compute ssh "$INSTANCE" --zone "$ZONE" --project "$PROJECT" --command 'sudo journalctl -u postgres-sync-password -n 3 --no-pager'
   ```
   Want: `role <user> now matches the latest secret version`. Force a run with `sudo systemctl start postgres-sync-password.service`.
3. Only now restart consumers so they re-read `latest`.

Between step 1 and the sync, new connections using the new secret fail; after the sync, new connections using the old password fail. Open connections keep working until they reconnect. Restarting consumers before the sync makes them fetch a password the role does not accept yet. Terraform cannot see the value, so always bump the version. Roll a rotation back by re-enabling the previous version and bumping again.

## Upgrade other consumers

Each consumer upgrades on its own schedule with its own backup, rehearsal and window. Nothing changes for a consumer until it bumps its pin.

> [!IMPORTANT]
> A consumer still on v4.x loses data if its VM is replaced for any reason (the old script formats the re-attached disk). Take a snapshot and a dump before touching its VM at all.

| Consumer | Today | What to do |
|---|---|---|
| dev-nexus | `terraform/postgres.tf` → wrapper `postgres-platform` v2.2.1 → this module v4.5.0, instance `<repo_nickname>-<environment>-pg` | Bump the wrapper to a release that pins v5.0.0 and passes through `data_disk_snapshot` and `data_disk_name_suffix`; run this runbook with that instance's values |
| rag_research_tool | wrapper v2.0.9 | Same, on its own schedule |
| Cross-project secret readers (#87: research-orchestrator, intelligent-feed, others) | Reference the five secrets by resource name | No change needed; restart them after the password sync when the owner rotates or regenerates |

What does **not** change for consumers (checked against `main` and covered by `tests/test_replacement_safety.py`): the five secret containers and their ids, `cross_project_iam_grants`, the #96 dev-nexus viewer grant, and the outputs `secret_full_resource_names` and `postgres_password_secret`. The secret **versions** move to `*_wo` resources: five new versions are created and the old ones are forgotten in state, not destroyed.

What does change (breaking, v5.0.0): Terraform 1.11 or newer; `postgres_db_password` is optional and ephemeral (leave it unset to have the module generate it; if the caller stops passing the current password, a new one becomes `latest` and the VM syncs the role to it); the VM is replaced once; the data disk has `prevent_destroy`, so a consumer `terraform destroy` stops at it; the instance is no longer create-before-destroy.

**dev-nexus wait for boot.** Its deploy workflow (`terraform-apply-v2.yml`, around lines 520 to 560) gates on the wrapper output `vm_changed` and scans serial output for `PostgreSQL Cluster 15-main`. The new startup script still prints `[  OK  ] Started PostgreSQL Cluster <version>-main.` (the cluster is still `main` and the systemd unit is unchanged), so the scan matches. The module does not own `vm_changed`: the wrapper computes it from a plan-time `data "google_compute_instance"`, which on a replacement may still read the old instance and report `false`. Confirm that in the dev rehearsal; if it reports `false`, wait for `READY` with the serial-output command in [Replace the VM](#replace-the-vm) instead of relying on the flag.

## Why the replacement is data-safe

The instance is replaced when the rendered startup script changes (`metadata_startup_script` forces a new instance in provider 7.x). That is intended once, and safe only because of these guards:

| Risk | Guard | Where |
|---|---|---|
| New boot disk has no fstab, so the old script formatted the data disk | `pg_disk_prepare` never formats a device that has a signature, a partition table or non-zero data; it adopts an unlabelled ext4 disk only if `pg_data/PG_VERSION` exists (pre-v5 layout), labels it `pgdata` (no data written) and mounts by label | `terraform/scripts/disk_guard.sh`, tested in `tests/shell/replacement.bats` against real ext4 images |
| `initdb` on a data directory that already has a cluster | `pg_data_state`: empty means create, same major version means adopt (config-only cluster, then `data_directory` is pointed at the disk; a config that already points elsewhere is repaired with the same `sed`), anything else aborts with exit 4 | `setup_cluster` in `postgres_init.sh` |
| `initdb` interrupted (crash, reset) leaving a partial data directory that looks like a cluster | a marker file `/mnt/postgres-data/.pg-initdb-in-progress` is written only when the directory was empty and removed when initdb succeeded. If it is found, a directory holding only what initdb creates (template databases 1, 4, 5 only) is moved aside to `pg_data.incomplete-initdb.<time>` and initdb is retried; anything else aborts with exit 4. "Only what initdb creates" is strict: any `postmaster.opts`, more than one WAL segment, a `pg_controldata` state other than `shut down` or a checkpoint beyond initdb's first segment, or (when the marker predates this boot) any sign the cluster was ever started, counts as a real cluster Without the marker nothing is ever moved | `pg_initdb_marker_state` in `disk_guard.sh`, `setup_cluster` |
| `CREATE DATABASE` and `CREATE USER` on an existing cluster | `WHERE NOT EXISTS ... \gexec`; the role is created **without** a password | `create_db_and_role` |
| `init_sql` re-run on existing data | skipped when the cluster was adopted (`cluster-origin` is `reuse`) | step 15 |
| postgres uid differs on the new VM | ownership of the data directory is fixed with `chown` (metadata only) | `setup_cluster` |
| Data disk deleted with the VM or by an apply | `attached_disk` (never auto-deleted) and `prevent_destroy` on the disk | `postgres_module.tf`, `tests/test_replacement_safety.py` |
| 409 on replacement (#69) | The instance is destroy-then-create. A read-write persistent disk attaches to one instance, so create-before-destroy cannot work (#54 assumed a different cause). The name and the reserved internal IP are reused; the IP is its own resource | `postgres_module.tf` |
| Password in logs (review S1) | The role is created without a password; the sync service sends only a SCRAM verifier computed on the VM, with statement logging disabled for that session | `postgres-sync-password.sh`, `pg_scram_verifier.py` |
| Earlier step failing before the sync timer exists (S4) | The timer is installed first, every boot | top of `postgres_init.sh` |

Sentinel files live on the boot disk and vanish on replacement (e9a4045), so every step is safe on a fresh boot disk with the old data disk attached. The password handling keeps `$` safe (01f68be: SCRAM verifiers contain `$4096`): no `eval`, no unquoted expansion, the SQL is generated by Python and piped to `psql`.

Not carried over: edits made by hand to `/etc/postgresql` on the old VM live on the boot disk. `preflight` lists files changed after setup so you can port them into the module first.

## How backups work today

Checked in the code on 2026-12-04:

- **Disk snapshots exist.** `google_compute_resource_policy.postgres_snapshot_policy` takes a daily snapshot at 02:00 UTC and keeps `snapshot_retention_days`. Confirm with the `gcloud compute snapshots list` command in [Before the window](#before-the-window).
- **Daily `pg_dump` backups did not exist.** The README promised `terraform/scripts/backup.sh`, which is not in the repo, and `enable_backups` and `backup_schedule` were unused. The old init step only installed pgBackRest with an S3-type repository, no stanza and no cron.
- **v5.0.0 installs real dumps.** With `enable_backups = true` (default) the startup script writes `/opt/postgres-backup/backup.sh` and a cron entry for `backup_schedule` (default `0 2 * * *`), logging to `/var/log/postgres-backup.log`. Each run uploads `pgbackup_<db>_<time>.dump`, `.globals.sql` (roles without passwords) and `.counts.tsv`, and checks size and md5 after upload.
- **Dumps never touch the boot disk.** The work directory defaults to `/mnt/postgres-data/backup-work` on the data disk (created `0700`, owned by `postgres`; each run uses a private `0700` subdirectory; the script refuses to run if the data disk is not mounted). Dump files are never world-readable, including in the restore drill. The dump competes with the database for space on that disk: it needs about twice the database size free, and the script stops with a clear message otherwise. Uploads stay create-only (`ifGenerationMatch=0`).
A dump (or drill restore) that would leave less than 20% of the data filesystem free is skipped with `POSTGRES_BACKUP_FAILED`, and leftover `pgbackup.*` / `pgdrill.*` directories older than 24 hours (from a kill, OOM or reboot) are removed at the start of each run, only directly inside the work directory and never through symlinks.
- **Failed runs are loud.** Cron runs `backup.sh cron-run`. On failure it prints `POSTGRES_BACKUP_FAILED db=... bucket=... exit=...` to `/var/log/postgres-backup.log`, to syslog/journal (`logger -p user.crit -t postgres-backup`) and to the serial console. See [Alert on a failed or missing backup](#alert-on-a-failed-or-missing-backup).
- **Old VMs have no script**, which is why `pg-replacement.sh backup` pipes the script over ssh.
- Objects older than `backup_retention_days` are deleted by the bucket lifecycle rule; on-demand snapshots are not covered by the schedule's retention and stay until you delete them.

`cli/backup.py` (restored in 61d723c) already expects `/opt/postgres-backup/backup.sh` and a `gs://` line in its output, which the new script provides; its fallback file name and restore hint still say `.sql.gz`.

## Alert on a failed or missing backup

Two signals, because a cron job that never starts logs nothing:

1. **Failure marker (log-based alert).** Match the text `POSTGRES_BACKUP_FAILED`. The line reaches Cloud Logging only if the owner has enabled a collector; **this module does not enable one**, so check which applies before relying on it:
   - serial console: set instance or project metadata `serial-port-logging-enable=TRUE`; the line appears in log `compute.googleapis.com/serial_port_1_output`;
   - journal or syslog: appears in Cloud Logging only when the Ops Agent (or another collector) ships `/var/log/syslog` or the journal.

   Example log-based metric and alert (adapt the filter to the collector you enabled):
   ```bash
   gcloud logging metrics create postgres_backup_failed --project "$PROJECT" \
     --description "pg_dump cron failed on the Postgres VM" \
     --log-filter 'resource.type="gce_instance" AND textPayload:"POSTGRES_BACKUP_FAILED"'
   ```
   Then create an alerting policy on that metric (count > 0 over 5 minutes) with the owner's notification channel.
2. **Freshness (catches "cron never ran", a dead VM, or a collector that is not wired).** Run `scripts/pg-replacement.sh fresh` (or `postgres-backup.sh check-fresh 26` on the VM, or from any scheduler with read access to the bucket). It exits non-zero and prints `POSTGRES_BACKUP_STALE` when the newest dump is older than the limit. It is also part of `preflight`, so a replacement cannot start on a stale backup.

Without the metric or the scheduler, a failed backup is visible only in `/var/log/postgres-backup.log` on the VM.

## Release version

Releases come from semantic-release through `DarojaAI/public-workflows` v2.2.0, configured by `.releaserc.json`; see [RELEASE.md](../RELEASE.md).

- The last release is the newest tag that is an ancestor of `main`: v4.4.1. The orphan tag `v4.5.0` (1bd99b0) is not an ancestor, is ignored, and must not be deleted (wrapper v2.2.1 pins it).
- Without a breaking commit the computed version is 4.5.0, which collides with the orphan tag: this is why every release run since 2026-08-30 fails.
- With the `conventionalcommits` preset, `feat!:` in the squash subject alone gives 5.0.0, and so does a `BREAKING CHANGE:` footer. Both were run with the pinned plugin versions against a clone of `main` with all tags: result `The next release version is 5.0.0`; `v5.0.0` does not exist, so the reusable's orphan check passes.
- The PR therefore carries `feat!:` in its title and a `BREAKING CHANGE:` footer in its body. Merge it with squash, keeping both.

## Secrets out of state: what changed

Goal: Terraform state, plans and VM metadata hold no secret values, so a read-only planner cannot read secrets.

| Path | Before (v4.x) | Now (v5.0.0) |
|---|---|---|
| Secret Manager password version | `secret_data` (value in state) | `secret_data_wo` + `secret_data_wo_version` (write-only), old version disabled on rotation |
| Password generation | caller `random_password` resource (state) | `ephemeral "random_password"` in the module, or an ephemeral caller value |
| VM startup script and metadata | password templated in | not present; the sync service fetches it with the VM service account |
| `postgres_db_password` | required, sensitive | optional (default `null`), `ephemeral = true` |
| Role password | set by the init script | set by `postgres-sync-password` only |

State and its old object versions still hold earlier values: rotate every affected secret after cutover and purge old state versions.

## The values you need

| Variable | Where it comes from |
|---|---|
| `PROJECT`, `ZONE` | the consumer's tfvars (`project_id`, `zone`) |
| `INSTANCE` | `terraform output instance_name` |
| `BUCKET` | `terraform output backup_bucket_name` |
| `DISK` | `terraform output data_disk_name` (default `<instance>-data`) |
| `DB_NAME` | tfvars `postgres_db_name` |
| `IAP=1`, `DRY_RUN=1` | optional: IAP tunnel for ssh; print commands instead of running them |

New module variables: `data_disk_snapshot` and `data_disk_name_suffix` (rollback only), and the existing `enable_backups` and `backup_schedule`, now wired.

## Expected plan lines

For this module's resources in a consumer plan when moving from v4.x to v5.0.0 (the consumer adds its own lines):

```text
  # ...google_compute_instance.postgres must be replaced
-/+ resource "google_compute_instance" "postgres" {      # "-/+" = destroy then create, never "+/-"
      ~ metadata_startup_script = ... # forces replacement
  # ...google_secret_manager_secret_version.postgres_{password,user,db,host,port}_wo will be created
  # ...google_secret_manager_secret_version.postgres_{password,user,db,host,port} will no longer be managed by Terraform, but will not be destroyed
  # ...google_monitoring_dashboard.postgres[0] will be updated in-place          (only if enable_monitoring)
  # ...google_monitoring_alert_policy.postgres_disk_usage[0] will be updated in-place   (only if alert channels are set)
Plan: 6 to add, 0 to change, 1 to destroy.   (changes = 0, 1 or 2 with the monitoring lines)
```

The gate allows exactly these actions and fails on any other: the instance `["delete","create"]` (one, with `--allow-vm-replace`); `create` of the five `*_wo` versions; `forget` of the five old versions; `create` or `update` of the monitoring dashboard and alert policy; `update` of the snapshot policy; and `no-op` or `read` for everything else. `--allow-secret-version-delete` (rotation plans only) additionally allows replacing the **password** `_wo` version, never user, db, host or port. An in-place `update` of the instance is reported as a failure.

These must **not** appear with any action: `google_compute_disk.postgres_data`, `google_storage_bucket.postgres_backups`, `google_compute_resource_policy.postgres_snapshot_policy`, `google_compute_disk_resource_policy_attachment.postgres_snapshots`, `google_compute_address.postgres_ip`, the five `google_secret_manager_secret.postgres_*`, and no `will be destroyed` except the instance. `scripts/check_replacement_plan.py` enforces exactly this list, and `tests/test_plan_gate.py` tests the gate.

## Files and tests

| File | Purpose |
|---|---|
| `terraform/scripts/postgres_init.sh` | startup template: guard, cluster adopt, idempotent role and database, sync service, backup cron |
| `terraform/scripts/disk_guard.sh` | disk and data-directory decisions (embedded into the script) |
| `terraform/scripts/postgres-sync-password.sh`, `pg_scram_verifier.py` | password sync from Secret Manager |
| `terraform/scripts/postgres-backup.sh` | `backup`, `cron-run`, `counts`, `latest`, `check-fresh`, `drill` (cron on the VM, or piped over ssh) |
| `scripts/pg-replacement.sh` | owner commands used in this runbook |
| `scripts/check_replacement_plan.py` | plan gate |
| `.releaserc.json` | semantic-release configuration |

| Test | Run | Covers |
|---|---|---|
| `pytest -q tests` | CI | SCRAM verifier against the RFC 7677 vector, plan gate, static data-disk and consumer-contract checks, CI guard rules |
| `bats tests/shell` | CI | disk guard against real ext4 images, rendered startup script, `pg-replacement.sh` dry run |
| `terraform test` in `terraform/` | CI (Terraform 1.15) | no secret in planned attributes, data disk attached and not owned by the instance, rollback variables |

## CI guard rules

`.github/scripts/check_secrets_out_of_state.py` fails the build on:

| Rule | Violation |
|---|---|
| R1 | `secret_data` in a secret version, zonal or regional, or a missing `secret_data_wo` and version |
| R2 | a non-ephemeral `random_password` resource |
| R3 | a secret-looking variable that is not `ephemeral = true` |
| R4 | a password value passed to `templatefile()`, directly or through a local |
| R5 | a password interpolated into a template (`.sh .tpl .tftpl .tmpl .yaml .yml .json .cfg .conf`), including files reached through `file()` |
| R6 | a data source that reads a secret version |
| R7 | a password reaching `metadata` or `metadata_startup_script` by any route: reference, `file()`, `format()`, `replace()`, locals |

Comments are stripped with a string-aware scanner, so `//` or `#` inside a string can no longer hide the rest of a line.
