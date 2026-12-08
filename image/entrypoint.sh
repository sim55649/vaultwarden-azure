#!/bin/sh
# Restore the SQLite database from Azure Blob Storage (Litestream), then run
# Vaultwarden as an unprivileged user under `litestream replicate -exec`.
#
# Safety rules:
#  - never start with an empty vault by accident: if the replica has no backup,
#    start only when ALLOW_EMPTY_START=true (used once, for the first deploy);
#  - if the restore fails (identity, permissions, network), exit instead of
#    starting: Container Apps retries and the error shows up in the logs;
#  - the RSA key that signs sessions must come from Key Vault, otherwise every
#    restart would log out all clients.
set -eu

DB=/data/db.sqlite3
APP_UID=10001
APP_GID=10001

log() { echo "[entrypoint] $*"; }
die() { echo "[entrypoint] FATAL: $*" >&2; exit 1; }

# PID 1 ignores signals without a handler: let a stop during startup work.
child=""
trap '[ -n "$child" ] && kill "$child" 2>/dev/null; echo "[entrypoint] stopped during startup" >&2; exit 143' TERM INT

restore_db() {
  # The Azure SDK retries for a long time when the storage is unreachable:
  # fail after RESTORE_TIMEOUT seconds so that the reason shows up in the logs.
  timeout -k 10 "${RESTORE_TIMEOUT:-60}" \
    litestream restore -config /etc/litestream.yml -if-replica-exists \
    -integrity-check full "$DB" &
  child=$!
  wait "$child"
}

: "${LITESTREAM_AZURE_ACCOUNT_NAME:?LITESTREAM_AZURE_ACCOUNT_NAME is not set}"
: "${LITESTREAM_AZURE_CONTAINER:?LITESTREAM_AZURE_CONTAINER is not set}"

mkdir -p /data

# 1. Database
if [ ! -e "$DB" ]; then
  rm -rf "$DB-wal" "$DB-shm" /data/.db.sqlite3-litestream
  log "no local database, restoring from the replica"
  restore_db || die "restore failed or timed out (identity, permissions or network): refusing to start"
  child=""
  if [ ! -e "$DB" ]; then
    [ "${ALLOW_EMPTY_START:-false}" = "true" ] \
      || die "the replica has no backup and ALLOW_EMPTY_START is not 'true': refusing to start with an empty vault"
    log "the replica is empty: first start with a new database (ALLOW_EMPTY_START=true)"
  else
    log "database restored"
  fi
fi

# 2. RSA key used by Vaultwarden to sign sessions (Key Vault secret volume)
if [ -s /secrets/rsa_key.pem ]; then
  install -m 0600 -o "$APP_UID" -g "$APP_GID" /secrets/rsa_key.pem /data/rsa_key.pem
elif [ "${REQUIRE_RSA_KEY:-true}" = "true" ]; then
  die "/secrets/rsa_key.pem is missing: every restart would invalidate all sessions"
fi

# 3. Folders and ownership. Attachments and Sends live on Azure Files, which is
#    mounted with uid/gid 10001 (chown is not possible there and not needed).
chown -R "$APP_UID:$APP_GID" /data
for d in "${ATTACHMENTS_FOLDER:-/data/attachments}" "${SENDS_FOLDER:-/data/sends}"; do
  mkdir -p "$d"
  chown "$APP_UID:$APP_GID" "$d" 2>/dev/null || true
done

# 4. Litestream replicates continuously and runs Vaultwarden as its child.
log "starting litestream + vaultwarden as uid $APP_UID"
exec setpriv --reuid="$APP_UID" --regid="$APP_GID" --clear-groups \
  --inh-caps=-all --no-new-privs \
  litestream replicate -config /etc/litestream.yml -exec /start.sh
