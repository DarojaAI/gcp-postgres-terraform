# Terraform Requirements

terraform {
  # >= 1.11: write-only arguments (secret_data_wo) and ephemeral resources/variables.
  required_version = ">= 1.11"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 7.0" # write-only secret_data_wo needs >= 6.23
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.7" # ephemeral random_password
    }
    http = {
      source  = "hashicorp/http"
      version = "~> 3.0"
    }
    null = {
      source  = "hashicorp/null"
      version = "~> 3.0"
    }
  }
}

# Note: Provider is configured by the consuming module.
# The consuming application's main.tf should configure the Google provider.
