#!/bin/sh
# Debris backup sidecar: one pg_dump per day into /backups, keeping the
# last BACKUP_DAILY days (7) and one a week for BACKUP_WEEKLY weeks before
# that (4).
#
# The rotation is load-bearing for privacy, not just disk space: dump
# archives are the retention leak. The app deletes reports after
# RETENTION_MONTHS, but a dump taken before the purge still holds them, so
# a deleted report survives here for as long as the oldest dump does: five
# weeks with the defaults. Whatever the two settings say, no dump is kept
# longer than RETENTION_MONTHS (give this container the app's).
#
# A failed dump (Postgres restarting, disk full, version mismatch) is
# logged and retried an hour later; it never ends the loop — a backup
# sidecar that silently exits also stops pruning, so old dumps would
# outlive the retention promise. Run it with `restart: unless-stopped`
# anyway.
#
# Optional encryption: set BACKUP_GPG_RECIPIENT_FILE to an armored GPG
# public key mounted into the container; dumps are then written as
# debris-<day>.dump.gpg and the private key never touches this host.
#
# These dumps sit on the same host as the database. Copy /backups off-host
# (object storage, another machine) — see README ▸ Backups.
set -u

HOST="${BACKUP_PGHOST:-postgres}"
USER="${BACKUP_PGUSER:-admin}"
DB="${BACKUP_PGDATABASE:-debris}"
MONTHS="${RETENTION_MONTHS:-6}"
DAYS=$((MONTHS * 30))
DAILY="${BACKUP_DAILY:-7}"
WEEKLY="${BACKUP_WEEKLY:-4}"
RECIPIENT_FILE="${BACKUP_GPG_RECIPIENT_FILE:-}"
RETRY_SECONDS="${BACKUP_RETRY_SECONDS:-3600}"

log() {
    echo "backup: $*"
}

# One dump; returns non-zero (leaving no partial file behind) on failure.
dump_once() {
    stamp="$(date -u +%F)"
    target="/backups/debris-${stamp}.dump"
    partial="${target}.partial"

    if ! pg_dump -h "$HOST" -U "$USER" -Fc "$DB" > "$partial"; then
        rm -f "$partial"
        return 1
    fi

    if [ -n "$RECIPIENT_FILE" ]; then
        if ! gpg --batch --yes --quiet --trust-model always \
            --recipient-file "$RECIPIENT_FILE" \
            --output "${partial}.gpg" --encrypt "$partial"; then
            rm -f "$partial" "${partial}.gpg"
            return 1
        fi
        rm -f "$partial"
        mv "${partial}.gpg" "${target}.gpg"
        log "wrote ${target}.gpg"
    else
        mv "$partial" "$target"
        log "wrote ${target}"
    fi
}

# Oldest first, so the dump kept for a week is its first: it stays the same
# one from day to day, and a week whose Monday dump failed keeps its Tuesday.
# Ages count from the newest dump, so while dumps are failing the good ones
# stay. Only the retention window counts from today.
prune() {
    log "keeping ${DAILY} daily and ${WEEKLY} weekly dumps, none over ${DAYS} days"
    today="$(($(date -u +%s) / 86400))"
    newest=""
    for file in /backups/debris-*.dump /backups/debris-*.dump.gpg; do
        stamp="${file#/backups/debris-}"
        taken="$(date -u -d "${stamp%%.*}" +%s 2> /dev/null)" || continue
        day=$((taken / 86400))
        if [ "${newest:-0}" -lt "$day" ] && [ "$day" -le "$today" ]; then newest="$day"; fi
    done
    kept_week=""
    for file in /backups/debris-*.dump /backups/debris-*.dump.gpg; do
        [ -e "$file" ] && echo "$file"
    done | sort | while read -r file; do
        stamp="${file#/backups/debris-}"
        stamp="${stamp%%.*}"
        # Only names this script writes; the mtime rule below gets the rest.
        taken="$(date -u -d "$stamp" +%s 2> /dev/null)" || continue
        if [ $((today - taken / 86400)) -le "$DAYS" ]; then
            age=$((newest - taken / 86400))
            [ "$age" -lt "$DAILY" ] && continue
            week="$(date -u -d "$stamp" +%G-%V)"
            if [ "$age" -lt $((DAILY + WEEKLY * 7)) ] && [ "$week" != "$kept_week" ]; then
                kept_week="$week"
                continue
            fi
        fi
        rm -f "$file"
    done
    find /backups -name 'debris-*.dump' -mtime "+${DAYS}" -delete
    find /backups -name 'debris-*.dump.gpg' -mtime "+${DAYS}" -delete
    find /backups -name '*.partial*' -mtime +1 -delete
}

while true; do
    if dump_once; then
        prune
        sleep 86400
    else
        log "pg_dump FAILED; retrying in ${RETRY_SECONDS}s"
        # Prune even on failure: retention must not depend on dumps working.
        prune
        sleep "$RETRY_SECONDS"
    fi
done
