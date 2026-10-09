# syntax=docker/dockerfile:1
#
# Build context is the PARENT directory holding both checkouts, so the
# ../Debris path dependency (the DebrisModels wire contract) is visible:
#
#   docker build -f DebrisServer/Dockerfile .
#
# This is how CI builds and publishes the image: it checks out the SDK repo
# beside this one and records the exact SDK commit in the image's
# io.debris.sdk-commit OCI label, so every image is reproducible from
# (server commit, SDK commit) without an SDK release tag per server build.
# DebrisServer/Dockerfile.dockerignore (BuildKit's per-Dockerfile ignore
# file) keeps both repos' .build, .git and .env out of the context.
#
# Base images are pinned by digest; Dependabot proposes updates.

# Build stage — a release binary with a static Swift stdlib.
FROM swift:6.1-noble@sha256:6e43114610e161e38ad41636ebcafd6940dc67dfab355eace3a0ca100b2263db AS build
WORKDIR /workspace

# Dependencies first: resolution only re-runs when a manifest or the
# lockfile changes, and fails fast if Package.resolved is out of date.
COPY Debris/Package.swift Debris/
COPY DebrisServer/Package.swift DebrisServer/Package.resolved DebrisServer/
RUN --mount=type=cache,id=debris-server-build,target=/workspace/DebrisServer/.build \
    swift package --package-path DebrisServer resolve --force-resolved-versions

COPY Debris Debris
COPY DebrisServer DebrisServer
# The build directory is a BuildKit cache mount, so rebuilds on the same
# builder are incremental; the binary is staged out of it before the step
# ends (cache mounts aren't part of the layer).
RUN --mount=type=cache,id=debris-server-build,target=/workspace/DebrisServer/.build \
    cd DebrisServer \
    && swift build -c release --static-swift-stdlib --product App \
    && mkdir -p /staging \
    && cp "$(swift build -c release --show-bin-path)/App" /staging/App \
    && cp /usr/libexec/swift/linux/swift-backtrace-static /staging/swift-backtrace

# Runtime stage — minimal, non-root (Bunting pattern adapted to Swift).
FROM ubuntu:noble@sha256:534baea6a22c03a63003dbc8dbe78fe34bc0d7e595d9a9dc9834884ff530eb55 AS runner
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
COPY --from=build /workspace/DebrisServer/Public ./Public
COPY --from=build /workspace/DebrisServer/Resources ./Resources
COPY DebrisServer/docker-entrypoint.sh ./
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
