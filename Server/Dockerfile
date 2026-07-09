# syntax=docker/dockerfile:1
#
# Build context must be the PARENT directory (the analytics checkout) so the
# ../Debris path dependency is visible:
#   docker build -f DebrisServer/Dockerfile .
# docker-compose.yml sets this up. Production builds should switch the
# Package.swift dependency to a tagged git URL and use a plain context.

# Build stage — compiles a release binary with a static stdlib.
FROM swift:6.1-noble AS build
WORKDIR /workspace
COPY Debris ./Debris
COPY DebrisServer ./DebrisServer
WORKDIR /workspace/DebrisServer
RUN swift build -c release --static-swift-stdlib --product App

# Runtime stage — minimal, non-root (Bunting pattern adapted to Swift).
FROM ubuntu:noble AS runner
RUN apt-get update -q \
    && DEBIAN_FRONTEND=noninteractive apt-get install -qy --no-install-recommends \
        ca-certificates tzdata \
    && rm -rf /var/lib/apt/lists/*
RUN useradd --system --create-home --home-dir /app debris
WORKDIR /app
COPY --from=build /workspace/DebrisServer/.build/release/App ./App
COPY --from=build /workspace/DebrisServer/Public ./Public
COPY --from=build /workspace/DebrisServer/Resources ./Resources
COPY DebrisServer/docker-entrypoint.sh ./
RUN chmod +x docker-entrypoint.sh && chown -R debris:debris /app
USER debris
EXPOSE 8080
ENTRYPOINT ["./docker-entrypoint.sh"]
