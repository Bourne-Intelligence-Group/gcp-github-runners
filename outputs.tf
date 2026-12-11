# ==============================================================================
# Outputs — Runner VM Connection & Observability Details
# ==============================================================================

output "instance_name" {
  description = "Name of the provisioned GCE GitHub Actions runner VM."
  value       = google_compute_instance.runner.name
}

output "zone" {
  description = "GCP zone where the runner VM is provisioned."
  value       = google_compute_instance.runner.zone
}

output "service_account_email" {
  description = "Email address of the dedicated least-privilege VM service account."
  value       = google_service_account.runner_vm.email
}

output "egress_mode" {
  description = "Configured outbound network egress path for the runner VM."
  value       = "ephemeral external IPv4 with direct internet egress subject to effective VPC policy"
}

output "external_ip" {
  description = "Ephemeral external IPv4 attached for direct internet egress."
  value       = google_compute_instance.runner.network_interface[0].access_config[0].nat_ip
}

output "ssh_command" {
  description = "IAP-tunneled SSH command for use after verifying the VM host key."
  value       = "gcloud compute ssh ${google_compute_instance.runner.name} --zone ${google_compute_instance.runner.zone} --project ${var.project_id} --tunnel-through-iap --strict-host-key-checking=yes"
}

output "monitoring_dashboard_id" {
  description = "Resource ID of the Cloud Monitoring dashboard for the runner VM."
  value       = google_monitoring_dashboard.gha_runner.id
}

output "monitoring_dashboard_url" {
  description = "Direct Cloud Console URL for the GitHub Actions runner Cloud Monitoring dashboard."
  value       = "https://console.cloud.google.com/monitoring/dashboards/builder/${basename(google_monitoring_dashboard.gha_runner.id)}?project=${var.project_id}"
}

output "logging_metric_names" {
  description = "Cloud Logging user metric names for estimated GitHub Actions job events."
  value = {
    jobs_started   = google_logging_metric.gha_jobs_started.name
    jobs_completed = google_logging_metric.gha_jobs_completed.name
  }
}
