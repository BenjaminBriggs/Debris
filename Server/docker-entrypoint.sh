#!/bin/sh
# Container entrypoint: apply database migrations, then start the server —
# so a one-command deploy reaches a schema-synced, running app.
set -e

echo "==> Applying database migrations"
./App migrate --yes --env "${APP_ENV:-production}"

echo "==> Starting server"
exec ./App serve --hostname 0.0.0.0 --port 8080 --env "${APP_ENV:-production}"
