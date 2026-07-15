#!/bin/sh
# Debris backup sidecar: one pg_dump per day into /backups, pruned on the
# same window as the app's report retention.
#
# The rotation is load-bearing for privacy, not just disk space: dump
# archives are the retention leak. The app deletes reports after
# RETENTION_MONTHS, but a dump taken before the purge still holds them —
# so backup files age out on the same clock, and nothing outlives the
# promise by more than one window.
set -eu

HOST="${BACKUP_PGHOST:-postgres}"
USER="${BACKUP_PGUSER:-admin}"
DB="${BACKUP_PGDATABASE:-debris}"
MONTHS="${RETENTION_MONTHS:-6}"
DAYS=$((MONTHS * 30))

while true; do
    STAMP="$(date +%F)"
    echo "==> pg_dump ${DB} -> /backups/debris-${STAMP}.dump"
    pg_dump -h "$HOST" -U "$USER" -Fc "$DB" > "/backups/debris-${STAMP}.dump.partial"
    mv "/backups/debris-${STAMP}.dump.partial" "/backups/debris-${STAMP}.dump"

    echo "==> Pruning dumps older than ${DAYS} days (retention window)"
    find /backups -name 'debris-*.dump' -mtime "+${DAYS}" -delete
    find /backups -name '*.partial' -mtime +1 -delete

    sleep 86400
done
