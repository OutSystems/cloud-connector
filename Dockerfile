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
COPY outsystemscc /app/
ENTRYPOINT ["/app/outsystemscc"]
