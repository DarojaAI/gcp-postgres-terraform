# =============================================================================
# GCP PostgreSQL on Compute Engine - Main Provisioning Module
# =============================================================================
# Creates a PostgreSQL instance on GCP Compute Engine with:
# - VPC network with subnet
# - Persistent data disk
# - PostgreSQL with configurable version and pgvector
# - Cloud NAT for internet access
# - VPC Access connector for Cloud Run
# - Automated backups to GCS
# - Disk snapshots for disaster recovery
# - Monitoring dashboards
# =============================================================================

# Fetch GitHub Actions runner IP ranges for firewall allowlisting
# Only when allow_github_actions_ingress is enabled
data "http" "github_actions_ips" {
  count = var.allow_github_actions_ingress ? 1 : 0
  url   = "https://api.github.com/meta"
  request_headers = {
    Accept = "application/vnd.github+json"
  }
}

# Extract and filter IPv4-only CIDRs from GitHub Actions IPs
# IPv4 CIDRs look like "13.64.0.0/11" - we aggregate to /16 blocks
# IPv6 addresses (containing ':') are filtered out as GCP firewall doesn't accept them
locals {
  github_actions_ipv4 = var.allow_github_actions_ingress ? [
    for cidr in jsondecode(data.http.github_actions_ips[0].response_body).actions :
    length(regexall(":", cidr)) > 0 ? "" : format("%s.0.0/16", join(".", slice(split(".", cidr), 0, 2)))
  ] : []
  github_actions_cidrs = slice(compact(distinct(local.github_actions_ipv4)), 0, min(5000, length(compact(distinct(local.github_actions_ipv4)))))

  # Process allow_ssh_from_cidrs: filter IPv6, aggregate to /16 unless aggregate_ssh_cidrs is
  # false (then each CIDR is used as given, e.g. exactly Google's IAP range), apply 5000 limit
  ssh_cidrs_raw = [
    for cidr in var.allow_ssh_from_cidrs :
    length(regexall(":", cidr)) > 0 ? "" : (
      var.aggregate_ssh_cidrs ? format("%s.0.0/16", join(".", slice(split(".", cidr), 0, 2))) : cidr
    )
  ]
  ssh_cidrs = slice(compact(distinct(local.ssh_cidrs_raw)), 0, min(5000, length(compact(distinct(local.ssh_cidrs_raw)))))
}

# NAT router lookup for preflight validation
# Router and NAT names follow gcp-vpc-egress-terraform naming as of
# vpc_egress v1.2.2 (#FIXME-mechanism: the upstream rename in v1.2.2 moved
# the prefix; older consumer refs must use the new names or vpc_egress
# apply --target=module.vpc_egress will fail at data-source lookup).
#   router = "router-{vpc_name}" (e.g., router-dev-nexus-dev-vpc)
#   nat    = "nat-{vpc_name}"    (e.g., nat-dev-nexus-dev-vpc)
#
# This was the pre-v1.2.2 contract (still pinned by older consumers
# on v1.2.x branch):
#   router = "{vpc_name}-router"
#   nat    = "{vpc_name}-nat"
#
# We do NOT maintain both names in a single data source. Releasing this
# fix as a minor version bump on top of v4.4.x because the upstream
# vpc_egress rename is irreversible at the resource level; any consumer
# pinned to vpc_egress < v1.2.2 should hold this module at the prior
# peer version.
data "google_compute_router_nat" "main" {
  count = var.enable_cloud_nat && !var.assign_external_ip ? 1 : 0
  # Use var.nat_project_id if set, otherwise fall back to var.project_id
  project = var.nat_project_id != "" ? var.nat_project_id : var.project_id
  region  = var.region
  router  = "router-${var.vpc_name}"
  name    = "nat-${var.vpc_name}"
}

# Enable required GCP APIs
resource "google_project_service" "compute" {
  project            = var.project_id
  service            = "compute.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "servicenetworking" {
  project            = var.project_id
  service            = "servicenetworking.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "vpcaccess" {
  project            = var.project_id
  service            = "vpcaccess.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "secretmanager" {
  project            = var.project_id
  service            = "secretmanager.googleapis.com"
  disable_on_destroy = false
}

# =============================================================================
# VPC Network (created and managed by vpc-infra module)
# =============================================================================

# Network and subnet IDs must be provided by the caller (e.g., GitHub Actions workflow).
# This ensures terraform count expressions are deterministic at plan time.
# The caller fetches existing IDs via gcloud and passes them as TF_VAR_network_id and TF_VAR_subnet_id.

# =============================================================================
# Firewall Rules
# =============================================================================

resource "google_compute_firewall" "allow_postgres" {
  project = var.project_id
  name    = "${var.instance_name}-allow-postgres"
  network = var.vpc_name

  allow {
    protocol = "tcp"
    ports    = ["5432"]
  }

  # Allow connections from:
  # 1. PostgreSQL subnet (VPC-internal)
  # 2. VPC connector CIDR (Cloud Run -> PostgreSQL)
  # 3. GitHub Actions runners (for CI/CD DBT validation)
  # 4. Extra external sources (if configured)
  # IPv6 entries are filtered out (empty strings removed by compact)
  source_ranges = compact(distinct(concat(
    [var.subnet_cidr],
    var.vpc_connector_cidr != "" ? [var.vpc_connector_cidr] : [],
    local.github_actions_cidrs,
    var.allow_postgres_from_cidrs
  )))
  target_tags = ["postgres-server"]
}

resource "google_compute_firewall" "allow_ssh" {
  project = var.project_id
  count   = length(var.allow_ssh_from_cidrs) > 0 ? 1 : 0
  name    = "${var.instance_name}-allow-ssh"
  network = var.vpc_name

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }

  source_ranges = local.ssh_cidrs
  target_tags   = ["postgres-server"]
}

resource "google_compute_firewall" "allow_egress" {
  project = var.project_id
  count   = var.enable_cloud_nat ? 1 : 0
  name    = "${var.instance_name}-allow-egress"
  network = var.vpc_name

  direction = "EGRESS"

  allow {
    protocol = "all"
  }

  destination_ranges = ["0.0.0.0/0"]
  target_tags        = ["postgres-server"]
}

# =============================================================================
# Cloud NAT (for outbound internet access)
# =============================================================================

# Cloud NAT and Router are now managed by vpc-infra module.

# =============================================================================
# VPC Access Connector (for Cloud Run to PostgreSQL access)
# =============================================================================
# Only create if not using existing VPC (to avoid conflicts)

# VPC Access Connector is now managed by vpc-infra module.
# Reference it via vpc_infra outputs: module.vpc.vpc_connector_name

# =============================================================================
# Cloud Storage for Backups
# =============================================================================

resource "google_storage_bucket" "postgres_backups" {
  project       = var.project_id
  name          = var.backup_bucket_name != "" ? var.backup_bucket_name : "${var.repo_prefix}-${var.environment}-postgres-backups"
  location      = var.region
  force_destroy = var.backup_bucket_force_destroy

  versioning {
    enabled = true
  }

  lifecycle_rule {
    condition {
      age = var.backup_retention_days
    }
    action {
      type = "Delete"
    }
  }

  lifecycle_rule {
    condition {
      num_newer_versions = 3
    }
    action {
      type = "Delete"
    }
  }

  uniform_bucket_level_access = true
}

# =============================================================================
# Persistent Data Disk
# =============================================================================

resource "google_compute_disk" "postgres_data" {
  project = var.project_id
  name    = "${var.instance_name}-data${var.data_disk_name_suffix}"
  type    = var.disk_type
  zone    = var.zone
  size    = var.disk_size_gb
  # Rollback only: create the disk from a snapshot (null = blank disk).
  snapshot = var.data_disk_snapshot != "" ? var.data_disk_snapshot : null
  labels = merge(var.labels, {
    instance = var.instance_name
    type     = "database"
    disk     = "data"
  })

  # The data disk outlives the VM. Destroying it (or replacing it: a changed `type`,
  # `zone`, `name` or `snapshot` forces a new disk) must never be a side effect of an
  # apply. If you really mean to delete the data, remove this block in a reviewed PR
  # first. Consumers that run `terraform destroy` on the whole stack will be stopped
  # here by design; see docs/SECRETS-OUT-OF-STATE.md (planned replacement runbook).
  lifecycle {
    prevent_destroy = true
  }
}

# =============================================================================
# Static IP Addresses
# =============================================================================

resource "google_compute_address" "postgres_ip" {
  project      = var.project_id
  name         = "${var.instance_name}-ip"
  address_type = "INTERNAL"
  subnetwork   = var.subnet_id
  region       = var.region
}

resource "google_compute_address" "postgres_external_ip" {
  project      = var.project_id
  count        = var.assign_external_ip ? 1 : 0
  name         = "${var.instance_name}-external-ip"
  address_type = "EXTERNAL"
  network_tier = "STANDARD"
  region       = var.region
}

# =============================================================================
# Service Account for PostgreSQL VM
# =============================================================================

resource "google_service_account" "postgres_vm" {
  project = var.project_id
  # GCP SA account_id limit is 30 chars
  # For names >30 chars, use first 27 chars + sha1[:3] suffix for uniqueness; otherwise truncate to 30
  account_id   = length(var.instance_name) > 30 ? substr(var.instance_name, 0, 27) + substr(sha1(var.instance_name), 0, 3) : substr(var.instance_name, 0, 30)
  display_name = "PostgreSQL VM - ${var.instance_name}"
  description  = "Service account for PostgreSQL VM ${var.instance_name}"
}

resource "google_storage_bucket_iam_member" "postgres_backup_writer" {
  bucket = google_storage_bucket.postgres_backups.name
  role   = "roles/storage.objectCreator"
  member = "serviceAccount:${google_service_account.postgres_vm.email}"
}

resource "google_storage_bucket_iam_member" "postgres_backup_reader" {
  bucket = google_storage_bucket.postgres_backups.name
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${google_service_account.postgres_vm.email}"
}

# Grant GitHub Actions deploy SA read access to backups (for terraform plan refresh).
# Controlled by var.github_actions_backup_reader_sa — set to the SA email used by GitHub Actions WIF.
resource "google_storage_bucket_iam_member" "github_actions_backup_reader" {
  count  = var.github_actions_backup_reader_sa != "" ? 1 : 0
  bucket = google_storage_bucket.postgres_backups.name
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${var.github_actions_backup_reader_sa}"
}

# =============================================================================
# Secret Manager Secrets for Credentials
# =============================================================================

resource "google_secret_manager_secret" "postgres_password" {
  project   = var.project_id
  secret_id = "${var.repo_prefix}-${var.environment}-postgres-password"
  replication {
    auto {}
  }
  depends_on = [google_project_service.secretmanager]
}

# The password never enters state or plan: it is generated by an ephemeral resource
# (or passed as an ephemeral variable) and written through the write-only argument
# secret_data_wo. Terraform cannot read it back, so the version is (re)written only
# when postgres_db_password_version changes. Rotation = bump that number.
ephemeral "random_password" "postgres" {
  length  = 32
  special = false # safe inside SQL and connection URIs without escaping
}

resource "google_secret_manager_secret_version" "postgres_password_wo" {
  secret                 = google_secret_manager_secret.postgres_password.id
  secret_data_wo         = coalesce(var.postgres_db_password, ephemeral.random_password.postgres.result)
  secret_data_wo_version = var.postgres_db_password_version
  # A rotation replaces the version resource: disable the old version instead of destroying it
  # (rollback stays possible; `latest` resolves to the newest enabled version).
  deletion_policy = "DISABLE"

  lifecycle {
    # Keep a readable version while a rotation replaces the old one.
    create_before_destroy = true
  }
}

resource "google_secret_manager_secret" "postgres_user" {
  project   = var.project_id
  secret_id = "${var.repo_prefix}-${var.environment}-postgres-user"
  replication {
    auto {}
  }
  depends_on = [google_project_service.secretmanager]
}

resource "google_secret_manager_secret_version" "postgres_user_wo" {
  secret                 = google_secret_manager_secret.postgres_user.id
  secret_data_wo         = var.postgres_db_user
  secret_data_wo_version = parseint(substr(md5(var.postgres_db_user), 0, 8), 16) # non-secret: version follows the value
  # A rotation replaces the version resource: disable the old version instead of destroying it
  # (rollback stays possible; `latest` resolves to the newest enabled version).
  deletion_policy = "DISABLE"

  lifecycle {
    create_before_destroy = true
  }
}

resource "google_secret_manager_secret" "postgres_db" {
  project   = var.project_id
  secret_id = "${var.repo_prefix}-${var.environment}-postgres-db"
  replication {
    auto {}
  }
  depends_on = [google_project_service.secretmanager]
}

resource "google_secret_manager_secret_version" "postgres_db_wo" {
  secret                 = google_secret_manager_secret.postgres_db.id
  secret_data_wo         = var.postgres_db_name
  secret_data_wo_version = parseint(substr(md5(var.postgres_db_name), 0, 8), 16) # non-secret: version follows the value
  # A rotation replaces the version resource: disable the old version instead of destroying it
  # (rollback stays possible; `latest` resolves to the newest enabled version).
  deletion_policy = "DISABLE"

  lifecycle {
    create_before_destroy = true
  }
}

resource "google_secret_manager_secret" "postgres_host" {
  project   = var.project_id
  secret_id = "${var.repo_prefix}-${var.environment}-postgres-host"
  replication {
    auto {}
  }
  depends_on = [google_project_service.secretmanager]
}

resource "google_secret_manager_secret_version" "postgres_host_wo" {
  secret                 = google_secret_manager_secret.postgres_host.id
  secret_data_wo         = google_compute_address.postgres_ip.address
  secret_data_wo_version = parseint(substr(md5(google_compute_address.postgres_ip.address), 0, 8), 16) # non-secret: version follows the value
  # A rotation replaces the version resource: disable the old version instead of destroying it
  # (rollback stays possible; `latest` resolves to the newest enabled version).
  deletion_policy = "DISABLE"

  lifecycle {
    create_before_destroy = true
  }
}

# -----------------------------------------------------------------------------
# postgres_port — stored in Secret Manager so cross-project consumers can
# reference it via a fully-qualified resource name (see
# google_secret_manager_secret_iam_member.cross_project_grants below).
# -----------------------------------------------------------------------------
resource "google_secret_manager_secret" "postgres_port" {
  project   = var.project_id
  secret_id = "${var.repo_prefix}-${var.environment}-postgres-port"
  replication {
    auto {}
  }
  depends_on = [google_project_service.secretmanager]
}

resource "google_secret_manager_secret_version" "postgres_port_wo" {
  secret                 = google_secret_manager_secret.postgres_port.id
  secret_data_wo         = tostring(var.postgres_port)
  secret_data_wo_version = parseint(substr(md5(tostring(var.postgres_port)), 0, 8), 16) # non-secret: version follows the value
  # A rotation replaces the version resource: disable the old version instead of destroying it
  # (rollback stays possible; `latest` resolves to the newest enabled version).
  deletion_policy = "DISABLE"

  lifecycle {
    create_before_destroy = true
  }
}

# =============================================================================
# Migration from v4.x: the five stateful secret versions (secret_data) are forgotten,
# not destroyed. Converting them in place would force replacement and destroy the old
# versions; the *_wo resources above are created as new versions instead (same values
# if the caller keeps passing the password). Old versions stay in Secret Manager until
# the owner disables or destroys them after rotation. These blocks can be deleted once
# every consumer has applied v5.
# =============================================================================

removed {
  from = google_secret_manager_secret_version.postgres_password

  lifecycle {
    destroy = false
  }
}

removed {
  from = google_secret_manager_secret_version.postgres_user

  lifecycle {
    destroy = false
  }
}

removed {
  from = google_secret_manager_secret_version.postgres_db

  lifecycle {
    destroy = false
  }
}

removed {
  from = google_secret_manager_secret_version.postgres_host

  lifecycle {
    destroy = false
  }
}

removed {
  from = google_secret_manager_secret_version.postgres_port

  lifecycle {
    destroy = false
  }
}

resource "google_secret_manager_secret_iam_member" "postgres_vm_secret_access" {
  secret_id = google_secret_manager_secret.postgres_password.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.postgres_vm.email}"
}

# -----------------------------------------------------------------------------
# Cross-project IAM grants for shared-DB consumers.
#
# Some services in *other* GCP projects need to read these Postgres secrets
# at runtime (e.g. `DarojaAI/research-orchestrator` after PR #42 consolidated
# its Cognee working DB onto this Postgres instance). The grant must live
# in this module — the one that owns the secrets — not in the consumer.
#
# Usage:
#   cross_project_iam_grants = {
#     "research-orchestrator" = {
#       project_number = "<orchestrator project number>"
#       member_format  = "serviceAccount"  # uses default Compute SA
#       role           = "roles/secretmanager.secretAccessor"
#     }
#   }
#
# Apply order: this IAM grant first, verify with
#   gcloud secrets get-iam-policy <secret-id>
# then deploy the consumer, then drop any duplicate IAM bindings the
# consumer's terraform used to emit.
# -----------------------------------------------------------------------------
resource "google_secret_manager_secret_iam_member" "cross_project_grants" {
  for_each = {
    for entry in flatten([
      for consumer, cfg in var.cross_project_iam_grants : [
        for secret_key in keys(local.postgres_secret_resource_ids) : {
          consumer   = consumer
          secret_key = secret_key
          secret_id  = local.postgres_secret_resource_ids[secret_key]
          member     = cfg.member_format == "serviceAccount" ? "serviceAccount:${cfg.project_number}-compute@developer.gserviceaccount.com" : cfg.member_format
          role       = cfg.role
        }
      ]
    ]) : "${entry.consumer}.${entry.secret_key}" => entry
  }

  secret_id = each.value.secret_id
  role      = each.value.role
  member    = each.value.member
}

locals {
  postgres_secret_resource_ids = {
    "postgres-host"     = google_secret_manager_secret.postgres_host.id
    "postgres-port"     = google_secret_manager_secret.postgres_port.id
    "postgres-db"       = google_secret_manager_secret.postgres_db.id
    "postgres-user"     = google_secret_manager_secret.postgres_user.id
    "postgres-password" = google_secret_manager_secret.postgres_password.id
  }
}

# =============================================================================
# PostgreSQL VM Instance
# =============================================================================

resource "google_compute_instance" "postgres" {
  project      = var.project_id
  name         = var.instance_name
  machine_type = var.machine_type
  zone         = var.zone

  can_ip_forward = true

  lifecycle {
    # NO create_before_destroy (issue #69). The data disk is attached read-write to the old
    # instance while a create-before-destroy replacement would try to attach it to the new
    # one, and a read-write persistent disk attaches to only one instance: the create
    # fails with a 409. (#54 added CBD for an assumed control-plane race; that was not the
    # cause.) Replacement is therefore destroy-then-create: the instance is deleted, the
    # data disk (attached_disk, never auto-deleted, prevent_destroy) is detached and kept,
    # the reserved internal IP is released back to its address resource, then the new
    # instance is created and re-attaches the same disk. Expect downtime for the duration.
    #
    # `metadata_startup_script` has ForceNew semantics (provider 7.x): any change to the
    # rendered script (this module's scripts/ directory included) replaces the VM. That is
    # safe only because scripts/disk_guard.sh refuses to format or re-initialise a disk that
    # already holds data; still treat every plan that says "must be replaced" as a planned
    # maintenance window (docs/SECRETS-OUT-OF-STATE.md).

    precondition {
      condition     = var.assign_external_ip || !var.enable_cloud_nat || length(data.google_compute_router_nat.main) > 0
      error_message = "Cloud NAT is required when assign_external_ip=false and enable_cloud_nat=true. Ensure NAT is configured in the VPC (set var.nat_project_id if NAT lives in a different project)."
    }
  }

  tags = ["postgres-server"]

  boot_disk {
    initialize_params {
      image = "ubuntu-os-cloud/ubuntu-2204-lts"
      size  = "20"
      type  = "pd-standard"
    }
  }

  attached_disk {
    source      = google_compute_disk.postgres_data.id
    device_name = "postgres-data"
  }

  network_interface {
    subnetwork = var.subnet_id
    network_ip = google_compute_address.postgres_ip.address

    dynamic "access_config" {
      for_each = var.assign_external_ip ? [1] : []
      content {
        nat_ip       = google_compute_address.postgres_external_ip[0].address
        network_tier = "STANDARD"
      }
    }
  }

  metadata = {
    enable-oslogin = var.enable_oslogin ? "TRUE" : "FALSE"
  }

  metadata_startup_script = templatefile("${path.module}/scripts/postgres_init.sh", {
    db_name               = var.postgres_db_name
    db_user               = var.postgres_db_user
    db_password_secret_id = google_secret_manager_secret.postgres_password.id
    postgres_version      = var.postgres_version
    backup_bucket         = google_storage_bucket.postgres_backups.name
    # Stable symlink created from attached_disk.device_name; never /dev/sdX (order not guaranteed).
    data_disk_device = "/dev/disk/by-id/google-postgres-data"
    enable_backups   = var.enable_backups
    backup_schedule  = var.backup_schedule
    # Script bodies embedded verbatim (they are plain shell/python, not templates).
    disk_guard_lib       = file("${path.module}/scripts/disk_guard.sh")
    scram_helper         = file("${path.module}/scripts/pg_scram_verifier.py")
    sync_script          = file("${path.module}/scripts/postgres-sync-password.sh")
    backup_script        = file("${path.module}/scripts/postgres-backup.sh")
    pgvector_enabled     = var.pgvector_enabled
    init_sql             = var.init_sql
    max_connections      = var.max_connections
    shared_buffers       = var.shared_buffers
    work_mem             = var.work_mem
    maintenance_work_mem = var.maintenance_work_mem
    log_all_statements   = var.log_all_statements
    retry_delay          = "2"
    internal_ip          = google_compute_address.postgres_ip.address
    INTERNAL_IP          = google_compute_address.postgres_ip.address
    subnet_cidr          = var.subnet_cidr
    postgres_port        = var.postgres_port
  })

  service_account {
    email  = google_service_account.postgres_vm.email
    scopes = ["cloud-platform"]
  }

  scheduling {
    automatic_restart   = !var.preemptible
    on_host_maintenance = var.preemptible ? "TERMINATE" : "MIGRATE"
    preemptible         = var.preemptible
  }

  allow_stopping_for_update = true

  labels = merge(var.labels, {
    instance = var.instance_name
    type     = "database"
    role     = "postgresql"
  })

  depends_on = [
    google_project_service.compute,
    google_storage_bucket.postgres_backups,
    google_compute_disk.postgres_data,
    # Secret version must exist before boot: startup script fetches the
    # password from Secret Manager via the VM SA (issue #99).
    google_secret_manager_secret_version.postgres_password_wo
  ]
}

# =============================================================================
# Automated Disk Snapshots
# =============================================================================

resource "google_compute_resource_policy" "postgres_snapshot_policy" {
  project     = var.project_id
  region      = var.region
  name        = "${var.instance_name}-snapshots"
  description = "Daily snapshots of PostgreSQL data disk"

  snapshot_schedule_policy {
    schedule {
      daily_schedule {
        days_in_cycle = 1
        start_time    = "02:00"
      }
    }

    retention_policy {
      max_retention_days = var.snapshot_retention_days
    }

    snapshot_properties {
      storage_locations = [var.region]
    }
  }
}

resource "google_compute_disk_resource_policy_attachment" "postgres_snapshots" {
  project = var.project_id
  name    = google_compute_resource_policy.postgres_snapshot_policy.name
  disk    = google_compute_disk.postgres_data.name
  zone    = var.zone
}

# =============================================================================
# Monitoring (Optional)
# =============================================================================

resource "google_monitoring_dashboard" "postgres" {
  project = var.project_id
  count   = var.enable_monitoring ? 1 : 0

  # Keep this equal to what the Monitoring API stores, or every plan shows an
  # in-place update: the API adds plotType/targetAxis defaults and drops zero
  # zero-valued xPos/yPos, and etag/name are API-computed. Pinned by
  # tests/test_dashboard_json.py.
  dashboard_json = jsonencode({
    displayName = "PostgreSQL Dashboard - ${var.instance_name}"
    mosaicLayout = {
      columns = 12
      tiles = [
        {
          width  = 6
          height = 4
          widget = {
            title = "CPU Utilization"
            xyChart = {
              dataSets = [{
                plotType   = "LINE"
                targetAxis = "Y1"
                timeSeriesQuery = {
                  timeSeriesFilter = {
                    filter = "metric.type=\"compute.googleapis.com/instance/cpu/utilization\" AND resource.type=\"gce_instance\" AND resource.labels.instance_id=\"${google_compute_instance.postgres.instance_id}\""
                    aggregation = {
                      alignmentPeriod  = "60s"
                      perSeriesAligner = "ALIGN_MEAN"
                    }
                  }
                }
              }]
            }
          }
        },
        {
          xPos   = 6
          width  = 6
          height = 4
          widget = {
            title = "Disk Usage"
            xyChart = {
              dataSets = [{
                plotType   = "LINE"
                targetAxis = "Y1"
                timeSeriesQuery = {
                  timeSeriesFilter = {
                    filter = "metric.type=\"agent.googleapis.com/disk/percent_used\" AND resource.type=\"gce_instance\" AND resource.labels.instance_id=\"${google_compute_instance.postgres.instance_id}\""
                    aggregation = {
                      alignmentPeriod  = "60s"
                      perSeriesAligner = "ALIGN_MEAN"
                    }
                  }
                }
              }]
            }
          }
        }
      ]
    }
  })
}

resource "google_monitoring_alert_policy" "postgres_disk_usage" {
  project      = var.project_id
  count        = var.enable_monitoring && length(var.alert_notification_channels) > 0 ? 1 : 0
  display_name = "PostgreSQL Disk Usage High - ${var.instance_name}"
  combiner     = "OR"

  conditions {
    display_name = "Disk usage > ${var.disk_usage_alert_threshold}%"

    condition_threshold {
      filter          = "metric.type=\"agent.googleapis.com/disk/percent_used\" AND resource.type=\"gce_instance\" AND resource.labels.instance_id=\"${google_compute_instance.postgres.instance_id}\""
      duration        = "300s"
      comparison      = "COMPARISON_GT"
      threshold_value = var.disk_usage_alert_threshold

      aggregations {
        alignment_period   = "60s"
        per_series_aligner = "ALIGN_MEAN"
      }
    }
  }

  notification_channels = var.alert_notification_channels

  alert_strategy {
    auto_close = "86400s"
  }
}

