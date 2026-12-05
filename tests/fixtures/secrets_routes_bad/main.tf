variable "db_password" {
  type      = string
  ephemeral = true
}

locals {
  startup = "export PGPASSWORD=${var.db_password}"
  wrapped = format("%s;", local.startup)
}

data "google_secret_manager_secret_version" "pw" {
  secret = "x"
}

data "google_secret_manager_regional_secret_version_access" "pw2" {
  secret = "y"
}

resource "google_secret_manager_regional_secret_version" "r" {
  secret      = "z"
  secret_data = "x"
}

# `//` inside a string used to hide the rest of the line from the checker
resource "google_compute_instance" "a" {
  metadata = { url = "https://example.com", pw = var.db_password }
}

resource "google_compute_instance" "b" {
  metadata_startup_script = local.wrapped
}

resource "google_compute_instance" "c" {
  metadata_startup_script = replace(file("${path.module}/templates/boot.tftpl"), "x", "y")
}

resource "google_compute_instance" "d" {
  metadata = {
    startup = data.google_secret_manager_secret_version.pw.secret_data
  }
}
