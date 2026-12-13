#!/bin/sh
# Container entrypoint: apply database migrations, then start the server —
# so a one-command deploy reaches a schema-synced, running app.
set -eu

# This shell is PID 1 while migrations run, and PID 1 gets no default
# signal handling: a `docker stop` mid-migration would wait out the grace
# period and end in SIGKILL. Run the step in the background and forward
# TERM/INT to it instead.
run_forwarding_signals() {
    "$@" &
    child=$!
    trap 'kill -TERM "$child" 2>/dev/null' TERM INT
    # `wait` returns early when a trapped signal arrives; keep waiting until
    # the child has actually exited, then report its status.
    while :; do
        if wait "$child"; then status=0; else status=$?; fi
        kill -0 "$child" 2>/dev/null || break
    done
    trap - TERM INT
    return "$status"
}

# migrate-locked wraps Fluent's migrator in a Postgres advisory lock so
# concurrently booting replicas can't race CREATE TABLE/INDEX.
echo "==> Applying database migrations"
run_forwarding_signals ./App migrate-locked --env "${APP_ENV:-production}"

# exec: the server replaces the shell as PID 1 and receives SIGTERM
# directly, so Vapor shuts down gracefully.
echo "==> Starting server"
exec ./App serve --hostname 0.0.0.0 --port 8080 --env "${APP_ENV:-production}"
