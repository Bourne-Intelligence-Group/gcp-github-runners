# Security policy

## Reporting a vulnerability

Please report security issues privately through GitHub's [private vulnerability reporting](https://github.com/Bourne-Intelligence-Group/gcp-github-runners/security/advisories/new). Do not open a public issue.

Include the affected file or resource, the impact, and steps to reproduce. We aim to acknowledge reports within a few business days.

## Scope

In scope: the OpenTofu configuration, `startup.sh`, `scripts/register-workers.sh`, and the example workflow in this repository, including any way they expose credentials, widen network or IAM access, or skip integrity checks on downloads.

Out of scope: vulnerabilities in GitHub Actions, the actions/runner software, Google Cloud, or the pinned toolchains themselves. Report those upstream. The trust model in the README is intentional: any workflow that runs on this host can control the host and other jobs. A report that a trusted workflow can do this is expected behavior, not a vulnerability.
