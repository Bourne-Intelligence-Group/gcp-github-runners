# Persistent GitHub Actions runners on Google Cloud

[![CI](https://github.com/Bourne-Intelligence-Group/gcp-github-runners/actions/workflows/ci.yml/badge.svg)](https://github.com/Bourne-Intelligence-Group/gcp-github-runners/actions/workflows/ci.yml)

An OpenTofu reference implementation for one Ubuntu 24.04 LTS x86-64 Compute Engine VM running up to four self-hosted GitHub Actions workers. Workers reuse local Go, Python, Node.js, and Docker build caches.

> [!CAUTION]
> Only use this host for mutually trusted workflows in private repositories. A job can control the VM through Docker and change other workers, caches, and future jobs. Anyone who can run or modify a workflow targeting this host must be trusted with the host and the credentials and source code used by its jobs. Private visibility alone does not establish that trust.
>
> Keep public repositories, untrusted pull requests (including private forks), and workloads with different trust levels off this host. Runner labels route jobs. Repository and runner-group access policies control who can use a runner.

**In short:** one persistent `e2-standard-4` VM runs up to four self-hosted workers that keep their build caches between jobs. Two existing CI workflows went from 27 min to 65 s and from 24 min to 45 s after moving from ephemeral GitHub-hosted runners to this host. Much of that comes from warm caches, so treat it as one author's observation, not a benchmark ([details](#observed-production-timings)). Fixed infrastructure costs about **$111.49/month** at `us-central1` list rates before any credits ([estimate](#cost-estimate)).

## Architecture

```text
Trusted private GitHub repositories
            ^   runner initiates outbound HTTPS
            |
   Shielded Ubuntu 24.04 x86-64 VM
   e2-standard-4 · 4 vCPUs · 16 GiB RAM
   ├── gha-runner@1 … gha-runner@N (default N=2)
   ├── /opt/actions-runner-N (one configuration and workspace per worker)
   ├── /var/cache/gha (shared build caches)
   ├── Shared runner user, Docker daemon, and 100 GiB pd-balanced boot disk
   └── Optional Ops Agent → Cloud Logging and Cloud Monitoring
            ^
            |   IAP tunnel to TCP 22; OS Login authenticates the operator
        Administrator
```

- The VM has an ephemeral external IPv4 for internet access. GitHub runner traffic is outbound. The VPC rules allow SSH from Google's IAP range, then deny other IPv4 ingress to matching instances. Check effective organization, folder, and VPC firewall policies. The HTTPS egress allow rule does not restrict the VPC's implied allow-egress behavior. DNS, metadata, and package repositories also need to be reachable.
- The VM's service account uses the `cloud-platform` scope. This stack grants it project-level Logging Writer and Monitoring Metric Writer. Jobs and containers can reach the metadata service and obtain this identity's credentials. Keep that account dedicated and check inherited IAM before deploying.
- Reboots retain the boot disk, installed toolchains, caches, runner configuration, and local credentials. Instance or disk replacement and teardown normally delete the boot disk. Treat caches and workspaces as expendable. Review snapshots as sensitive because they can contain credentials and private code.
- The default two slots share the same four vCPUs, 16 GiB RAM, disk I/O, and Docker daemon. For parallel Go builds, container builds, or memory-heavy tests, keep one or two slots and measure queue time, runtime, and resource pressure before increasing. Each job can itself use several cores.

## Prerequisites

- A billing-enabled Google Cloud project with the Service Usage API available, an existing **auto-mode VPC**, and a subnet in the selected region. The default `network = "default"` assumes that VPC exists. Organizations can disable its automatic creation. The reference does not create a VPC or select a subnet in a custom-mode network. Check machine quota and external IPv4 policy. Deploy one stack per project because the service account, firewall rules, target tag, and log metrics use shared names.
- Local [Google Cloud CLI](https://docs.cloud.google.com/sdk/docs/install) and [OpenTofu](https://opentofu.org/docs/intro/install/) 1.8 or later. The **deployer** needs permission to enable project APIs, manage the VM and firewall rules, create/attach a service account, update project IAM, and manage Logging metrics and Monitoring dashboards. Review project and organization policy before applying.
- The **operator** needs scoped [IAP tunnel access](https://docs.cloud.google.com/iap/docs/using-tcp-forwarding) (`roles/iap.tunnelResourceAccessor`), [OS Login administrative access](https://docs.cloud.google.com/compute/docs/oslogin/set-up-oslogin) (`roles/compute.osAdminLogin`) for guest sudo, and the Compute read permissions used by `gcloud compute ssh/scp`. Google also requires `iam.serviceAccounts.actAs` on the attached VM account for this SSH path. Apply grants narrowly. OS Login uses the operator's identity and keys, with project SSH keys blocked.
- GitHub administrative access to the intended private repository or organization. For organization registration, create a dedicated runner group such as `trusted-ci`, allow only selected trusted private repositories, and keep public repository access disabled. Where available, restrict the group to selected approved workflows and refs. Confirm those settings before registering. [GitHub runner group access](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/manage-access)

Authenticate the local CLI and application-default credentials using the appropriate accounts:

```bash
gcloud auth login
gcloud auth application-default login
```

## Deploy

```bash
git clone https://github.com/Bourne-Intelligence-Group/gcp-github-runners.git
cd gcp-github-runners
cp terraform.tfvars.example terraform.tfvars
```

Set `project_id`, confirm `network`, and keep `region` and `zone` consistent. Pick a worker count from 1 to 4. Set `go_private_module_prefix` to your private Go module path prefix, such as `github.com/OWNER`, or leave it empty to use the normal Go proxy and checksum configuration. Use x86-64 machine types supported in the chosen zone.

The default is local state. For a shared GCS backend, configure the commented example in [versions.tf](./versions.tf). The Cloud Storage API and separately managed state bucket with appropriate access controls must be ready before initialization. Keep local state, saved plans, and credentials out of Git. Add only intentional provider upgrades to the committed lockfile.

```bash
tofu init -lockfile=readonly
tofu validate
tofu plan
tofu apply
tofu output
```

Review the plan before applying. App credentials, including GitHub runner registration tokens, belong outside OpenTofu variables and GCE metadata.

## Register workers

Get the one-hour registration token from the **intended private repository** or **intended organization** in GitHub **Settings → Actions → Runners → New self-hosted runner**. Verify the displayed owner and repository, or verify the organization and selected runner group. The helper accepts the operator's confirmation of private scope. GitHub validates the token for the specified target. [GitHub runner registration API](https://docs.github.com/en/rest/actions/self-hosted-runners)

Copy the registration helper, then connect over IAP. Set `project_id` to the value in `terraform.tfvars`. Verify the VM's initial SSH host fingerprint through a trusted administrator or provisioning channel before accepting it. Once the known host entry is established, use the strict command from `tofu output -raw ssh_command` and use `--strict-host-key-checking=yes` for future copies. If the fingerprint changes, verify the replacement before updating the entry.

```bash
project_id=your-gcp-project-id
instance="$(tofu output -raw instance_name)"
zone="$(tofu output -raw zone)"
gcloud compute scp ./scripts/register-workers.sh "${instance}:~/register-workers.sh" \
  --zone "$zone" --project "$project_id" --tunnel-through-iap --strict-host-key-checking=ask
gcloud compute ssh "$instance" \
  --zone "$zone" --project "$project_id" --tunnel-through-iap --strict-host-key-checking=ask
```

On the VM, check that core provisioning finished on the current boot. If the marker is missing or its boot ID differs, give startup a few minutes, then inspect the startup service log before attempting registration.

```bash
sudo cat /var/lib/gha-runner-provisioned
sudo grep -Fx "BOOT_ID=$(cat /proc/sys/kernel/random/boot_id)" /var/lib/gha-runner-provisioned
sudo journalctl -u google-startup-scripts.service -b --no-pager
```

Pick a short prefix unique across the GitHub target. Retain it for reruns and recovery. Use one of these commands and enter the registration token when prompted on the VM:

```bash
# A single private repository
sudo bash ~/register-workers.sh \
  --url https://github.com/OWNER/REPO \
  --name-prefix your-host \
  --confirm-private-target

# An organization, restricted by its runner group policy
sudo bash ~/register-workers.sh \
  --url https://github.com/OWNER \
  --name-prefix your-host \
  --runner-group trusted-ci \
  --confirm-private-target
```

The helper verifies a pinned x86-64 runner archive before extracting it. To choose a different released version, pass `--runner-version VERSION` and `--runner-sha256 DIGEST` together after checking GitHub's release checksum.

The helper prompts without echoing the token and passes it through a pipe into the upstream configuration process's environment. It keeps the token out of command-line arguments, shell history, OpenTofu state, and GCE metadata. Privileged inspection of the process environment or terminal session recording can still expose it. Drain other jobs before registering additional workers or repairing a slot. After registration, each worker retains longer-lived GitHub runner credentials under `/opt/actions-runner-N`. Remove the runner in GitHub to revoke its registration.

Check each expected unit, verify every runner is online under the intended GitHub target or group, then run a small trusted workflow that checks out code and exercises the toolchain you use:

```bash
sudo systemctl status 'gha-runner@*' --no-pager
sudo systemctl status google-cloud-ops-agent --no-pager
```

## Run trusted CI

Protect `main` and review who can write or run workflows on branches. Copy [ci-example.yml](./ci-example.yml) into `.github/workflows/ci.yml` in an approved private repository and keep the jobs that match that repository. The example runs after pushes to `main` and requests read-only checkout access. For organization runners add the actual group name to both jobs' `runs-on` mappings. The default runner labels are `self-hosted`, `linux`, `x64`, and `gce-runner`. Keep untrusted PR checks in separate GitHub-hosted workflows. The example lives outside `.github/workflows/` so it never runs against this public repository, whose own checks use GitHub-hosted runners.

Go uses the VM's configured caches and private module patterns. If a workflow needs sibling private repositories, use a short-lived, least-privilege credential scoped to just the repositories and steps that need it. Keep secrets out of shared Git configuration, caches, and persistent home directories. A compromised host can still inspect credentials available to a job.

For deployment, use GitHub OIDC and Google Cloud Workload Identity Federation with a dedicated deployment identity scoped to approved repository and ref or environment claims. Require review for protected deployment environments. Use a separate runner host or pool for sensitive deploys when ordinary CI is less trusted. An OIDC credential is still available to the process executing the deploy job.

## Operate and recover

- **Provisioning:** The marker records completed core provisioning. Verify registration and telemetry separately. If the registration helper reports that the startup lock is busy, wait for the startup service to finish, including its optional Agent step. If a unit fails, inspect its journal and check whether the runner is online in GitHub. If Ops Agent is unavailable, runner jobs can still execute. Check the startup journal and agent service separately.
- **Telemetry:** See the dashboard from `tofu output`. Job-event metrics depend on the Agent receiving runner journal entries and the log patterns matching your runner version. Counts can miss or duplicate events, particularly across startup, crashes, host replacement, and log interruptions. Process metrics and journal command-line fields are excluded. Use GitHub for job status, concurrency, and durations. The dashboard also tracks host CPU, load, memory, and disk. If the disk chart is empty, check the root device label in Cloud Monitoring and adjust `root_disk_device`.
- **Disk and caches:** Watch `df -h /`, inode use (`df -i /`), Docker usage (`docker system df`), and logs. Shared caches, Docker storage, and workspaces need periodic maintenance. Drain all affected workers before manually pruning or changing shared toolchains. Rebuild the VM and remove its old runner registrations if the host or a cache may be compromised.
- **Registration recovery:** A rerun with the same target, prefix and group leaves matching registered workers in place and retries service startup. For a partial or failed slot, first drain and disable its unit, then check GitHub for that worker name. Remove the stale registration, move the failed worker directory aside, and rerun the matching registration command with `--worker N`. Rerun the full command afterward to start any other matching slots left inactive. Preserve the old directory only as needed, because it can contain credentials. A replacement VM needs fresh registration. Reserve `--replace` for an explicitly confirmed stale GitHub runner name, with `--worker N` and a clean local slot.
- **Worker count changes:** Before reducing `runner_workers`, drain and stop the surplus units, disable them, and remove their GitHub registrations. After applying a settings change, drain and reboot to run startup with the new settings. To increase capacity, register the additional slots after the marker shows the new count. The metadata update itself does not add or retire workers.
- **Toolchain updates:** Go, uv, and Node.js use pinned releases and checksums. uv installs pinned Python 3.12 and 3.13 builds. Docker, Buildx, Compose, and GitHub CLI come from signed Ubuntu repositories. The optional Ops Agent uses Google's signed Ubuntu repository during installation and needs deliberate package upgrades. Review upstream releases and checksums before changing pins. Runner software can update itself after installation. Allow it to reach [GitHub's documented Actions endpoints](https://docs.github.com/en/actions/reference/runners/self-hosted-runners), and plan restarts and repairs around active jobs.

## Cost estimate

Illustrative USD list rates for `us-central1` (Iowa), using 730 hours/month, before taxes, free allowances, discounts, or usage charges.

| Fixed item | Assumption | Monthly estimate |
| --- | --- | ---: |
| Compute Engine | `e2-standard-4` × 730 h at $0.13402284/h | $97.84 |
| Boot disk | 100 GiB `pd-balanced` at about $0.10/GiB-month | $10.00 |
| External IPv4 | One ephemeral address in use × 730 h at $0.005/h | $3.65 |
| **Unsubsidized fixed infrastructure** | | **$111.49** |

[Compute pricing](https://cloud.google.com/products/compute/pricing/general-purpose) · [Disk pricing](https://cloud.google.com/compute/disks-image-pricing) · [Network pricing](https://cloud.google.com/vpc/network-pricing)

Internet egress, log storage, and chargeable metric ingestion add usage-dependent charges. Standard Cloud Logging storage has a 50 GiB/project/month free allotment. A Public NAT gateway for one VM and one IPv4 would cost about $4.67/month at these usage hours before data processing and egress. Stopping the VM saves compute and ephemeral IP charges while disk charges continue. [Observability pricing](https://cloud.google.com/products/observability/pricing) · [Cloud NAT pricing](https://cloud.google.com/nat/pricing)

The **Google AI Ultra 20x** subscription is a separate paid product. Google lists a $100/month developer Cloud credit for eligible 20x members, subject to benefit activation, redemption to the project’s billing account, SKU eligibility, and available balance. An operator already paying for that subscription with all $100 available for eligible infrastructure would see about **$11.49/month of marginal fixed infrastructure cost** at this usage level, plus variable charges. Google announced the separate 20x subscription at about $200/month in the U.S. Check current terms and local prices. [Google Developer Program credit terms](https://developers.google.com/profile/help/benefits) · [Google AI Ultra plan announcement](https://blog.google/products-and-platforms/products/google-one/google-ai-subscriptions/)

## Observed production timings

These are author-reported observations after moving existing CI workflows from ephemeral GitHub-hosted runners to a persistent `e2-standard-4` with warm local caches. The numbers describe those workflows and their cache conditions. No controlled hardware comparison or repeat-run distribution is available.

| Workload | Before, ephemeral runner | After, persistent runner |
| --- | ---: | ---: |
| Back-end CI | 27 min | 65 s |
| Infrastructure CI | 24 min | 45 s |

## Local checks

The Python 3 standard library test suite exercises scripted paths with local mocks.

```bash
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s tests -v
```

## Teardown

Wait for active jobs to finish and prevent new assignments. Disable and stop the services, then remove every runner from its GitHub repository or organization under **Settings → Actions → Runners**. Check that no stale runner names remain. Destroy the infrastructure:

```bash
tofu destroy
```

This deletes the VM and its boot disk, including local caches and worker configuration. Project APIs remain enabled because `disable_on_destroy = false`. Clean up any separate backend, manual snapshots, and external IAM grants that were created outside this stack according to your retention policy.

## Security

Report vulnerabilities privately as described in [SECURITY.md](./SECURITY.md).

## License

Copyright 2026 Bourne Intelligence Group LLC. Released under the [Apache License, Version 2.0](./LICENSE).
