# Security Policy

## Reporting a vulnerability

**Please do not open a public issue for security problems.**

Report privately through GitHub's private vulnerability reporting:

1. Go to the [Security tab](https://github.com/OutSystems/cloud-connector/security) of this repository.
2. Select **Report a vulnerability**.
3. Describe the issue, the version affected, and how to reproduce it.

The report is visible only to the maintainers of this repository until an
advisory is published. If you cannot use that form, contact OutSystems through
the channel listed at <https://www.outsystems.com/trust/> and reference this
repository.

<!-- TODO(RDODCP-1464): name the response owner and the internal escalation
     path before this repository is relied on as the disclosure route. -->

## What to expect

| Stage | Target |
| --- | --- |
| Acknowledgement of your report | 3 working days |
| Initial assessment and severity | 10 working days |
| Fix or mitigation plan communicated | 30 days for High/Critical |

We will keep you updated while we investigate, and will credit you in the
advisory unless you ask us not to.

## Supported versions

Only the most recent release is supported. It is published here as a GitHub
Release badged **Latest**, and as a container image at
`ghcr.io/outsystems/outsystemscc`, tagged with the version and `latest`.

## How releases are secured

Every release is built by [`.github/workflows/release.yml`](.github/workflows/release.yml)
and must pass, before anything is published:

- **Trivy** and **Grype** container scans, gating on CRITICAL and HIGH
- **govulncheck** against the Go standard library and module graph
- a **human approval** on a protected GitHub Environment

The image is compiled **once**. The digest that is published is asserted equal
to the digest that passed the scan, so the artifact you pull is the artifact
that was scanned — not a rebuild of it. An SPDX SBOM is attached to every
release.

The published image is **re-scanned every 6 hours** against newly disclosed
CVEs. A finding fails that run and opens a tracking issue.

Build logs and scan results are public. You can verify any release yourself
from the Actions tab.
