# syntax=docker/dockerfile:1
#
# Build context is the REPOSITORY ROOT, so the server's `..` path
# dependency (DebrisModels, the wire contract) is in the context:
#
#   docker build -f Server/Dockerfile .
#
# Only the server and the parts of the SDK package it compiles are copied
# in, so a change to the iOS reporter or the symbols CLI doesn't invalidate
# the build layers. Server/Dockerfile.dockerignore (BuildKit's
# per-Dockerfile ignore file) keeps .build, .git and .env out of the
# context.
#
# Base images are pinned by digest; Dependabot proposes updates.

# Build stage — a release binary with a static Swift stdlib.
FROM swift:6.4-noble@sha256:2bc2056cd84d930f86b8a292858f7696b0e469e95d06cd74f4a542666dd32222 AS build
WORKDIR /workspace

# Dependencies first: resolution only re-runs when a manifest or the
# lockfile changes, and fails fast if Package.resolved is out of date.
COPY Package.swift ./
COPY Server/Package.swift Server/Package.resolved Server/
RUN --mount=type=cache,id=debris-server-build,target=/workspace/Server/.build \
    swift package --package-path Server resolve --force-resolved-versions

# On Linux the root manifest declares only DebrisModels and its tests (see
# Package.swift), so these two folders are the whole SDK side of the build.
COPY Sources/DebrisModels Sources/DebrisModels
COPY Tests/DebrisModelsTests Tests/DebrisModelsTests
COPY Server Server
# The build directory is a BuildKit cache mount, so rebuilds on the same
# builder are incremental; the binary is staged out of it before the step
# ends (cache mounts aren't part of the layer).
RUN --mount=type=cache,id=debris-server-build,target=/workspace/Server/.build \
    cd Server \
    && swift build -c release --static-swift-stdlib --product App \
    && mkdir -p /staging \
    && cp "$(swift build -c release --show-bin-path)/App" /staging/App \
    && cp /usr/libexec/swift/linux/swift-backtrace-static /staging/swift-backtrace

# Runtime stage — minimal, non-root (Bunting pattern adapted to Swift).
FROM ubuntu:noble@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391 AS runner
# curl serves the HEALTHCHECK below.
RUN apt-get update -q \
    && DEBIAN_FRONTEND=noninteractive apt-get install -qy --no-install-recommends \
        ca-certificates tzdata curl \
    && rm -rf /var/lib/apt/lists/*
# No home directory: the process needs no writable path at all.
RUN useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin debris
WORKDIR /app
# Everything under /app stays root-owned and read-only to the runtime user,
# so a compromised process can't rewrite its own binary or templates.
COPY --from=build /staging/App /staging/swift-backtrace ./
COPY --from=build /workspace/Server/Public ./Public
COPY --from=build /workspace/Server/Resources ./Resources
COPY Server/docker-entrypoint.sh ./
RUN chmod 0755 App swift-backtrace docker-entrypoint.sh
# Symbolicated backtraces on a server crash (the static stdlib needs the
# backtracer's path spelled out).
ENV SWIFT_BACKTRACE=enable=yes,sanitize=yes,threads=all,images=all,interactive=no,swift-backtrace=/app/swift-backtrace
USER debris
EXPOSE 8080
# Readiness, not liveness: a dead database pool fails the check, so
# `depends_on: condition: service_healthy` and orchestrators mean something.
HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 \
    CMD curl -fsS http://127.0.0.1:8080/api/v1/ready > /dev/null || exit 1
ENTRYPOINT ["/app/docker-entrypoint.sh"]
