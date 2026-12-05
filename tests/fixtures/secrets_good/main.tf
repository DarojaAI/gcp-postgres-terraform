ephemeral "random_password" "p" {
  length = 32
}

variable "db_password" {
  type      = string
  ephemeral = true
  default   = null
}

variable "db_password_version" {
  type    = number
  default = 1
}

resource "google_secret_manager_secret_version" "v" {
  secret                 = "x"
  secret_data_wo         = coalesce(var.db_password, ephemeral.random_password.p.result)
  secret_data_wo_version = var.db_password_version
}

resource "google_compute_instance" "vm" {
  metadata_startup_script = templatefile("${path.module}/init.sh", {
    db_password_secret_id = "projects/p/secrets/s"
  })
}

locals {
  base = "https://example.com/a//b" # a comment with // inside
  boot = format("%s;", local.base)
}

resource "google_compute_instance" "vm2" {
  metadata = { url = "https://example.com", secret_ref = google_secret_manager_secret.s.id }
  metadata_startup_script = replace(file("${path.module}/templates/boot.tftpl"), "x", local.boot)
}

resource "google_secret_manager_secret" "s" {
  secret_id = "s"
}
