# ==============================================================================
# Input Variables — Self-Hosted GitHub Actions Runner VM on GCP
# ==============================================================================
#
# SECURITY DESIGN NOTE — Why there is NO `github_token` variable here:
#   GitHub runner registration tokens, PATs, and SSH private keys are
#   intentionally NEVER accepted as OpenTofu variables or injected into GCE
#   instance metadata (`startup-script`). Anything passed via instance metadata
#   is stored in plaintext in OpenTofu state and readable from the GCE metadata
#   server (`metadata.google.internal`). Moreover, GitHub runner registration
#   tokens expire after 1 hour.
#
#   Instead, OpenTofu provisions the hardened VM and toolchains, and worker
#   registration (including target org/repo URL, runner labels, and runner
#   version) runs out-of-band over IAP-tunneled SSH via `scripts/register-workers.sh`
#   using a short-lived token entered at a silent prompt on the VM.
# ==============================================================================

# ------------------------------------------------------------------------------
# GCP Project & Location
# ------------------------------------------------------------------------------

variable "project_id" {
  description = "GCP project ID in which to provision the self-hosted GitHub Actions runner VM and supporting IAM/firewall resources. Override via terraform.tfvars or -var."
  type        = string
  default     = "your-gcp-project-id"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.project_id))
    error_message = "project_id must be 6–30 lowercase letters, digits, or hyphens, starting with a letter and ending with a letter or digit."
  }
}

variable "region" {
  description = "GCP region for the runner infrastructure (e.g., us-central1). README pricing uses us-central1 list rates."
  type        = string
  default     = "us-central1"

  validation {
    condition     = can(regex("^[a-z]+-[a-z0-9]+$", var.region))
    error_message = "region must be a valid GCP region identifier (e.g., us-central1)."
  }
}

variable "zone" {
  description = "GCP zone within `var.region` where the runner GCE instance and boot disk are created (e.g., us-central1-a)."
  type        = string
  default     = "us-central1-a"

  validation {
    condition     = can(regex("^[a-z]+-[a-z0-9]+-[a-z]$", var.zone))
    error_message = "zone must be a valid GCP zone identifier (e.g., us-central1-a)."
  }
}

# ------------------------------------------------------------------------------
# Compute Sizing & Storage
# ------------------------------------------------------------------------------

variable "instance_name" {
  description = "Hostname and GCE instance name for the self-hosted runner VM."
  type        = string
  default     = "gha-runner"

  validation {
    condition     = can(regex("^[a-z]([-a-z0-9]{0,61}[a-z0-9])?$", var.instance_name))
    error_message = "instance_name must be a valid GCE instance name (lowercase letters, digits, hyphens; 1-63 chars)."
  }
}

variable "machine_type" {
  description = "An x86-64 GCE machine type available in the configured zone. Defaults to e2-standard-4 (4 vCPUs, 16 GiB RAM)."
  type        = string
  default     = "e2-standard-4"
}

# Storage layout rationale:
#   This setup intentionally uses a single persistent GCE boot disk rather than
#   attaching a separate data volume. Unlike ephemeral GitHub-hosted runners
#   that discard all local state after every job, a GCE persistent boot disk
#   survives job completion and VM reboots, keeping `/var/cache/gha/*`
#   (Go build/module caches, uv, npm), `/opt/uv/python`, and Docker Buildx
#   layers warm with zero extra mount/fstab complexity.
variable "boot_disk_size_gb" {
  description = "Size in GiB of the persistent GCE boot disk for Ubuntu, toolchains, runner data, Docker images, and shared caches."
  type        = number
  default     = 100

  validation {
    condition     = var.boot_disk_size_gb >= 50 && floor(var.boot_disk_size_gb) == var.boot_disk_size_gb
    error_message = "boot_disk_size_gb must be an integer of at least 50 GiB."
  }
}

variable "boot_disk_type" {
  description = "GCE persistent disk type for the boot disk: pd-standard, pd-balanced (default), or pd-ssd."
  type        = string
  default     = "pd-balanced"

  validation {
    condition     = contains(["pd-standard", "pd-balanced", "pd-ssd"], var.boot_disk_type)
    error_message = "boot_disk_type must be one of: pd-standard, pd-balanced, pd-ssd."
  }
}

variable "root_disk_device" {
  description = "Root partition device label reported by the Ops Agent. Verify with findmnt -no SOURCE / and Cloud Monitoring."
  type        = string
  default     = "/dev/sda1"

  validation {
    condition     = can(regex("^/dev/[a-zA-Z0-9_./-]+$", var.root_disk_device))
    error_message = "root_disk_device must be a device path under /dev/."
  }
}

# ------------------------------------------------------------------------------
# Runner Concurrency & Go Private Module Scope
# ------------------------------------------------------------------------------

variable "runner_workers" {
  description = "Number of worker slots provisioned on the VM, from 1 to 4. Registration and removal are separate operations."
  type        = number
  default     = 2

  validation {
    condition     = var.runner_workers >= 1 && var.runner_workers <= 4 && floor(var.runner_workers) == var.runner_workers
    error_message = "runner_workers must be an integer between 1 and 4."
  }
}

variable "go_private_module_prefix" {
  description = "Go module path prefix written to GOPRIVATE and GONOSUMDB, such as github.com/OWNER. Leave empty to use the default Go proxy and checksum database."
  type        = string
  default     = ""

  validation {
    condition     = var.go_private_module_prefix == "" || (length(var.go_private_module_prefix) <= 255 && can(regex("^[a-z0-9]+([.-][a-z0-9]+)*\\.[a-z]{2,}(/[A-Za-z0-9._~-]+)*$", var.go_private_module_prefix)))
    error_message = "go_private_module_prefix must be empty or a module path prefix such as github.com/OWNER, without wildcards, commas, or a trailing slash."
  }
}

# ------------------------------------------------------------------------------
# Networking
# ------------------------------------------------------------------------------

variable "network" {
  description = "Existing auto-mode VPC name or self-link in this project. Firewall rules target instances bearing the gha-runner network tag."
  type        = string
  default     = "default"
}
