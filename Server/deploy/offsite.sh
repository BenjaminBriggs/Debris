#!/bin/sh
# Debris off-site copy (deploy/docker-compose.offsite.yml): copies the
# backup container's encrypted dumps to S3-compatible storage once an hour,
# and deletes them there on the same schedule as here.
#
# Only encrypted dumps (debris-<day>.dump.gpg) ever leave the host. The
# private key isn't on the server, so neither the storage provider nor
# someone holding this server's credentials can read what's in the bucket.
#
# A copy is never replaced. The first dump of a day to arrive is the one
# kept, so a new server's first dump, taken before anything was restored
# into it, can't overwrite the last good copy of that day from the server it
# replaces.
#
# Deleting matters as much as copying: a dump still holds reports the app
# has since deleted (README ▸ Backups), so the copies are held to the dumps'
# schedule. They are thinned exactly as backup.sh thins dumps,
# applied to every dump there is, here and there together: the last
# BACKUP_DAILY days, then the first of each week for BACKUP_WEEKLY weeks,
# counted from the newest dump not dated in the future, and nothing older
# than RETENTION_MONTHS. A copy is kept whether or not its dump is still
# here, so a server rebuilt or rolled back to an older snapshot never
# deletes copies newer than its own dumps. A dump the thinning wouldn't keep
# isn't copied at all.
#
# Turn off versioning on the bucket, and don't let it keep deleted objects:
# a deleted copy must be gone.
set -u

# The trailing slash says it's a folder. Without it rclone first asks the
# storage whether the path is a file, and takes a failed answer for yes.
DEST="offsite:${OFFSITE_PATH:?set OFFSITE_PATH to a bucket, or bucket/folder}"
DEST="${DEST%/}/"
MONTHS="${RETENTION_MONTHS:-6}"
DAYS=$((MONTHS * 30))
DAILY="${BACKUP_DAILY:-7}"
WEEKLY="${BACKUP_WEEKLY:-4}"
WINDOW=$((DAILY + WEEKLY * 7))
INTERVAL="${OFFSITE_INTERVAL_SECONDS:-3600}"

log() {
    echo "offsite: $*"
}

# As the container's first process, sh ignores SIGTERM unless it traps it,
# and Docker would then kill rclone mid-upload, leaving the parts of a large
# upload behind in the bucket. So long commands run in the background, and a
# stop is passed on to them: rclone aborts its uploads when told to stop.
child=""
stopping=""
on_stop() {
    stopping=1
    if [ -n "$child" ]; then kill -TERM "$child" 2> /dev/null; fi
}
trap on_stop TERM INT

run() {
    "$@" &
    child=$!
    while :; do
        # Quietly: the shell would print "Terminated" for a stopped rclone.
        if wait "$child" 2> /dev/null; then status=0; else status=$?; fi
        kill -0 "$child" 2> /dev/null || break
    done
    child=""
    return "$status"
}

# Whether $1 is a word of the space-separated list $2.
listed() {
    case " $2 " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

# debris-2026-07-15.dump.gpg → 2026-07-15
stamp_of() {
    stamp="${1#debris-}"
    echo "${stamp%%.*}"
}

# debris-2026-07-15.dump.gpg → days since 1970, or failure for other names.
day_of() {
    secs="$(date -u -d "$(stamp_of "$1")" +%s 2> /dev/null)" || return 1
    echo $((secs / 86400))
}

sync_once() {
    for file in /backups/debris-*.dump; do
        if [ -e "$file" ]; then
            log "WARNING: unencrypted dumps are never copied off this host; give the backup container BACKUP_GPG_RECIPIENT_FILE"
            break
        fi
    done
    if ! remote="$(rclone lsf "$DEST" --files-only --include 'debris-*.dump.gpg')"; then
        log "could not list ${DEST}; copying and deleting nothing this time"
        return 1
    fi
    here=""
    for file in /backups/debris-*.dump.gpg; do
        if [ -e "$file" ]; then here="${here} ${file##*/}"; fi
    done

    today="$(($(date -u +%s) / 86400))"
    newest=""
    # shellcheck disable=SC2086 # names never contain spaces
    for name in $remote $here; do
        day="$(day_of "$name")" || continue
        if [ "$day" -le "$today" ] && { [ -z "$newest" ] || [ "$day" -gt "$newest" ]; }; then
            newest="$day"
        fi
    done
    if [ -z "$newest" ]; then newest="$today"; fi

    # backup.sh's prune, over every dump: oldest first, so the dump kept for
    # a week is its first.
    keep=""
    kept_week=""
    # shellcheck disable=SC2086
    for name in $(printf '%s\n' $remote $here | sort -u); do
        day="$(day_of "$name")" || continue
        [ $((today - day)) -le "$DAYS" ] || continue
        age=$((newest - day))
        if [ "$age" -lt "$DAILY" ]; then
            keep="${keep} ${name}"
            continue
        fi
        week="$(date -u -d "$(stamp_of "$name")" +%G-%V)"
        if [ "$age" -lt "$WINDOW" ] && [ "$week" != "$kept_week" ]; then
            kept_week="$week"
            keep="${keep} ${name}"
        fi
    done

    status=0
    # Copy the dumps to keep that aren't there yet. A dump the thinning
    # would delete straight away isn't sent at all.
    # shellcheck disable=SC2086
    there="$(printf '%s ' $remote)"
    for name in $here; do
        listed "$name" "$keep" || continue
        listed "$name" "$there" && continue
        [ -z "$stopping" ] || return 0
        # --ignore-existing: if the copy appeared since the listing, it stays.
        if ! run rclone copyto "/backups/${name}" "${DEST}${name}" \
            --ignore-existing -v --stats-log-level DEBUG; then
            [ -n "$stopping" ] || log "copying ${name} FAILED"
            status=1
        fi
    done

    # Delete the copies not kept, even when a copy failed: deleting on time
    # must not depend on uploads working.
    for name in $remote; do
        day="$(day_of "$name")" || continue
        listed "$name" "$keep" && continue
        [ -z "$stopping" ] || return 0
        if [ $((today - day)) -gt "$DAYS" ]; then
            why="older than RETENTION_MONTHS"
        elif [ $((newest - day)) -ge "$WINDOW" ]; then
            why="past the keep window"
        else
            why="an earlier dump is kept for its week"
        fi
        if run rclone deletefile "${DEST}${name}"; then
            log "deleted ${name} (${why})"
        else
            [ -n "$stopping" ] || log "deleting ${name} FAILED"
            status=1
        fi
    done
    return "$status"
}

log "copying encrypted dumps to ${DEST} every ${INTERVAL}s"
while [ -z "$stopping" ]; do
    sync_once
    [ -z "$stopping" ] || break
    run sleep "$INTERVAL"
done
log "stopped"
