#!/usr/bin/env bash
# Copyright 2026 Bourne Intelligence Group LLC
# SPDX-License-Identifier: Apache-2.0
set -Eeuo pipefail

# This template runs as root on the Ubuntu 24.04 x86-64 guest. Out-of-band
# registration owns worker directories and credentials. OpenTofu's $${...}
# escape below leaves a literal shell expansion in the rendered script.
export DEBIAN_FRONTEND=noninteractive
umask 0022
readonly RUNNER_WORKERS="${runner_workers}"
readonly GO_PRIVATE_MODULE_PREFIX="${go_private_module_prefix}"
readonly READY=/var/lib/gha-runner-provisioned
readonly TOOLCHAINS=/usr/local/lib/gha-toolchains

cd /

log() {
  printf '%s\n' "$*"
  logger -t gha-runner-startup -- "$*" || true
}

# Registration takes the same lock. Clear old readiness before any work that
# can fail and include the boot ID so readers can reject a previous boot's marker.
exec 9>/run/lock/gha-runner-provision.lock
flock 9
rm -f -- "$READY"
trap 'log "ERROR: core runner provisioning failed at line $LINENO"' ERR
[[ "$RUNNER_WORKERS" =~ ^[1-4]$ ]]
[[ "$(dpkg --print-architecture)" == amd64 ]]

apt_update() {
  # DPkg::Lock::Timeout covers dpkg transactions. Retry update separately for
  # competing APT list operations and transient repository errors.
  local delay
  for delay in 0 10 30; do
    sleep "$delay"
    if apt-get -o Acquire::Retries=3 -o APT::Update::Error-Mode=any "$@" update; then
      return 0
    fi
  done
  return 1
}

log "Installing Ubuntu packages and runner runtime libraries."
apt_update
apt-get -o DPkg::Lock::Timeout=600 install -y --no-install-recommends \
  ca-certificates curl gnupg git gh jq unzip tar gzip xz-utils \
  build-essential pkg-config libssl-dev python3 python3-venv python3-pip \
  libatomic1 libcurl4t64 libgssapi-krb5-2 libicu74 libkrb5-3 \
  liblttng-ust1t64 libssl3t64 libunwind8 zlib1g \
  docker.io docker-buildx docker-compose-v2
systemctl enable --now docker

if ! id -u runner >/dev/null 2>&1; then
  useradd --create-home --shell /bin/bash runner
fi
# Docker socket access is root-equivalent. Workers share this trust domain.
usermod -aG docker runner

install -d -m 0755 /var/cache/gha /opt/uv "$TOOLCHAINS"
install -d -o runner -g runner -m 0770 \
  /var/cache/gha/{go-build,go-mod,uv,npm} /opt/uv/python
stage="$(mktemp -d "$TOOLCHAINS/.provision.XXXXXXXX")"
ready_tmp=""
trap 'rm -rf -- "$stage"; if [[ -n "$ready_tmp" ]]; then rm -f -- "$ready_tmp"; fi' EXIT

install_archive() {
  local url=$1 checksum=$2 destination=$3
  if [[ -d "$destination" ]]; then
    return
  fi
  log "Installing $${destination##*/}."
  curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --retry 3 --connect-timeout 15 --max-time 600 \
    --output "$stage/archive" "$url"
  printf '%s  %s\n' "$checksum" "$stage/archive" | sha256sum --check --status
  install -d -m 0755 "$stage/unpacked"
  tar -xf "$stage/archive" --strip-components=1 --no-same-owner \
    --no-same-permissions -C "$stage/unpacked"
  mv -- "$stage/unpacked" "$destination"
  rm -- "$stage/archive"
}

# Keep release and SHA-256 pairs in sync using the official vendor release data.
go_version=go1.27.5
uv_version=0.13.14
node_version=v22.24.0

install_archive "https://go.dev/dl/$go_version.linux-amd64.tar.gz" \
  174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91 "$TOOLCHAINS/$go_version"
install_archive "https://github.com/astral-sh/uv/releases/download/$uv_version/uv-x86_64-unknown-linux-gnu.tar.gz" \
  7102a7a85acbd33cd847451ead0b1e955ce28029e17ddb6bcc2bbc35f8fa2595 "$TOOLCHAINS/uv-$uv_version"
install_archive "https://nodejs.org/dist/$node_version/node-$node_version-linux-x64.tar.xz" \
  d97f6cf3dcda8aac8401ffc168b0e6b6debb387a10816752e40e4bc88de33fa2 "$TOOLCHAINS/node-$node_version"

for tool in go gofmt; do
  ln -sfn "$TOOLCHAINS/$go_version/bin/$tool" "/usr/local/bin/$tool"
done
for tool in uv uvx; do
  ln -sfn "$TOOLCHAINS/uv-$uv_version/$tool" "/usr/local/bin/$tool"
done
for tool in node npm npx; do
  ln -sfn "$TOOLCHAINS/node-$node_version/bin/$tool" "/usr/local/bin/$tool"
done

# The pinned uv release checks these exact Python downloads against SHA-256
# values in its bundled Python-build-standalone metadata before installing them.
sudo -H -u runner -- env \
  UV_NO_CONFIG=1 UV_CACHE_DIR=/var/cache/gha/uv UV_PYTHON_INSTALL_DIR=/opt/uv/python \
  /usr/local/bin/uv python install 3.12.16 3.13.18

# The service reads this root-owned configuration. Registration owns the
# individual worker's .env, which bootstrap never creates or overwrites.
: >"$stage/runner.env"
if [[ -n "$GO_PRIVATE_MODULE_PREFIX" ]]; then
  printf 'GOPRIVATE=%s\nGONOSUMDB=%s\n' \
    "$GO_PRIVATE_MODULE_PREFIX" "$GO_PRIVATE_MODULE_PREFIX" >"$stage/runner.env"
fi
install -m 0644 "$stage/runner.env" /etc/gha-runner.env

cat >"$stage/gha-runner@.service" <<'SERVICE'
[Unit]
Description=GitHub Actions Self-Hosted Runner (worker %i)
After=network-online.target docker.service google-startup-scripts.service
Wants=network-online.target docker.service

[Service]
Type=simple
User=runner
Group=runner
WorkingDirectory=/opt/actions-runner-%i
ExecStart=/opt/actions-runner-%i/runsvc.sh
Restart=always
RestartSec=10
KillMode=mixed
KillSignal=SIGTERM
TimeoutStopSec=5min
UMask=0022
SyslogIdentifier=gha-runner

EnvironmentFile=/etc/gha-runner.env
Environment="HOME=/home/runner"
Environment="PATH=/usr/local/bin:/usr/bin:/bin"
Environment="GOCACHE=/var/cache/gha/go-build"
Environment="GOMODCACHE=/var/cache/gha/go-mod"
Environment="UV_CACHE_DIR=/var/cache/gha/uv"
Environment="UV_PYTHON_INSTALL_DIR=/opt/uv/python"
Environment="NPM_CONFIG_CACHE=/var/cache/gha/npm"
Environment="npm_config_cache=/var/cache/gha/npm"

[Install]
WantedBy=multi-user.target
SERVICE
install -m 0644 "$stage/gha-runner@.service" /etc/systemd/system/gha-runner@.service
systemctl daemon-reload

IFS= read -r boot_id </proc/sys/kernel/random/boot_id
[[ -n "$boot_id" ]]
provisioned_at="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
ready_tmp="$(mktemp "$READY.XXXXXXXX")"
printf 'BOOT_ID=%s\nRUNNER_WORKERS=%s\nPROVISIONED_AT=%s\n' \
  "$boot_id" "$RUNNER_WORKERS" "$provisioned_at" >"$ready_tmp"
chmod 0644 "$ready_tmp"
mv -- "$ready_tmp" "$READY"
ready_tmp=""
log "Core provisioning complete."

configure_ops_agent() {
  local config=/etc/google-cloud-ops-agent/config.yaml
  local source_list="$stage/google-cloud-ops-agent.list"
  local signer=35BAA0B33E9EB396F59CA838C0BA5CE6DC6315A3
  local fingerprint

  # Install our configuration before the package starts its service. Keep
  # command lines out of the agent's telemetry and retain only runner job
  # events from the journal. The raw journal remains available on the VM.
  install -d -m 0755 /etc/google-cloud-ops-agent || return 1
  cat >"$stage/ops-agent.yaml" <<'AGENT' || return 1
logging:
  receivers:
    runner_journal:
      type: systemd_journald
  processors:
    runner_job_events_only:
      type: exclude_logs
      match_any:
        - 'NOT (jsonPayload.SYSLOG_IDENTIFIER = "gha-runner" AND jsonPayload._SYSTEMD_UNIT =~ "^gha-runner@[1-4][.]service$" AND jsonPayload.MESSAGE =~ "^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}Z: (Running job: |Job .+ completed with result: [A-Za-z]+$)")'
    omit_command_line:
      type: modify_fields
      fields:
        jsonPayload._CMDLINE:
          omit_if: 'jsonPayload._CMDLINE =~ ".*"'
  service:
    pipelines:
      default_pipeline:
        receivers: []
      runner_jobs:
        receivers: [runner_journal]
        processors: [runner_job_events_only, omit_command_line]
metrics:
  processors:
    metrics_filter:
      type: exclude_metrics
      metrics_pattern: ['agent.googleapis.com/processes/*']
AGENT
  local config_changed=0
  if ! cmp -s "$stage/ops-agent.yaml" "$config"; then
    install -m 0644 "$stage/ops-agent.yaml" "$config" || return 1
    config_changed=1
  fi

  if [[ "$(dpkg-query -W -f='$${Status}' google-cloud-ops-agent 2>/dev/null)" != 'install ok installed' ]]; then
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
      --retry 2 --connect-timeout 15 --max-time 120 --output "$stage/google.asc" \
      https://packages.cloud.google.com/apt/doc/apt-key.gpg || return 1
    install -d -m 0700 "$stage/gnupg" || return 1
    fingerprint="$(gpg --homedir "$stage/gnupg" --batch --show-keys --with-colons "$stage/google.asc" |
      awk -F: '$1 == "pub" { primary = 1; next } $1 == "fpr" && primary { print $10; primary = 0 }')" || return 1
    [[ "$fingerprint" == "$signer" ]] || return 1
    gpg --homedir "$stage/gnupg" --batch --dearmor --output "$stage/google.gpg" "$stage/google.asc" || return 1
    install -d -m 0755 /etc/apt/keyrings || return 1
    install -m 0644 "$stage/google.gpg" /etc/apt/keyrings/gha-google-ops-agent.gpg || return 1

    # Use a temporary source so an optional repository outage cannot prevent
    # later core provisioning. APT verifies its signed Release and package.
    printf '%s\n' 'deb [arch=amd64 signed-by=/etc/apt/keyrings/gha-google-ops-agent.gpg] https://packages.cloud.google.com/apt google-cloud-ops-agent-noble-all main' \
      >"$source_list" || return 1
    apt_update -o "Dir::Etc::sourcelist=$source_list" -o APT::Get::List-Cleanup=false || return 1
    apt-get -o "Dir::Etc::sourcelist=$source_list" -o DPkg::Lock::Timeout=600 \
      -o Dpkg::Options::=--force-confold install -y --no-install-recommends google-cloud-ops-agent || return 1
  fi

  systemctl enable --now google-cloud-ops-agent || return 1
  if [[ "$config_changed" == 1 ]]; then
    systemctl restart google-cloud-ops-agent || return 1
  fi
  systemctl is-active --quiet google-cloud-ops-agent
}

if configure_ops_agent; then
  log "Ops Agent service active; verify ingestion separately."
else
  log "WARNING: Ops Agent configuration, installation or startup failed."
fi
