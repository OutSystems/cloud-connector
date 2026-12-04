# Dockerfile
#
# Base image pinned by DIGEST, not just by tag.
#
# `nonroot` is a floating tag: whoever controls it controls what lands in our
# image, and it can be repointed after we have scanned it -- so the scan result
# would stop describing what we ship. A digest cannot move. Raised by AppSec
# review and already flagged by SAST against this file (CWE-829).
#
# The tag is kept alongside the digest so the line stays legible to a human,
# and the Dependabot `docker` ecosystem (.github/dependabot.yml) updates BOTH
# when distroless publishes a new build, so pinning does not strand us on a
# stale base.
FROM gcr.io/distroless/static:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5

# Declared explicitly even though this base image already sets User=65532.
# Static IaC analysis reads only the Dockerfile and cannot resolve the base
# image config, so an inherited non-root user reads as "runs as root" and is
# reported as a missing USER instruction. Stating it costs nothing, survives a
# future base-image swap that does not default to non-root, and makes the
# intent legible without having to resolve the digest.
USER 65532:65532

COPY outsystemscc /app/
ENTRYPOINT ["/app/outsystemscc"]
