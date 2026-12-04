# Dockerfile
FROM gcr.io/distroless/static:nonroot

# Base image already runs as 65532. Stated explicitly because static IaC
# analysis reads only this file and cannot see the base image config.
USER 65532:65532

COPY outsystemscc /app/
ENTRYPOINT ["/app/outsystemscc"]