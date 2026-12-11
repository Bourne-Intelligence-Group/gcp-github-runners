# ==============================================================================
# OpenTofu Version, Backend, and Provider Configuration
# ==============================================================================

terraform {
  required_version = ">= 1.8.0"

  # ----------------------------------------------------------------------------
  # State Backend
  # ----------------------------------------------------------------------------
  # Defaults to local state so this reference stack can be evaluated immediately
  # with `tofu init`. For team or production usage, uncomment the GCS backend
  # below and point it at a dedicated bucket with uniform bucket-level access,
  # public access prevention, and object versioning enabled.
  #
  # backend "gcs" {
  #   bucket = "your-gcp-project-id-tofu-state"
  #   prefix = "gha-runner-vm"
  # }

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.0"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
  zone    = var.zone
}
