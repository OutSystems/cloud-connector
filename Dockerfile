# Dockerfile
# Pinned by digest: a tag can be moved, a digest cannot. Dependabot
# (docker ecosystem, weekly) proposes the bump when the tag moves.
FROM gcr.io/distroless/static:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5

# Base image already runs as 65532. Stated explicitly because static IaC
# analysis reads only this file and cannot see the base image config.
USER 65532:65532

COPY outsystemscc /app/
ENTRYPOINT ["/app/outsystemscc"]