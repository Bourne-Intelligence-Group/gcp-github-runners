# ==============================================================================
# Observability — Cloud Logging Job Metrics & Cloud Monitoring Dashboard
# ==============================================================================
# Uses the Ops Agent guest metrics and runner journal records alongside the
# Compute Engine CPU metric. Job event counts depend on log delivery and format.
# ==============================================================================

locals {
  instance_metric_scope = "resource.type=\"gce_instance\" AND resource.labels.instance_id=\"${google_compute_instance.runner.instance_id}\""
  monitoring_filters = {
    cpu_utilization     = "metric.type=\"compute.googleapis.com/instance/cpu/utilization\" AND ${local.instance_metric_scope}"
    load_1m             = "metric.type=\"agent.googleapis.com/cpu/load_1m\" AND ${local.instance_metric_scope}"
    load_5m             = "metric.type=\"agent.googleapis.com/cpu/load_5m\" AND ${local.instance_metric_scope}"
    load_15m            = "metric.type=\"agent.googleapis.com/cpu/load_15m\" AND ${local.instance_metric_scope}"
    memory_percent_used = "metric.type=\"agent.googleapis.com/memory/percent_used\" AND ${local.instance_metric_scope}"
    disk_root_used      = "metric.type=\"agent.googleapis.com/disk/percent_used\" AND ${local.instance_metric_scope} AND metric.labels.device=\"${var.root_disk_device}\" AND metric.labels.state=\"used\""
    disk_root_free      = "metric.type=\"agent.googleapis.com/disk/percent_used\" AND ${local.instance_metric_scope} AND metric.labels.device=\"${var.root_disk_device}\" AND metric.labels.state=\"free\""
  }

  runner_log_scope = <<-FILTER
    ${local.instance_metric_scope}
    log_id("runner_journal")
    jsonPayload.SYSLOG_IDENTIFIER="gha-runner"
    jsonPayload._SYSTEMD_UNIT=~"^gha-runner@[1-4][.]service$"
  FILTER

  # Match terminal event lines, excluding internal trace echoes by their prefix.
  runner_event_prefix = "^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}Z: "
  logging_filters = {
    jobs_started   = "${local.runner_log_scope}jsonPayload.MESSAGE=~\"${local.runner_event_prefix}Running job: .+\""
    jobs_completed = "${local.runner_log_scope}jsonPayload.MESSAGE=~\"${local.runner_event_prefix}Job .+ completed with result: [A-Za-z]+$\""
  }
}

# ------------------------------------------------------------------------------
# Log-Based Metrics (Jobs Started & Jobs Completed by Result)
# ------------------------------------------------------------------------------

resource "google_logging_metric" "gha_jobs_started" {
  name        = "gha_runner_jobs_started"
  project     = var.project_id
  description = "Observed runner job start log entries on ${var.instance_name}."
  filter      = local.logging_filters.jobs_started

  metric_descriptor {
    metric_kind = "DELTA"
    value_type  = "INT64"
    unit        = "1"
  }

  depends_on = [
    google_project_service.required_apis["logging.googleapis.com"],
  ]
}

resource "google_logging_metric" "gha_jobs_completed" {
  name        = "gha_runner_jobs_completed"
  project     = var.project_id
  description = "Observed runner job completion log entries on ${var.instance_name}, labeled by result."
  filter      = local.logging_filters.jobs_completed

  metric_descriptor {
    metric_kind = "DELTA"
    value_type  = "INT64"
    unit        = "1"

    labels {
      key         = "result"
      value_type  = "STRING"
      description = "Job completion result reported by actions/runner."
    }
  }

  label_extractors = {
    result = "REGEXP_EXTRACT(jsonPayload.MESSAGE, \"completed with result: ([A-Za-z]+)$\")"
  }

  depends_on = [
    google_project_service.required_apis["logging.googleapis.com"],
  ]
}

# ------------------------------------------------------------------------------
# Cloud Monitoring Dashboard
# ------------------------------------------------------------------------------

resource "google_monitoring_dashboard" "gha_runner" {
  project = var.project_id

  dashboard_json = jsonencode({
    displayName = "GitHub Actions Runner - ${var.instance_name} (${var.zone})"
    mosaicLayout = {
      columns = 12
      tiles = [
        {
          xPos   = 0
          yPos   = 0
          width  = 6
          height = 4
          widget = {
            title = "Compute Engine CPU Utilization"
            xyChart = {
              chartOptions = {
                mode = "COLOR"
              }
              dataSets = [
                {
                  plotType       = "LINE"
                  legendTemplate = "${var.instance_name} CPU utilization"
                  timeSeriesQuery = {
                    timeSeriesFilter = {
                      filter = local.monitoring_filters.cpu_utilization
                      aggregation = {
                        alignmentPeriod  = "60s"
                        perSeriesAligner = "ALIGN_MEAN"
                      }
                    }
                  }
                }
              ]
              thresholds = [
                {
                  label      = "75% utilization"
                  value      = 0.75
                  targetAxis = "Y1"
                },
                {
                  label      = "90% saturation"
                  value      = 0.90
                  targetAxis = "Y1"
                }
              ]
              yAxis = {
                label = "CPU Utilization"
                scale = "LINEAR"
              }
            }
          }
        },
        {
          xPos   = 6
          yPos   = 0
          width  = 6
          height = 4
          widget = {
            title = "System Load Average (1m / 5m / 15m)"
            xyChart = {
              chartOptions = {
                mode = "COLOR"
              }
              dataSets = [
                {
                  plotType       = "LINE"
                  legendTemplate = "Load 1m"
                  timeSeriesQuery = {
                    timeSeriesFilter = {
                      filter = local.monitoring_filters.load_1m
                      aggregation = {
                        alignmentPeriod  = "60s"
                        perSeriesAligner = "ALIGN_MEAN"
                      }
                    }
                  }
                },
                {
                  plotType       = "LINE"
                  legendTemplate = "Load 5m"
                  timeSeriesQuery = {
                    timeSeriesFilter = {
                      filter = local.monitoring_filters.load_5m
                      aggregation = {
                        alignmentPeriod  = "60s"
                        perSeriesAligner = "ALIGN_MEAN"
                      }
                    }
                  }
                },
                {
                  plotType       = "LINE"
                  legendTemplate = "Load 15m"
                  timeSeriesQuery = {
                    timeSeriesFilter = {
                      filter = local.monitoring_filters.load_15m
                      aggregation = {
                        alignmentPeriod  = "60s"
                        perSeriesAligner = "ALIGN_MEAN"
                      }
                    }
                  }
                }
              ]
              yAxis = {
                label = "Load"
                scale = "LINEAR"
              }
            }
          }
        },
        {
          xPos   = 0
          yPos   = 4
          width  = 6
          height = 4
          widget = {
            title = "Memory Headroom (% by State)"
            xyChart = {
              chartOptions = {
                mode = "COLOR"
              }
              dataSets = [
                {
                  plotType       = "STACKED_AREA"
                  legendTemplate = "Memory: $${metric.labels.state}"
                  timeSeriesQuery = {
                    timeSeriesFilter = {
                      filter = local.monitoring_filters.memory_percent_used
                      aggregation = {
                        alignmentPeriod    = "60s"
                        perSeriesAligner   = "ALIGN_MEAN"
                        crossSeriesReducer = "REDUCE_MEAN"
                        groupByFields      = ["metric.label.state"]
                      }
                    }
                  }
                }
              ]
              yAxis = {
                label = "Percent (%)"
                scale = "LINEAR"
              }
            }
          }
        },
        {
          xPos   = 6
          yPos   = 4
          width  = 6
          height = 4
          widget = {
            title = "Root Disk Headroom (${var.root_disk_device} % Used vs Free)"
            xyChart = {
              chartOptions = {
                mode = "COLOR"
              }
              dataSets = [
                {
                  plotType       = "LINE"
                  legendTemplate = "${var.root_disk_device} used (%)"
                  timeSeriesQuery = {
                    timeSeriesFilter = {
                      filter = local.monitoring_filters.disk_root_used
                      aggregation = {
                        alignmentPeriod  = "60s"
                        perSeriesAligner = "ALIGN_MEAN"
                      }
                    }
                  }
                },
                {
                  plotType       = "LINE"
                  legendTemplate = "${var.root_disk_device} free (%)"
                  timeSeriesQuery = {
                    timeSeriesFilter = {
                      filter = local.monitoring_filters.disk_root_free
                      aggregation = {
                        alignmentPeriod  = "60s"
                        perSeriesAligner = "ALIGN_MEAN"
                      }
                    }
                  }
                }
              ]
              thresholds = [
                {
                  label      = "80% disk used warning"
                  value      = 80
                  targetAxis = "Y1"
                }
              ]
              yAxis = {
                label = "Percent (%)"
                scale = "LINEAR"
              }
            }
          }
        },
        {
          xPos   = 0
          yPos   = 8
          width  = 6
          height = 4
          widget = {
            title = "Observed Job Start Logs (per Hour)"
            xyChart = {
              chartOptions = {
                mode = "COLOR"
              }
              dataSets = [
                {
                  plotType       = "STACKED_BAR"
                  legendTemplate = "Start entries / hour"
                  timeSeriesQuery = {
                    timeSeriesFilter = {
                      filter = "metric.type=\"logging.googleapis.com/user/${google_logging_metric.gha_jobs_started.name}\" AND ${local.instance_metric_scope}"
                      aggregation = {
                        alignmentPeriod    = "3600s"
                        perSeriesAligner   = "ALIGN_SUM"
                        crossSeriesReducer = "REDUCE_SUM"
                      }
                    }
                  }
                }
              ]
              yAxis = {
                label = "Log entries / hr"
                scale = "LINEAR"
              }
            }
          }
        },
        {
          xPos   = 6
          yPos   = 8
          width  = 6
          height = 4
          widget = {
            title = "Observed Job Completion Logs by Result (per Hour)"
            xyChart = {
              chartOptions = {
                mode = "COLOR"
              }
              dataSets = [
                {
                  plotType       = "STACKED_BAR"
                  legendTemplate = "Result: $${metric.labels.result}"
                  timeSeriesQuery = {
                    timeSeriesFilter = {
                      filter = "metric.type=\"logging.googleapis.com/user/${google_logging_metric.gha_jobs_completed.name}\" AND ${local.instance_metric_scope}"
                      aggregation = {
                        alignmentPeriod    = "3600s"
                        perSeriesAligner   = "ALIGN_SUM"
                        crossSeriesReducer = "REDUCE_SUM"
                        groupByFields      = ["metric.label.result"]
                      }
                    }
                  }
                }
              ]
              yAxis = {
                label = "Log entries / hr"
                scale = "LINEAR"
              }
            }
          }
        }
      ]
    }
  })

  depends_on = [
    google_project_service.required_apis["monitoring.googleapis.com"],
    google_logging_metric.gha_jobs_started,
    google_logging_metric.gha_jobs_completed,
  ]
}
