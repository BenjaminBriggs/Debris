#!/bin/sh
# Container entrypoint: apply database migrations, then start the server —
# so a one-command deploy reaches a schema-synced, running app.
set -e

# migrate-locked wraps Fluent's migrator in a Postgres advisory lock so
# concurrently booting replicas can't race CREATE TABLE/INDEX.
echo "==> Applying database migrations"
./App migrate-locked --env "${APP_ENV:-production}"

echo "==> Starting server"
exec ./App serve --hostname 0.0.0.0 --port 8080 --env "${APP_ENV:-production}"
