#!/usr/bin/env bash
# End to end: the SDK's real uploader and debris-symbols' real uploader
# against a running DebrisServer and Postgres (Tests/DebrisTests/
# EndToEndTests.swift, Tests/DebrisSymbolsKitTests/SymbolsEndToEndTests.swift).
#
# Needs macOS 27 with Xcode 27 (the SDK builds against MetricKit), and a
# throwaway Postgres database in DATABASE_URL, named *_e2e or *_test, that
# the script may migrate and write to. It registers com.example.demo
# there, the app every fixture is for; if the app already exists it
# rotates its keys instead.
#
#   DATABASE_URL=postgres://admin:admin123@localhost:5433/debris_e2e scripts/end-to-end.sh
#
# The "End to end" CI job runs it.
set -euo pipefail

: "${DATABASE_URL:?set DATABASE_URL to a Postgres database for the test server}"
export DATABASE_URL
# Rotating com.example.demo's keys would break a real app using them, so
# only a database named as a throwaway one will do.
database=${DATABASE_URL##*/}
database=${database%%\?*}
case "$database" in
  *_e2e | *_test) ;;
  *)
    echo "DATABASE_URL names the database '$database'; use a throwaway one named *_e2e or *_test." >&2
    exit 1
    ;;
esac
repo=$(cd "$(dirname "$0")/.." && pwd)
port=${DEBRIS_E2E_PORT:-8791}
base_url="http://127.0.0.1:$port"
work=$(mktemp -d)

echo "== Building the server"
cd "$repo/Server"
swift build --product App
app="$(swift build --show-bin-path)/App"

echo "== Migrating and registering com.example.demo"
"$app" migrate --yes
# Each command prints its error and exits 0 for a bad bundle ID, and
# fails outright for anything else (say, no database).
if ! keys=$("$app" register-app --name "End to end" --bundle-id com.example.demo 2>&1); then
  echo "register-app failed:" >&2
  echo "$keys" >&2
  exit 1
fi
if grep -q 'already registered' <<<"$keys"; then
  if ! keys=$("$app" rotate-key --bundle-id com.example.demo 2>&1 &&
              "$app" rotate-symbols-key --bundle-id com.example.demo 2>&1); then
    echo "Rotating com.example.demo's keys failed:" >&2
    echo "$keys" >&2
    exit 1
  fi
fi
ingest_key=$(grep -oE 'dbr_[A-Za-z0-9_-]+' <<<"$keys" | head -n 1)
symbols_key=$(grep -oE 'dbrs_[A-Za-z0-9_-]+' <<<"$keys" | head -n 1)
if [ -z "$ingest_key" ] || [ -z "$symbols_key" ]; then
  echo "Could not read the app's keys from:" >&2
  echo "$keys" >&2
  exit 1
fi

echo "== Starting the server on $base_url"
"$app" serve --hostname 127.0.0.1 --port "$port" >"$work/server.log" 2>&1 &
server=$!
trap 'kill "$server" 2>/dev/null || true; rm -rf "$work"' EXIT
ready=false
for _ in $(seq 1 60); do
  if curl -fsS "$base_url/api/v1/ready" >/dev/null 2>&1; then
    ready=true
    break
  fi
  if ! kill -0 "$server" 2>/dev/null; then break; fi
  sleep 1
done
if [ "$ready" != true ]; then
  echo "The server never became ready:" >&2
  cat "$work/server.log" >&2
  exit 1
fi

echo "== Running the end-to-end suites"
cd "$repo"
status=0
DEBRIS_E2E_BASE_URL="$base_url" \
DEBRIS_E2E_INGEST_KEY="$ingest_key" \
DEBRIS_E2E_SYMBOLS_KEY="$symbols_key" \
  swift test --filter 'EndToEndTests' 2>&1 | tee "$work/test.log" || status=$?

# A skipped suite passes silently (it would mean the variables didn't reach
# it), and a renamed or compiled-out one simply vanishes: each must say it
# passed.
for suite in EndToEndTests SymbolsEndToEndTests; do
  if ! grep -qE "Suite $suite passed" "$work/test.log"; then
    echo "The $suite suite didn't run and pass." >&2
    status=1
  fi
done
if [ "$status" -ne 0 ]; then
  echo "== Server log" >&2
  cat "$work/server.log" >&2
fi
exit "$status"
