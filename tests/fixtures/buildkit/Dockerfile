# checkov:skip=CKV_DOCKER_2:Build-only CLI fixture; there is no long-running service to healthcheck.
# trivy:ignore:AVD-DS-0026 Build-only CLI fixture; there is no long-running service to healthcheck.
FROM ghcr.io/super-linter/super-linter:v9.0.0@sha256:7620fb6f07a1908b0642d9ddc4f49da7d9f2b9497bcafee4d3d151d1e5567c0b
COPY build-input.txt /tmp/arc-cache-demo/build-input.txt
USER 65532:65532
RUN test -s /tmp/arc-cache-demo/build-input.txt
