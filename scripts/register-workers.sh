#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Bourne Intelligence Group LLC
set +xa
set -euo pipefail
unset RUNNER_REG_TOKEN ACTIONS_RUNNER_INPUT_TOKEN

readonly RUNNER_USER=runner
readonly READY_FILE=/var/lib/gha-runner-provisioned
readonly BOOT_ID_FILE=/proc/sys/kernel/random/boot_id
readonly LOCK_FILE=/run/lock/gha-runner-provision.lock
readonly RUNNER_ROOT=/opt
# Published Linux x64 digest from https://github.com/actions/runner/releases/tag/v2.339.0
readonly DEFAULT_VERSION=2.339.0
readonly DEFAULT_SHA256=f0838d46be1acab720e7d01fdb60ff7b3b5b6c763c3de9d045aadfcbbb4a1599

usage() {
  cat <<'EOF'
Usage:
  sudo ./register-workers.sh --url https://github.com/OWNER/REPO \
    --name-prefix UNIQUE_PREFIX --confirm-private-target \
    [--worker N] [--labels COMMA_SEPARATED_LABELS] \
    [--runner-version VERSION --runner-sha256 DIGEST]

For organization registration, use https://github.com/OWNER and pass
--runner-group GROUP. Verify in GitHub that this group serves only the
selected trusted private repositories. Use a name prefix unique to this VM
within the target, and obtain the token from that exact target's settings.
Enter the token only when prompted on the VM.

By default, process all workers declared in the current boot's provisioning
marker. Use --worker N for one slot. A matching local installation is reused.
Use --worker N --replace only on a clean slot to replace a known GitHub entry.
EOF
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

url=
group=
prefix=
worker=
labels=gce-runner
version=
sha256=
confirmed=false
replace=false

while (( $# )); do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --confirm-private-target) confirmed=true; shift ;;
    --replace) replace=true; shift ;;
    --url|--runner-group|--name-prefix|--worker|--labels|--runner-version|--runner-sha256)
      [[ -n "${2:-}" && "$2" != --* ]] || die "$1 requires a value"
      case "$1" in
        --url) url="$2" ;;
        --runner-group) group="$2" ;;
        --name-prefix) prefix="$2" ;;
        --worker) worker="$2" ;;
        --labels) labels="$2" ;;
        --runner-version) version="$2" ;;
        --runner-sha256) sha256="$2" ;;
      esac
      shift 2
      ;;
    *) die "Unrecognized option. See --help." ;;
  esac
done

(( EUID == 0 )) || die "Run this script with sudo on the runner VM"
[[ "$confirmed" == true ]] || die "Verify the GitHub target and pass --confirm-private-target"
url="${url%/}"
owner_pattern='[a-zA-Z0-9]([a-zA-Z0-9-]{0,37}[a-zA-Z0-9])?'
[[ "$url" =~ ^https://github\.com/($owner_pattern)(/[-.a-zA-Z0-9_]{1,100})?$ ]] ||
  die "Specify a canonical GitHub repository or organization URL"
shopt -s nocasematch
case "${url#https://github.com/}" in
  enterprises|enterprises/*) die "Enterprise-level registration is outside this reference" ;;
esac
shopt -u nocasematch
case "$url" in
  */.|*/..) die "Specify a canonical GitHub repository URL" ;;
esac
if [[ "${url#https://github.com/}" == */* ]]; then
  [[ -z "$group" ]] || die "--runner-group is only for organization registration"
else
  [[ -n "${group//[[:space:]]/}" && "$group" != *[[:cntrl:]]* ]] ||
    die "Organization registration requires an explicit --runner-group"
fi
[[ "$prefix" =~ ^[a-z0-9][a-z0-9-]{0,53}$ ]] || die "Use a unique 1–54 character lowercase prefix"
[[ "$labels" =~ ^[a-zA-Z0-9_-]+(,[a-zA-Z0-9_-]+)*$ ]] || die "Use comma-separated runner labels"
if [[ -z "$version" && -z "$sha256" ]]; then
  version="$DEFAULT_VERSION"
  sha256="$DEFAULT_SHA256"
fi
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$sha256" =~ ^[a-f0-9]{64}$ ]] ||
  die "Provide both --runner-version and its published lowercase --runner-sha256"

exec 9>"$LOCK_FILE"
flock -n 9 || die "Startup or registration is already running; retry when it finishes"
[[ -f "$READY_FILE" ]] || die "Wait for startup provisioning to finish"
boot_id=$(<"$BOOT_ID_FILE")
workers=$(sed -n 's/^RUNNER_WORKERS=//p' "$READY_FILE")
[[ -n "$boot_id" && "$(sed -n 's/^BOOT_ID=//p' "$READY_FILE")" == "$boot_id" ]] ||
  die "Provisioning has not completed on this boot"
[[ "$workers" =~ ^[1-4]$ ]] || die "Invalid worker count in provisioning marker"
[[ -f /etc/systemd/system/gha-runner@.service ]] || die "Runner service template is missing"
id -u "$RUNNER_USER" >/dev/null || die "Runner account is missing"
if [[ -n "$worker" ]]; then
  if [[ ! "$worker" =~ ^[1-4]$ ]] || (( worker > workers )); then
    die "--worker must select a provisioned slot"
  fi
fi
[[ "$replace" == false || -n "$worker" ]] || die "--replace requires --worker N"

matches_identity() {
  # The single-quoted expression uses jq variables, not shell variables.
  # shellcheck disable=SC2016
  runuser -u "$RUNNER_USER" -- jq -e --arg url "$url" --arg name "$2" --arg group "$group" \
    '((.gitHubUrl // .GitHubUrl // "") | rtrimstr("/") | ascii_downcase) == ($url | ascii_downcase) and
     (.agentName // .AgentName // "") == $name and
     ($group == "" or ((.poolName // .PoolName // "") | ascii_downcase) == ($group | ascii_downcase))' \
    "$1/.runner" >/dev/null
}

first="${worker:-1}"
last="${worker:-$workers}"
new_workers=()
for (( i=first; i<=last; i++ )); do
  directory="$RUNNER_ROOT/actions-runner-$i"
  name="$prefix-worker-$i"
  service="gha-runner@$i"
  if [[ ! -e "$directory" && ! -L "$directory" ]] &&
    ! systemctl is-active --quiet "$service" && ! systemctl is-enabled --quiet "$service"; then
    new_workers+=("$i")
  elif [[ -d "$directory" && ! -L "$directory" && -s "$directory/.runner" &&
    -s "$directory/.credentials" && -s "$directory/.credentials_rsaparams" &&
    -x "$directory/runsvc.sh" ]] &&
    matches_identity "$directory" "$name"; then
    [[ "$replace" == false ]] || die "Slot $i must be cleaned up before --replace"
    printf 'Reusing matching local registration for %s.\n' "$name"
  else
    die "Slot $i has existing or incomplete state. Check GitHub and follow the one-worker recovery instructions."
  fi
done

if [[ -n "${new_workers[0]+present}" ]]; then
  [[ -t 0 ]] || die "Open an interactive SSH session to enter the token"
  umask 077
  staging=$(mktemp -d)
  trap 'unset registration_token; rm -rf -- "$staging"' EXIT
  archive="actions-runner-linux-x64-$version.tar.gz"
  curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --connect-timeout 15 --max-time 300 --retry 3 \
    "https://github.com/actions/runner/releases/download/v$version/$archive" -o "$staging/$archive"
  printf '%s  %s\n' "$sha256" "$staging/$archive" | sha256sum -c - >/dev/null ||
    die "Runner archive checksum verification failed"
  printf 'Registering with %s%s.\n' "$url" "${group:+, group $group}"
  unset registration_token
  IFS= read -r -s -p 'Paste the short-lived registration token: ' registration_token || die "Token input failed"
  printf '\n'
  [[ -n "$registration_token" ]] || die "Registration token is empty"

  for i in "${new_workers[@]}"; do
    directory="$RUNNER_ROOT/actions-runner-$i"
    args=(--unattended --url "$url" --name "$prefix-worker-$i" --labels "$labels" --work _work)
    if [[ -n "$group" ]]; then args+=(--runnergroup "$group"); fi
    if [[ "$replace" == true ]]; then args+=(--replace); fi
    install -d -m 0700 -o "$RUNNER_USER" -g "$RUNNER_USER" "$directory"

    # The root shell opens the verified archive. Extraction runs unprivileged.
    runuser -u "$RUNNER_USER" -- tar -xzf - -C "$directory" <"$staging/$archive" ||
      die "Extraction failed for slot $i. Follow the one-worker recovery instructions."
    # Mirror actions/runner's svc.sh layout so self-updates refresh ./runsvc.sh cleanly.
    runuser -u "$RUNNER_USER" -- /bin/bash -ec '
      cp "$1/bin/runsvc.sh" "$1/runsvc.sh"
      chmod 0755 "$1/runsvc.sh"
    ' _ "$directory" ||
      die "Service wrapper setup failed for slot $i. Follow the one-worker recovery instructions."
    # Pass the token over a pipe so runuser and config.sh never receive it as argv.
    # shellcheck disable=SC2016
    if ! printf '%s\n' "$registration_token" | runuser -u "$RUNNER_USER" -- \
      env -i HOME=/home/runner PATH=/usr/local/bin:/usr/bin:/bin \
      /bin/bash -c '
        set +xa
        set -euo pipefail
        umask 077
        cd "$1"
        shift
        IFS= read -r token
        ACTIONS_RUNNER_INPUT_TOKEN="$token" exec ./config.sh "$@" </dev/null
      ' _ "$directory" "${args[@]}"; then
      die "Registration failed for slot $i. Check GitHub and follow the one-worker recovery instructions."
    fi
    # Refuse to start a new listener if GitHub returned an unexpected local identity.
    matches_identity "$directory" "$prefix-worker-$i" || die "Configuration identity mismatch for slot $i"
    printf 'Configured %s for %s.\n' "$prefix-worker-$i" "$url"
  done
  unset registration_token
fi

# Only start listeners after all requested registrations complete successfully.
for (( i=first; i<=last; i++ )); do
  systemctl enable --now "gha-runner@$i" || die "Could not start slot $i; rerun with --worker $i"
  systemctl is-active --quiet "gha-runner@$i" || die "Slot $i is not active; check its systemd journal"
done
printf 'Requested services are active locally. Verify their repository/group and Online status in GitHub, then run a trusted smoke job.\n'
