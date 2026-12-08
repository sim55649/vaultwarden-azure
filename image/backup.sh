#!/bin/sh
# Nightly backup, run by a Container Apps Job with its own managed identity.
#
# Restores the latest database from the Litestream replica, verifies it with a
# full SQLite integrity check, and uploads a compressed copy (plus the
# attachments, if any) to the "snapshots" container. The job identity can read
# the replica and add blobs to "snapshots", but cannot delete anything.
set -eu

: "${SNAPSHOT_URL:?SNAPSHOT_URL is not set}"         # https://<account>.blob.core.windows.net/snapshots
: "${AZURE_CLIENT_ID:?AZURE_CLIENT_ID is not set}"   # client id of the job identity
: "${IDENTITY_ENDPOINT:?no managed identity endpoint}"
: "${IDENTITY_HEADER:?no managed identity header}"

ts=$(date -u +%Y-%m-%dT%H%M%SZ)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

echo "[backup] restoring the latest database from the replica"
litestream restore -config /etc/litestream.yml -integrity-check full \
  -o "$work/db.sqlite3" /data/db.sqlite3
gzip -9 "$work/db.sqlite3"

if [ -d /files ] && [ -n "$(ls -A /files 2>/dev/null)" ]; then
  echo "[backup] archiving attachments and sends"
  tar -C /files -czf "$work/files.tar.gz" .
fi

token=$(curl -fsS -H "X-IDENTITY-HEADER: $IDENTITY_HEADER" \
  "$IDENTITY_ENDPOINT?api-version=2019-08-01&resource=https%3A%2F%2Fstorage.azure.com%2F&client_id=$AZURE_CLIENT_ID" \
  | sed -n 's/.*"access_token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
[ -n "$token" ] || { echo "[backup] FATAL: no token from the managed identity" >&2; exit 1; }

upload() { # $1 = local file, $2 = blob name
  curl -fsS -T "$1" \
    -H "Authorization: Bearer $token" \
    -H "x-ms-version: 2021-08-06" \
    -H "x-ms-blob-type: BlockBlob" \
    -H "Content-Type: application/octet-stream" \
    "$SNAPSHOT_URL/$2" >/dev/null
  echo "[backup] uploaded $2 ($(wc -c < "$1") bytes)"
}

upload "$work/db.sqlite3.gz" "db/$ts.sqlite3.gz"
if [ -f "$work/files.tar.gz" ]; then
  upload "$work/files.tar.gz" "files/$ts.tar.gz"
fi
echo "[backup] done"
