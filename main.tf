# ==============================================================================
# Core Infrastructure — Self-Hosted GitHub Actions Runner VM on GCP
# ==============================================================================
# Provisions one Shielded GCE VM running multiple concurrent
# GitHub Actions runner workers with persistent local build/dependency caches,
# least-privilege IAM (logging/monitoring write only), and deny-all-ingress
# firewall rules for IAP SSH on an existing VPC.
# ==============================================================================

locals {
  network_tag = "gha-runner"

  # Project APIs required by this stack (including monitoring.tf).
  required_apis = toset([
    "serviceusage.googleapis.com",
    "cloudresourcemanager.googleapis.com",
    "iam.googleapis.com",
    "compute.googleapis.com",
    "iap.googleapis.com",
    "oslogin.googleapis.com",
    "logging.googleapis.com",
    "monitoring.googleapis.com",
  ])

  # The VM identity writes host telemetry. Every workload on the VM can
  # potentially use this identity through the metadata server.
  vm_sa_roles = toset([
    "roles/logging.logWriter",
    "roles/monitoring.metricWriter",
  ])
}

# ==============================================================================
# 1. Required GCP Project APIs
# ==============================================================================

# Declaratively ensure required APIs are enabled. `disable_on_destroy = false`
# prevents `tofu destroy` from breaking unrelated services in the same project.
resource "google_project_service" "required_apis" {
  for_each = local.required_apis

  project                    = var.project_id
  service                    = each.value
  disable_dependent_services = false
  disable_on_destroy         = false
}

# ==============================================================================
# 2. Least-Privilege Service Account & IAM
# ==============================================================================

# Dedicated service account attached to the runner VM instead of the overly
# permissive Compute Engine default service account (which often carries Editor).
resource "google_service_account" "runner_vm" {
  project      = var.project_id
  account_id   = "gha-runner-vm-sa"
  display_name = "GitHub Actions Runner VM Service Account"
  description  = "Least-privilege service account for the persistent self-hosted GitHub Actions runner VM."

  depends_on = [
    google_project_service.required_apis["iam.googleapis.com"],
  ]
}

# Bind only Cloud Logging and Cloud Monitoring writer roles so the Ops Agent
# can emit guest metrics and syslog entries without granting GCP deploy access.
resource "google_project_iam_member" "runner_vm_roles" {
  for_each = local.vm_sa_roles

  project = var.project_id
  role    = each.value
  member  = "serviceAccount:${google_service_account.runner_vm.email}"

  depends_on = [
    google_project_service.required_apis["cloudresourcemanager.googleapis.com"],
    google_project_service.required_apis["logging.googleapis.com"],
    google_project_service.required_apis["monitoring.googleapis.com"],
  ]
}

# ==============================================================================
# 3. VPC Firewall Rules (Inbound Isolation + Explicit HTTPS Egress)
# ==============================================================================
# GitHub Actions self-hosted runners poll GitHub over outbound HTTPS (TCP 443)
# and NEVER require inbound webhooks or open public ports. All rules below are
# scoped via `target_tags = ["gha-runner"]` so they do not affect other VMs.

# Deny unsolicited IPv4 ingress ahead of the default-network rules.
# Review inherited policies and any higher-priority rules on the selected VPC.
resource "google_compute_firewall" "deny_unsolicited_ingress" {
  name        = "gha-runner-deny-all-ingress"
  project     = var.project_id
  network     = var.network
  description = "Deny unsolicited IPv4 ingress to the runner (subject to effective policy order)."
  direction   = "INGRESS"
  priority    = 1000

  source_ranges = ["0.0.0.0/0"]
  target_tags   = [local.network_tag]

  deny {
    protocol = "all"
  }

  depends_on = [
    google_project_service.required_apis["compute.googleapis.com"],
  ]
}

# Allow IAP TCP forwarding to port 22 before the IPv4 deny above.
resource "google_compute_firewall" "allow_iap_ssh" {
  name        = "gha-runner-allow-iap-ssh"
  project     = var.project_id
  network     = var.network
  description = "Allow SSH to the runner from Identity-Aware Proxy (35.235.240.0/20)."
  direction   = "INGRESS"
  priority    = 900

  source_ranges = ["35.235.240.0/20"]
  target_tags   = [local.network_tag]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }

  depends_on = [
    google_project_service.required_apis["compute.googleapis.com"],
  ]
}

# Allow HTTPS for GitHub and package downloads. This additive rule does not
# restrict other traffic permitted by the VPC's implied egress or other rules.
resource "google_compute_firewall" "allow_egress_https" {
  name        = "gha-runner-allow-egress-https"
  project     = var.project_id
  network     = var.network
  description = "Explicitly allow outbound HTTPS (443) from gha-runner VMs to GitHub and package/container registries."
  direction   = "EGRESS"
  priority    = 1000

  destination_ranges = ["0.0.0.0/0"]
  target_tags        = [local.network_tag]

  allow {
    protocol = "tcp"
    ports    = ["443"]
  }

  depends_on = [
    google_project_service.required_apis["compute.googleapis.com"],
  ]
}

# ==============================================================================
# 4. Self-Hosted Runner Compute Instance
# ==============================================================================

# Dedicated Shielded GCE VM hosting multiple systemd-managed runner workers.
# No GitHub registration tokens, PATs, or SSH private keys are ever passed into
# instance metadata or stored in OpenTofu state.
resource "google_compute_instance" "runner" {
  name                      = var.instance_name
  project                   = var.project_id
  zone                      = var.zone
  machine_type              = var.machine_type
  tags                      = [local.network_tag]
  allow_stopping_for_update = true

  # Single persistent boot disk (default 100 GiB pd-balanced):
  # Holds OS, pre-installed toolchains, Docker layers, and shared persistent
  # build caches (/var/cache/gha/{go-build,go-mod,uv,npm}). Because this disk
  # persists across CI jobs and VM reboots, Go/uv/npm/Docker caches stay warm
  # without the overhead of managing a separate attached disk or uploading/
  # downloading remote actions/cache archives on every workflow run.
  boot_disk {
    auto_delete = true

    initialize_params {
      image = "ubuntu-os-cloud/ubuntu-2404-lts-amd64"
      size  = var.boot_disk_size_gb
      type  = var.boot_disk_type
    }
  }

  network_interface {
    network    = var.network
    stack_type = "IPV4_ONLY"

    # The external IPv4 provides direct internet egress without a NAT gateway.
    access_config {}
  }

  # IAM limits what the attached identity can do with this OAuth scope.
  service_account {
    email  = google_service_account.runner_vm.email
    scopes = ["https://www.googleapis.com/auth/cloud-platform"]
  }

  # Enable Shielded VM protections (UEFI Secure Boot, virtual TPM, and boot
  # integrity verification) at zero additional compute cost.
  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  # Startup provisions the guest. Runner registration is separate and uses no
  # OpenTofu input or instance metadata for GitHub credentials.
  metadata = {
    enable-oslogin         = "TRUE"
    block-project-ssh-keys = "TRUE"
    serial-port-enable     = "FALSE"

    startup-script = templatefile("${path.module}/startup.sh", {
      runner_workers           = var.runner_workers
      go_private_module_prefix = var.go_private_module_prefix
    })
  }

  labels = {
    workload   = "gha-runner"
    managed_by = "opentofu"
  }

  lifecycle {
    precondition {
      condition     = startswith(var.zone, "${var.region}-")
      error_message = "zone must belong to region."
    }
  }

  depends_on = [
    google_project_service.required_apis["compute.googleapis.com"],
    google_project_service.required_apis["iap.googleapis.com"],
    google_project_service.required_apis["logging.googleapis.com"],
    google_project_service.required_apis["monitoring.googleapis.com"],
    google_project_service.required_apis["oslogin.googleapis.com"],
    google_project_iam_member.runner_vm_roles,
    google_compute_firewall.deny_unsolicited_ingress,
    google_compute_firewall.allow_iap_ssh,
    google_compute_firewall.allow_egress_https,
  ]
}
