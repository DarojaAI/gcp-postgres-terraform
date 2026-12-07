# =============================================================================
# GCP PostgreSQL on Compute Engine - Terraform Variables
# =============================================================================
# These variables configure the PostgreSQL provisioning.
# All names are auto-generated from var.instance_name to prevent collisions.

# =============================================================================
# Required Variables
# =============================================================================

variable "project_id" {
  description = "Google Cloud Project ID"
  type        = string
}

variable "repo_prefix" {
  description = "Repository/project prefix for resource naming (e.g., rag-research)"
  type        = string
  default     = "rag-research"
}

variable "environment" {
  description = "Environment name for resource naming (e.g., eai, prod)"
  type        = string
  default     = "prod"
}

variable "instance_name" {
  description = "Name for this PostgreSQL instance (used as prefix for instance-specific resources)"
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{2,}[a-z0-9]$", var.instance_name))
    error_message = "Instance name must start and end with lowercase letter or number, contain only lowercase letters, numbers, and hyphens, and be at least 4 characters."
  }
}

# =============================================================================
# Region and Zone
# =============================================================================

variable "region" {
  description = "Google Cloud region for deployment"
  type        = string
  default     = "us-central1"
}

variable "zone" {
  description = "Google Cloud zone (must be within region, e.g. us-central1-b)"
  type        = string
  default     = "us-central1-b"
}

# =============================================================================
# PostgreSQL Configuration
# =============================================================================

variable "postgres_version" {
  description = "PostgreSQL major version"
  type        = string
  default     = "15"

  validation {
    condition     = contains(["14", "15", "16"], var.postgres_version)
    error_message = "PostgreSQL version must be 14, 15, or 16."
  }
}

variable "postgres_db_name" {
  description = "PostgreSQL database name"
  type        = string
  default     = "postgres"
}

variable "postgres_db_user" {
  description = "PostgreSQL database user"
  type        = string
  default     = "postgres"
}


variable "postgres_port" {
  description = "PostgreSQL port"
  type        = number
  default     = 5432
}

variable "postgres_db_password" {
  description = <<-EOT
    OPTIONAL. Database password supplied by the caller. Leave null (recommended):
    the module then generates the password with an ephemeral random_password and
    writes it to Secret Manager through a write-only argument, so it is never in
    Terraform state or plan. Declared ephemeral: it is never persisted either way.
    A caller-supplied value is only written when postgres_db_password_version changes.
  EOT
  type        = string
  default     = null
  sensitive   = true
  ephemeral   = true
}

variable "postgres_db_password_version" {
  description = <<-EOT
    Rotation counter for the password secret. The secret version is (re)written only
    when this number changes. Bump it (1 -> 2) to rotate: a new ephemeral password is
    generated, a new Secret Manager version is written and the VM syncs the database
    role to it (see docs/SECRETS-OUT-OF-STATE.md). Never decrease it.
  EOT
  type        = number
  default     = 1

  validation {
    condition     = var.postgres_db_password_version >= 1 && floor(var.postgres_db_password_version) == var.postgres_db_password_version
    error_message = "postgres_db_password_version must be a whole number >= 1."
  }
}

# =============================================================================
# Machine Configuration
# =============================================================================

variable "machine_type" {
  description = "Machine type for PostgreSQL VM (e2-micro for free tier)"
  type        = string
  default     = "e2-micro"

  validation {
    condition     = contains(["e2-micro", "e2-small", "e2-medium", "e2-standard-2", "e2-standard-4", "n1-standard-1", "n1-standard-2", "n2-standard-1", "n2-standard-2"], var.machine_type)
    error_message = "Machine type must be e2-micro, e2-small, e2-medium, e2-standard-2, e2-standard-4, n1-standard-1, n1-standard-2, n2-standard-1, or n2-standard-2."
  }
}

variable "disk_size_gb" {
  description = "Persistent disk size for PostgreSQL data in GB"
  type        = number
  default     = 30

  validation {
    condition     = var.disk_size_gb >= 10 && var.disk_size_gb <= 1000
    error_message = "Disk size must be between 10 and 1000 GB."
  }
}

variable "disk_type" {
  description = "Type of persistent disk"
  type        = string
  default     = "pd-balanced"

  validation {
    condition     = contains(["pd-standard", "pd-ssd", "pd-balanced"], var.disk_type)
    error_message = "Disk type must be pd-standard, pd-ssd, or pd-balanced."
  }
}

variable "data_disk_snapshot" {
  description = <<-EOT
    ROLLBACK ONLY. Self link or name of a snapshot to create the data disk from (see the rollback
    card in docs/SECRETS-OUT-OF-STATE.md). Empty (default) = a blank disk, formatted by the disk
    guard on first boot. Changing it on an existing disk would force a new disk, which
    prevent_destroy blocks: restore by `terraform state rm`-ing the old disk first, together with a
    new data_disk_name_suffix, so the old disk stays in GCP untouched.
  EOT
  type        = string
  default     = ""
}

variable "data_disk_name_suffix" {
  description = "ROLLBACK ONLY. Suffix appended to the data disk name (<instance_name>-data<suffix>), e.g. \"-r1\" for a disk restored from a snapshot. Leave empty normally."
  type        = string
  default     = ""

  validation {
    condition     = can(regex("^(-[a-z0-9]+)*$", var.data_disk_name_suffix))
    error_message = "data_disk_name_suffix must be empty or look like -r1 (lowercase letters, digits, hyphens)."
  }
}

variable "backup_bucket_force_destroy" {
  description = "Force destroy the backup bucket when running terraform destroy"
  type        = bool
  default     = true
}

variable "log_all_statements" {
  description = "Log all SQL statements (Warning: may contain sensitive data in logs)"
  type        = bool
  default     = false
}

# =============================================================================
# Networking
# =============================================================================

variable "vpc_name" {
  description = "Name of existing VPC network (created and managed by vpc-infra module)"
  type        = string

  validation {
    condition     = var.vpc_name != ""
    error_message = "vpc_name is required. This module expects VPC to be created by vpc-infra module. Pass module.vpc.vpc_name from vpc-infra output."
  }
}

variable "subnet_name" {
  description = "Name of existing subnet (created and managed by vpc-infra module)"
  type        = string
  default     = ""
}

variable "network_id" {
  description = "Full resource ID of VPC network (required for deterministic terraform plan)"
  type        = string

  validation {
    condition     = var.network_id != ""
    error_message = "network_id is required. The caller must fetch the network ID and pass it via TF_VAR_network_id."
  }
}

variable "subnet_id" {
  description = "Full resource ID of subnet (required for deterministic terraform plan)"
  type        = string

  validation {
    condition     = var.subnet_id != ""
    error_message = "subnet_id is required. The caller must fetch the subnet ID and pass it via TF_VAR_subnet_id."
  }
}

variable "subnet_cidr" {
  description = "CIDR range of the subnet (required for firewall rules to allow VPC-internal connections)"
  type        = string

  validation {
    condition     = can(cidrhost(var.subnet_cidr, 0))
    error_message = "subnet_cidr must be a valid CIDR range (e.g., '10.0.0.0/24')"
  }
}

variable "vpc_connector_cidr" {
  description = "DEPRECATED: VPC connector is now created by vpc-infra module. This variable is ignored."
  type        = string
  default     = "10.10.2.0/28"
}

variable "allow_postgres_from_cidrs" {
  description = "List of CIDR ranges allowed to connect to PostgreSQL (empty = VPC only). Example: ['1.2.3.4/32'] for single IP"
  type        = list(string)
  default     = []
}

variable "allow_ssh_from_cidrs" {
  description = "List of CIDR ranges allowed to SSH to PostgreSQL VM (empty = disabled)"
  type        = list(string)
  default     = []
}

variable "aggregate_ssh_cidrs" {
  description = "Widen each allow_ssh_from_cidrs entry to its /16 (default, keeps long lists under the firewall's source-range limit). Set false to use each CIDR exactly as given, e.g. only Google's IAP range 35.235.240.0/20."
  type        = bool
  default     = true
}

variable "assign_external_ip" {
  description = "Assign an external (public) IP to the PostgreSQL VM. Enable if you need direct access from outside VPC."
  type        = bool
  default     = false
}

variable "vpc_connector_min_instances" {
  description = "Minimum instances for VPC connector"
  type        = number
  default     = 2
}

variable "vpc_connector_max_instances" {
  description = "Maximum instances for VPC connector"
  type        = number
  default     = 3
}

# =============================================================================
# Backup Configuration
# =============================================================================

variable "enable_backups" {
  description = "Enable daily automatic PostgreSQL backups to GCS"
  type        = bool
  default     = true
}

variable "backup_bucket_name" {
  description = "Name of GCS bucket for backups (auto-generated if empty)"
  type        = string
  default     = ""
}

variable "backup_retention_days" {
  description = "Number of days to retain backups"
  type        = number
  default     = 30

  validation {
    condition     = var.backup_retention_days >= 7 && var.backup_retention_days <= 365
    error_message = "Backup retention must be between 7 and 365 days."
  }
}

variable "backup_schedule" {
  description = "Cron schedule for automated backups (default: 2am UTC daily)"
  type        = string
  default     = "0 2 * * *"
}

variable "snapshot_retention_days" {
  description = "Number of days to retain disk snapshots"
  type        = number
  default     = 30

  validation {
    condition     = var.snapshot_retention_days >= 7 && var.snapshot_retention_days <= 365
    error_message = "Snapshot retention must be between 7 and 365 days."
  }
}

# =============================================================================
# Monitoring
# =============================================================================

variable "enable_monitoring" {
  description = "Enable Cloud Monitoring dashboards and alerts for PostgreSQL"
  type        = bool
  default     = true
}

variable "disk_usage_alert_threshold" {
  description = "Disk usage percentage threshold for alerts"
  type        = number
  default     = 80

  validation {
    condition     = var.disk_usage_alert_threshold > 0 && var.disk_usage_alert_threshold <= 100
    error_message = "Alert threshold must be between 1 and 100."
  }
}

variable "alert_notification_channels" {
  description = "List of notification channel IDs for alerts (from GCP Monitoring)"
  type        = list(string)
  default     = []
}

# =============================================================================
# PostgreSQL Configuration (runtime)
# =============================================================================

variable "max_connections" {
  description = "Maximum number of concurrent PostgreSQL connections"
  type        = number
  default     = 100
}

variable "shared_buffers" {
  description = "PostgreSQL shared_buffers setting (e.g., '256MB')"
  type        = string
  default     = "256MB"
}

variable "work_mem" {
  description = "PostgreSQL work_mem setting (e.g., '4MB')"
  type        = string
  default     = "4MB"
}

variable "maintenance_work_mem" {
  description = "PostgreSQL maintenance_work_mem setting (e.g., '64MB')"
  type        = string
  default     = "64MB"
}

# =============================================================================
# Schema Injection
# =============================================================================

variable "init_sql" {
  description = "SQL to run after PostgreSQL and pgvector are installed (schema creation, extensions, etc.). Can be multi-statement."
  type        = string
  default     = ""
  # Example: "CREATE EXTENSION IF NOT EXISTS vector; CREATE TABLE..."
}

variable "pgvector_enabled" {
  description = "Enable pgvector extension for vector similarity search"
  type        = bool
  default     = true
}

# =============================================================================
# Labels
# =============================================================================

variable "labels" {
  description = "Labels to apply to all resources (application and managed_by are auto-set)"
  type        = map(string)
  default     = {}
}

# =============================================================================
# Advanced
# =============================================================================

variable "enable_cloud_nat" {
  description = "Enable Cloud NAT for outbound internet access (required if VM has no public IP)"
  type        = bool
  default     = true
}

variable "preemptible" {
  description = "Use preemptible VM (lower cost but may be terminated by GCP)"
  type        = bool
  default     = false
}

variable "github_actions_backup_reader_sa" {
  description = "GitHub Actions deploy SA email that needs read access to the backup bucket (e.g. github-actions-deploy@<project>.iam.gserviceaccount.com). When empty, no additional IAM grant is created."
  type        = string
  default     = ""
}

variable "nat_project_id" {
  description = "Project containing the Cloud NAT router (defaults to var.project_id)"
  type        = string
  default     = ""
}

variable "allow_github_actions_ingress" {
  description = "Allow GitHub Actions runners to connect to PostgreSQL. When true, fetches GitHub IP ranges and adds them to the firewall rule. Default false."
  type        = bool
  default     = false
}

variable "enable_oslogin" {
  description = "Enable OS Login for SSH access (alternative to managing SSH keys)"
  type        = bool
  default     = true
}

# =============================================================================
# Cross-project IAM grants (shared-DB pattern)
# =============================================================================
# Map keyed by consumer name (free-form, used as the for_each key for
# google_secret_manager_secret_iam_member.cross_project_grants). Each value
# is the configuration needed to grant one cross-project service account
# secretAccessor on every Postgres secret this module owns.
#
# The IAM binding lives here — in the module that owns the secrets —
# not in the consumer's terraform. This keeps a single source of truth for
# who can read these secrets and avoids the apply-order footgun of
# duplicating the binding in multiple consumer repos.
#
# Example (research-orchestrator consolidating its Cognee DB onto this
# Postgres, per rag_research_tool#1354 + research-orchestrator#42):
#
#   cross_project_iam_grants = {
#     "research-orchestrator" = {
#       project_number = "123456789012"  # GCP project number of orchestrator
#       member_format  = "serviceAccount"  # use default Compute SA
#       role           = "roles/secretmanager.secretAccessor"
#     }
#   }
#
# For non-Compute SAs pass the full principal literal, e.g.
#   member_format = "serviceAccount:my-sa@my-project.iam.gserviceaccount.com"
#
# IMPORTANT: Avoid the default Compute Engine SA
# (serviceAccount:<project_number>-compute@developer.gserviceaccount.com).
# It carries broad default scopes (roles/compute.osLogin, roles/editor) and
# violates least privilege. Always pass a dedicated service account with only
# the permissions your workload needs.
#
# Example — dedicated SA:
#
#   cross_project_iam_grants = {
#     "my-app" = {
#       project_number = var.consumer_project_number
#       member_format  = "serviceAccount:my-app-consumer@${var.consumer_project_number}.iam.gserviceaccount.com"
#       role           = "roles/secretmanager.secretAccessor"
#     }
#   }
variable "cross_project_iam_grants" {
  description = "Map of consumer name -> IAM grant config for cross-project secret access. Avoid the default Compute SA — use a dedicated service account with minimal scopes."
  type = map(object({
    project_number = string
    member_format  = string
    role           = string
  }))
  default = {}
}

variable "dev_nexus_secret_reader_sa" {
  description = "Service account email that needs read access to project-wide Secret Manager metadata (rotation dates, version counts). Grants `roles/secretmanager.viewer`; not `secretAccessor` because the consumer (dev-nexus) needs metadata only, not secret values. When empty, no IAM grant is created. e.g., 'dev-nexus-sa@globalbiting-dev.iam.gserviceaccount.com'."
  type        = string
  default     = ""
}
