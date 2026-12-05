# Breaking Changes - v5.0.0 (secrets out of state, planned VM replacement)

Runbook: [docs/SECRETS-OUT-OF-STATE.md](docs/SECRETS-OUT-OF-STATE.md). Nothing changes for a consumer until it bumps its pin.

1. **The Postgres VM is replaced once** (destroy-then-create). Take a snapshot and a dump and pass a restore drill first. The data disk is kept (`prevent_destroy`, attached not owned) and the new startup script never formats a disk that holds data.
2. **Never roll back to a pre-v5 ref while the VM is created**: the old script formats the re-attached data disk on a fresh boot disk.
3. Terraform >= 1.11. `postgres_db_password` is optional and `ephemeral`; secret versions are write-only `*_wo` resources (five new versions, the old ones forgotten in state, never destroyed). Rotation is `postgres_db_password_version`, applied within ~1 minute by an on-VM sync service.
4. The data disk has `lifecycle.prevent_destroy`: `terraform destroy` of the whole stack (and any plan that deletes or replaces the disk, for example a changed `disk_type`, `zone`, `data_disk_name_suffix` or `data_disk_snapshot`) **fails with an error by design**; nothing is deleted. To decommission a stack on purpose, take a snapshot and dump first, then remove the `prevent_destroy` block in a reviewed change, or `terraform state rm` the disk to keep it outside Terraform. CI or automation that runs `terraform destroy` for ephemeral environments must be adjusted before it upgrades.
5. The instance is no longer `create_before_destroy` (#69).
6. `enable_backups` / `backup_schedule` now actually install a daily `pg_dump` cron (earlier versions had none).
7. Unchanged: the five secret containers and ids, `cross_project_iam_grants`, the dev-nexus viewer grant, the outputs `secret_full_resource_names` and `postgres_password_secret`.

---

# Breaking Changes - VPC Infrastructure Refactor

**Release**: v1.27.0
**Date**: 2026-04-26

## Summary

This release **requires vpc-infra module** and removes VPC creation fallback logic. This enforces the unified architecture and prevents configuration errors.

## What Changed

### ❌ No Longer Supported

1. **Standalone VPC creation**: Module no longer creates its own VPC network or subnets
2. **Cloud NAT management**: Cloud NAT is now managed by vpc-infra only
3. **VPC Access Connector creation**: Connector is created by vpc-infra (not this module)
4. Optional `vpc_name` and `subnet_name`: These are now **required**

### ✅ Now Required

```hcl
module "postgres" {
  source = "github.com/DarojaAI/gcp-postgres-terraform//terraform?ref=v1.27.0"

  # REQUIRED: Must be provided (created by vpc-infra)
  vpc_name    = module.vpc.vpc_name
  subnet_name = module.vpc.subnet_names[0]  # or your subnet name

  # ... other variables
}
```

### 🗑️ Removed Variables

- `subnet_cidr`: No longer used (subnet created by vpc-infra)
- `enable_cloud_nat`: Removed (Cloud NAT always created by vpc-infra)
- `vpc_connector_cidr`: Removed (connector created by vpc-infra)
- `vpc_connector_min_instances`: Removed (connector managed by vpc-infra)
- `vpc_connector_max_instances`: Removed (connector managed by vpc-infra)

### 🗑️ Removed Outputs

- `vpc_connector_name`: Use `module.vpc.vpc_connector_name` instead
- `vpc_connector_cidr`: Use `module.vpc.vpc_connector_cidr` (if exposed by vpc-infra)

## Migration Guide

### Before (Old Pattern)

```hcl
module "postgres" {
  source = "github.com/DarojaAI/gcp-postgres-terraform//terraform?ref=v1.26.0"

  project_id          = var.project_id
  instance_name       = "my-postgres"

  # Optional - created if empty
  vpc_name = ""  # Create new VPC
  subnet_cidr = "10.8.0.0/24"

  # VPC connector configured here
  vpc_connector_cidr = "10.8.1.0/28"
}
```

### After (New Pattern)

```hcl
# Step 1: Create VPC infrastructure
module "vpc" {
  source = "github.com/DarojaAI/vpc-infra//terraform?ref=v1.0.0"

  project_id  = var.project_id
  vpc_name    = "my-vpc"

  subnets = [
    {
      name = "postgres-subnet"
      cidr = "10.8.0.0/24"
    }
  ]
}

# Step 2: Reference VPC in PostgreSQL module
module "postgres" {
  source = "github.com/DarojaAI/gcp-postgres-terraform//terraform?ref=v1.27.0"

  project_id          = var.project_id
  instance_name       = "my-postgres"

  # REQUIRED: From vpc-infra
  vpc_name    = module.vpc.vpc_name
  subnet_name = module.vpc.subnet_names[0]

  # PostgreSQL config
  postgres_version = "15"
  postgres_db_name = "mydb"
}
```

## Why This Change

1. **Unified architecture**: VPC infrastructure now managed in one place (vpc-infra)
2. **Prevents bugs**: Can't accidentally reference non-existent VPC/connector
3. **Clearer intent**: Module explicitly depends on vpc-infra, not implicit
4. **Easier maintenance**: One source of truth for networking

## Dependencies

This version requires:
- `vpc-infra >= v1.0.0` (for VPC, subnets, Cloud NAT, VPC Access Connector)

## For Existing Projects

### If you created a VPC manually (not with vpc-infra):

You have two options:

**Option A: Create vpc-infra module (recommended)**
```bash
# Create vpc-infra repo locally
git clone https://github.com/DarojaAI/vpc-infra.git

# Deploy it once per GCP project
cd vpc-infra/terraform
terraform apply

# Then update your postgres module to reference it
```

**Option B: Stay on v1.26.0**
```hcl
module "postgres" {
  source = "github.com/DarojaAI/gcp-postgres-terraform//terraform?ref=v1.26.0"
  # Old pattern still works
}
```

## Support

- Questions? Check UNIFIED_INTEGRATION_GUIDE.md
- Issues? File GitHub issue with project name + terraform state snippet
- Migration help? See examples/ folder

## Rollback

If you need to revert to the old pattern:
```bash
git checkout v1.26.0
```

But note: v1.26.0 will NOT be maintained going forward. Plan migration to v1.27.0+.
