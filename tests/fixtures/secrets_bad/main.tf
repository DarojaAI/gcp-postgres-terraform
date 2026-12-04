resource "random_password" "p" {
  length = 32
}

variable "db_password" {
  type = string
}

resource "google_secret_manager_secret_version" "v" {
  secret      = "x"
  secret_data = random_password.p.result
}

resource "google_compute_instance" "vm" {
  metadata_startup_script = templatefile("${path.module}/init.sh", {
    db_password = var.db_password
  })
}
