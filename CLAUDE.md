# CLAUDE.md — gcp-postgres-terraform

## Terraform Rules (NON-NEGOTIABLE)

**Before every commit touching `*.tf` files:**

1. `terraform fmt -check -diff` — fix all formatting
2. `terraform init -backend=false` — verify syntax and variable references
3. `terraform validate` — verify all module references and outputs
4. `grep -rn 'backend "' .` — confirm ZERO backend blocks exist anywhere in the module (root or nested)

**Module constraint:** This repo is consumed as a git module. A module MUST NOT have a `backend` block. Backend is always provided by the consuming root module.

**Releases:** never tag by hand and never delete or move a tag. Versions come from git tags via semantic-release on push to `main` (see "Release Process" below and [RELEASE.md](RELEASE.md)). Before merging to `main`, the steps above must pass; after a release, update consuming repos to the new ref.

## Repository Structure

This repo follows the [HashiCorp standard module structure](https://developer.hashicorp.com/terraform/language/modules/develop/structure):
the root wraps a nested implementation so consumers can `source = "github.com/.../gcp-postgres-terraform?ref=v1.x"`.

```
gcp-postgres-terraform/
├── main.tf                 ← root wrapper: calls ./terraform and re-exports outputs
├── variables.tf            ← root variables (re-declared from nested)
├── versions.tf             ← provider version constraints
├── VERSION                 ← bumped by the release workflow's own PR (semantic-release; tags are the source of truth)
└── terraform/              ← nested implementation
    ├── postgres_module.tf  ← actual provisioning logic (compute, IAM, GCS, secrets)
    ├── variables.tf
    ├── outputs.tf
    ├── versions.tf
    ├── dev.tfvars / prod.tfvars
    ├── scripts/postgres_init.sh
    └── backend.tf.example  ← rename to backend.tf for local dev only
```

## Key Variables

| Variable | Required | Default | Description |
|---|---|---|---|
| `project_id` | Yes | — | GCP project |
| `instance_name` | Yes | — | PostgreSQL instance name (validated regex) |
| `vpc_name` | Yes | — | Existing VPC network name |
| `network_id` | Yes | — | Full VPC resource ID (required to avoid `count` non-determinism — see commit c78b1ba) |
| `subnet_id` | Yes | — | Full subnet resource ID (same reason as `network_id`) |
| `postgres_db_password` | No | `null` | Ephemeral; null = module generates it (write-only secret, never in state). Rotate via `postgres_db_password_version` |
| `pgvector_enabled` | No | `true` | Enable pgvector extension |
| `enable_backups` | No | `true` | Daily backups to GCS |
| `github_actions_backup_reader_sa` | No | `""` | GHA deploy SA email needing read access to the backup bucket |

**Note:** `github_actions_enabled` / `github_repo` appear in `*.tfvars` but are **not** module variables — there are no WIF resources in this repo. WIF is configured in the consuming root module (see [docs/CI-CD-SETUP.md](./docs/CI-CD-SETUP.md)).

## CI/CD Setup

**See [docs/CI-CD-SETUP.md](./docs/CI-CD-SETUP.md)** — required CI/CD steps for any repo
using this module with GitHub Actions + WIF. Covers project-level IAM (Step 1),
module configuration with `github_actions_backup_reader_sa` (Step 2), bucket-level
IAM bootstrap (Step 3), and terraform plan/apply (Step 4).

## CI Workflows (`.github/workflows/`)

| Workflow | Trigger | Purpose |
|---|---|---|
| `pre-commit.yml` | PR | Runs pre-commit hooks (fmt, validate, etc.) |
| `terraform-plan.yml` | manual | Terraform plan (disabled on PRs — see commit 9ecd9d0) |
| `terraform-apply.yml` | manual | Terraform apply |
| `release.yml` | push to main | semantic-release (reusable from public-workflows v2.2.0): tag, GitHub release, VERSION bump PR |
| `deploy-production.yml` | manual | Production deployment |
| `validate-deployment.yml` | post-deploy | Smoke-test deployed instance |

## Release Process

Releases are cut by **semantic-release** (`.github/workflows/release.yml` -> `DarojaAI/public-workflows` reusable v2.2.0), configured in `.releaserc.json` (conventionalcommits preset). The next version is computed from commits since the last tag that is an ancestor of `main` (v4.4.1 today). `VERSION` is bumped by the workflow's own PR; `package.json` "version" is not used.

| Commit | Release |
|---|---|
| `fix:` | patch |
| `feat:` | minor |
| `feat!:` / `fix!:` or a `BREAKING CHANGE:` footer | major |
| `docs:`, `chore:`, `refactor:`, `test:`, `ci:` | none |

Never delete or move release tags. The orphan tag `v4.5.0` (not an ancestor of `main`, pinned by wrapper v2.2.1) is ignored by the version computation; any release whose computed version is 4.5.0 fails ("Orphan tag v4.5.0 already exists"), which is why the v5 change must carry `feat!:` (squash subject) and a `BREAKING CHANGE:` footer. See docs/SECRETS-OUT-OF-STATE.md ("Release version").

### Check Current Version

```bash
cat VERSION
git describe --tags --abbrev=0 main
```

## Planned VM replacement (data safety)

The Postgres VM is replaced (destroy-then-create) whenever the rendered startup script changes. The data disk survives: `google_compute_disk.postgres_data` has `prevent_destroy`, is an `attached_disk` (never auto-deleted), and `terraform/scripts/disk_guard.sh` refuses to format a disk that holds data. Never re-add `create_before_destroy` to the instance (#69). Runbook, backups and restore drill: [docs/SECRETS-OUT-OF-STATE.md](docs/SECRETS-OUT-OF-STATE.md). Tests: `pytest -q tests`, `bats tests/shell`, `terraform test`.

## Secrets out of state (NON-NEGOTIABLE)

No secret value may land in Terraform state, plan or VM metadata. Secret Manager versions use `secret_data_wo` + `secret_data_wo_version` (never `secret_data`); generated passwords use `ephemeral "random_password"`; password variables are `ephemeral = true`; the VM startup script fetches the password from Secret Manager at boot (never templated in). Requires Terraform >= 1.11. `.github/scripts/check_secrets_out_of_state.py` enforces this in CI. Details and rotation: [docs/SECRETS-OUT-OF-STATE.md](docs/SECRETS-OUT-OF-STATE.md).
