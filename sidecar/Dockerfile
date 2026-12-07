# brokersre-ib-gateway-sidecar: read-only API probe, status API, Prometheus metrics and
# human-escalation notifier for the brokersre IB Gateway image.
#
# Build (context = this directory):  docker build -t brokersre-ib-gateway-sidecar:dev sidecar
#
# Base image: python:3.15-slim (Debian trixie), pinned by the digest of its multi-arch index.
#   Why not distroless: gcr.io/distroless/python3-debian13 ships Python 3.13 (checked
#   2026-11-12), and the package requires 3.15. Why not Alpine: pydantic-core and numpy
#   (a dependency of ib_async's event library) ship manylinux wheels; musl would mean
#   compiling or trusting a second wheel family for no gain.
# uv: copied from the official image, pinned by digest; it exists in the build stage only.
# Nothing here updates by itself. New digests and new Python dependency versions arrive as
# Dependabot pull requests (ecosystems `docker` and `uv`, directory /sidecar, in
# .github/dependabot.yml); the weekly sidecar-rescan.yml run scans the PUBLISHED image and
# asks for a rebuild when a finding has a fix.
# Both images are named directly in a FROM line, once each: Dependabot does not update an
# image reference that is held in an ARG (GitHub's documentation of the docker ecosystem).
FROM ghcr.io/astral-sh/uv:0.13.13@sha256:b22461f453ec935bce4a4c3f81f6a0b108868936a28d19ba268187a561bb27af AS uv

# The one pin of the Python base; the build and the runtime stage both start from it.
FROM python:3.15-slim@sha256:65a65fc7b30b06cb6df4930fd4650697cb23f4c2698ab81fc87e4b031bc36928 AS base

# Build stage: resolve nothing, install exactly uv.lock into /opt/sidecar.
FROM base AS build
COPY --from=uv /uv /usr/local/bin/uv
# --frozen: fail instead of re-resolving. Bytecode is compiled here because the runtime root
# file system is read-only. The virtual environment uses the image's own interpreter, which is
# at the same path in the runtime stage (same base image).
ENV UV_COMPILE_BYTECODE=1 \
    UV_LINK_MODE=copy \
    UV_PYTHON_DOWNLOADS=never \
    UV_PROJECT_ENVIRONMENT=/opt/sidecar \
    UV_NO_CACHE=1
WORKDIR /src
COPY pyproject.toml uv.lock README.md ./
RUN uv sync --frozen --no-dev --no-install-project
COPY src ./src
RUN uv sync --frozen --no-dev --no-editable

# Runtime stage.
FROM base AS runtime

ARG VERSION=0.3.2
ARG REVISION=unknown
ARG CREATED=unknown

LABEL org.opencontainers.image.title="brokersre-ib-gateway-sidecar" \
      org.opencontainers.image.description="Optional companion of brokersre-ib-gateway: read-only API probe, /livez /readyz /status /metrics, and notifications that escalate to a human. It never places orders, never automates 2FA and never restarts the gateway. Interactive Brokers, IBKR, IB Gateway and Trader Workstation are trademarks of Interactive Brokers LLC. This project is not affiliated with, endorsed by or sponsored by Interactive Brokers." \
      org.opencontainers.image.source="https://github.com/RocketEdge/brokersre-ib-gateway" \
      org.opencontainers.image.url="https://github.com/RocketEdge/brokersre-ib-gateway/tree/main/sidecar" \
      org.opencontainers.image.documentation="https://github.com/RocketEdge/brokersre-ib-gateway/blob/main/sidecar/README.md" \
      org.opencontainers.image.vendor="RocketEdge.com" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${REVISION}" \
      org.opencontainers.image.created="${CREATED}" \
      com.rocketedge.brokersre.sidecar.status-schema="brokersre.sidecar.status.v1"

# Security updates: the packages the pinned base ships are upgraded to what Debian's archive
# holds at build time; nothing new is installed. The base digest pins where the image starts
# from, and this layer is what lets a rebuild (sidecar-rescan.yml, weekly) clear a finding
# before a new base digest exists. On 2026-11-12 it closed two fixable HIGH findings in
# zlib1g (CVE-2026-76844, CVE-2026-85091; Trivy 0.76.2). The exact content of a build is
# named by its published digest, which is what consumers pin.
RUN apt-get update \
 && apt-get upgrade --yes --no-install-recommends \
 && rm -rf /var/lib/apt/lists/*

# uid 1000 like the gateway, so the shared log volume is readable. pip is removed: nothing is
# installed at run time, and an installer in the image is attack surface with CVEs of its own.
# /var/lib/sidecar is created owned by uid 1000 so a named volume mounted there is writable.
# /var/log/ibgateway, where the GATEWAY's log volume is mounted, is deliberately NOT in the
# image. Docker gives an empty named volume the owner and mode of its mount point in the image
# of a container created on it, and compose creates the sidecar after the gateway: up to 0.2.0
# this image had the directory root-owned, and the gateway could not write its own volume
# (sidecar/tests/e2e/fresh-volumes.sh). A path that is not in the image copies nothing, so the
# volume keeps what the gateway gave it, whatever the gateway's owner is. Without a mount the
# path does not exist, and the sidecar reports the volume as missing instead of an empty one.
RUN groupadd --gid 1000 sidecar \
 && useradd --uid 1000 --gid 1000 --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin sidecar \
 && mkdir -p /var/lib/sidecar \
 && chown 1000:1000 /var/lib/sidecar \
 && python -m pip uninstall --yes pip

COPY --from=build /opt/sidecar /opt/sidecar

ENV PATH=/opt/sidecar/bin:${PATH} \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

USER 1000:1000
WORKDIR /
EXPOSE 9810

# No init process: the sidecar is PID 1, installs its own SIGTERM/SIGINT handlers, stops
# within a few seconds and starts no child process (nothing to reap).
STOPSIGNAL SIGTERM

# Liveness only: unhealthy means the sidecar itself is broken, never that the gateway is.
# Standard-library client, so each run costs a few milliseconds.
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD ["brokersre-sidecar", "healthcheck"]

ENTRYPOINT ["brokersre-sidecar"]
CMD ["run"]
