#!/bin/sh
# Restore the SQLite database from Azure Blob Storage (Litestream), then run
# Vaultwarden as an unprivileged user under `litestream replicate -exec`.
# Optionally publish it only inside a Tailscale tailnet (TS_ENABLED=true).
#
# Safety rules:
#  - single writer: before restoring, take an exclusive lease on a lock blob
#    (Azure Blob lease, 60 s, renewed every 20 s on one kept-alive connection). A second instance, e.g. an
#    old revision Container Apps keeps alive during an update, waits until the
#    first one has stopped and released the lock. If the lease cannot be
#    renewed, this instance stops itself before another one can take over;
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
LOCK_URL=${LOCK_URL:-}
API_VERSION=2021-08-06
TS_ENABLED=${TS_ENABLED:-false}
TS_HOSTNAME=${TS_HOSTNAME:-vault}
TS_STATE_DIR=${TS_STATE_DIR:-/tsstate}
TS_SOCKET=/tmp/tailscaled.sock

child=""
main_pid=""
keeper_pid=""
tsd_pid=""
ts_helper_pid=""
ts_watch_pid=""
lease_id=""
token=""

log() { echo "[entrypoint] $*"; }
die() { echo "[entrypoint] FATAL: $*" >&2; release_lock; exit 1; }
as_app() { setpriv --reuid="$APP_UID" --regid="$APP_GID" --clear-groups --inh-caps=-all --no-new-privs "$@"; }

# ---------------------------------------------------------------- writer lock

get_token() {
  token=$(curl -fsS --max-time 10 -H "X-IDENTITY-HEADER: ${IDENTITY_HEADER:-}" \
    "${IDENTITY_ENDPOINT:-}?api-version=2019-08-01&resource=https%3A%2F%2Fstorage.azure.com%2F&client_id=${AZURE_CLIENT_ID:-}" \
    2>/dev/null | sed -n 's/.*"access_token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p') || true
  [ -n "$token" ]
}

# lease <acquire|renew|release> [extra curl args]: prints the HTTP status code
lease() {
  action=$1; shift
  curl -s -o /dev/null -w '%{http_code}' --max-time 5 -X PUT "$LOCK_URL?comp=lease" \
    -H "Authorization: Bearer $token" -H "x-ms-version: $API_VERSION" \
    -H "x-ms-lease-action: $action" -H "Content-Length: 0" "$@" || true
}

acquire_lock() {
  if [ -z "$LOCK_URL" ]; then
    log "WARNING: LOCK_URL is not set, running without the writer lock (local tests only)"
    return 0
  fi
  get_token || die "cannot get a token from the managed identity"
  # Create the lock blob once; fails harmlessly if it already exists.
  curl -s -o /dev/null --max-time 10 -X PUT "$LOCK_URL" \
    -H "Authorization: Bearer $token" -H "x-ms-version: $API_VERSION" \
    -H "x-ms-blob-type: BlockBlob" -H "If-None-Match: *" -H "Content-Length: 0" || true
  proposed=$(cat /proc/sys/kernel/random/uuid)
  waited=0
  denied=0
  while :; do
    code=$(lease acquire -H "x-ms-lease-duration: 60" -H "x-ms-proposed-lease-id: $proposed")
    case $code in
      201)
        lease_id=$proposed
        log "writer lock acquired"
        return 0 ;;
      409)
        denied=0
        [ $((waited % 30)) -eq 0 ] && log "another instance holds the writer lock, waiting (${waited}s)" ;;
      401|403)
        denied=$((denied + 1))
        [ "$denied" -ge 6 ] && die "the identity is not allowed to lease $LOCK_URL (HTTP $code)"
        get_token || true ;;
      *)
        log "writer lock request failed (HTTP $code), retrying" ;;
    esac
    sleep 5 &
    child=$!; wait "$child"; child=""
    waited=$((waited + 5))
    if [ $((waited % 600)) -eq 0 ]; then get_token || true; fi
  done
}

# Writes a curl config that renews the lease $1 times, one every 20 s, over a
# single kept-alive HTTPS connection. The file holds the token: root only.
write_renew_config() {
  (
    umask 077
    {
      echo 'silent'
      echo 'request = "PUT"'
      echo 'max-time = 5'
      echo 'rate = "3/m"'
      # stderr is unbuffered: each status code reaches the reader right away
      printf '%s\n' 'write-out = "%{stderr}%{http_code}\n"'
      echo "header = \"Authorization: Bearer $token\""
      echo "header = \"x-ms-version: $API_VERSION\""
      echo 'header = "x-ms-lease-action: renew"'
      echo "header = \"x-ms-lease-id: $lease_id\""
      echo 'header = "Content-Length: 0"'
      i=0
      while [ "$i" -lt "$1" ]; do
        echo 'output = "/dev/null"'
        echo "url = \"$LOCK_URL?comp=lease\""
        i=$((i + 1))
      done
    } > /tmp/lease.cfg
  )
}

# Runs in the background: renews the lease every 20 s. Each batch of 30
# renewals (~10 min) runs in one curl process on one HTTPS connection, so the
# TLS handshake happens every ~10 min instead of three times a minute (less
# inbound traffic: Azure bills an idle replica at the idle rate only below
# 1000 bytes/s). After a failed renewal it retries every 5 s; after three
# failures in a row (at most ~45 s after the last renewal, the lease lasts 60 s)
# it stops everything, so that two writers can never overlap.
keep_lock() {
  fifo=/tmp/lease.fifo
  fails=0
  while :; do
    get_token || true
    write_renew_config "${LEASE_BATCH:-30}"
    rm -f "$fifo"
    mkfifo -m 600 "$fifo"
    curl -K /tmp/lease.cfg > /dev/null 2> "$fifo" &
    cpid=$!
    while read -r code; do
      if [ "$code" = 200 ]; then
        fails=0
        continue
      fi
      fails=1
      log "writer lock renewal failed (HTTP $code, attempt $fails)"
      kill "$cpid" 2>/dev/null || true
      break
    done < "$fifo"
    wait "$cpid" 2>/dev/null || true
    rm -f "$fifo" /tmp/lease.cfg
    while [ "$fails" -gt 0 ]; do
      if [ "$fails" -ge 3 ]; then
        log "writer lock lost: stopping to avoid two writers"
        kill -TERM "$main_pid" 2>/dev/null || true
        return 1
      fi
      sleep 5
      get_token || true
      code=$(lease renew -H "x-ms-lease-id: $lease_id")
      if [ "$code" = 200 ]; then
        fails=0
      else
        fails=$((fails + 1))
        log "writer lock renewal failed (HTTP $code, attempt $fails)"
      fi
    done
  done
}

release_lock() {
  [ -n "$lease_id" ] || return 0
  get_token || true
  code=$(lease release -H "x-ms-lease-id: $lease_id")
  lease_id=""
  log "writer lock released (HTTP $code)"
}

# ---------------------------------------------------------------- tailscale

ts() { as_app tailscale --socket="$TS_SOCKET" "$@"; }

# Runs in the background: joins the tailnet (the first time it prints a login
# URL to approve this node; the node state is kept on Azure Files) and
# publishes Vaultwarden on https://<hostname>.<tailnet>.ts.net.
ts_connect() {
  i=0
  while [ ! -S "$TS_SOCKET" ] && [ "$i" -lt 60 ]; do sleep 1; i=$((i + 1)); done
  until ts up --hostname="$TS_HOSTNAME" --accept-dns=false ${TS_AUTHKEY:+--auth-key="$TS_AUTHKEY"}; do
    log "tailscale up failed, retrying in 30s"
    sleep 30
  done
  until ts serve --bg http://127.0.0.1:8080; do
    log "cannot publish over HTTPS yet (enable HTTPS certificates in the Tailscale admin console, DNS page): retrying in 60s"
    sleep 60
  done
  log "published on https://$(ts status --json --peers=false | sed -n 's/.*"DNSName"[[:space:]]*:[[:space:]]*"\([^"]*\)\.".*/\1/p' | head -1)"
}

# Runs in the background: if tailscaled stops answering, restart the container.
ts_watch() {
  fails=0
  while sleep 30; do
    if ts status --json --peers=false >/dev/null 2>&1; then
      fails=0
      continue
    fi
    fails=$((fails + 1))
    if [ "$fails" -ge 3 ]; then
      log "tailscaled is not answering: restarting the container"
      kill -TERM "$main_pid" 2>/dev/null || true
      return 1
    fi
  done
}

start_tailscale() {
  mkdir -p "$TS_STATE_DIR"
  chown "$APP_UID:$APP_GID" "$TS_STATE_DIR" 2>/dev/null || true
  # Userspace networking: no root, no TUN device. --no-logs-no-support: nothing
  # is uploaded to Tailscale's log servers.
  if [ "${TS_DEBUG:-false}" = "true" ]; then
    as_app tailscaled --tun=userspace-networking --statedir="$TS_STATE_DIR" \
      --socket="$TS_SOCKET" --no-logs-no-support &
  else
    as_app tailscaled --tun=userspace-networking --statedir="$TS_STATE_DIR" \
      --socket="$TS_SOCKET" --no-logs-no-support >/dev/null 2>&1 &
  fi
  tsd_pid=$!
  ts_connect &
  ts_helper_pid=$!
  ts_watch &
  ts_watch_pid=$!
  log "tailscale started (hostname $TS_HOSTNAME)"
}

# ---------------------------------------------------------------- shutdown

stop_bg() { for p in "$@"; do if [ -n "$p" ]; then kill "$p" 2>/dev/null || true; fi; done; }

cleanup() {
  stop_bg "$keeper_pid" "$ts_helper_pid" "$ts_watch_pid"
  if [ -n "$tsd_pid" ]; then
    kill -TERM "$tsd_pid" 2>/dev/null || true
    wait "$tsd_pid" 2>/dev/null || true
  fi
  release_lock
}

# shellcheck disable=SC2329 # invoked by the trap below
on_term() {
  log "stop requested"
  if [ -n "$child" ]; then kill "$child" 2>/dev/null || true; fi
  if [ -n "$main_pid" ]; then
    kill -TERM "$main_pid" 2>/dev/null || true
    wait "$main_pid" 2>/dev/null || true
  fi
  cleanup
  exit 143
}
# PID 1 ignores signals without a handler.
trap on_term TERM INT

# ---------------------------------------------------------------- startup

: "${LITESTREAM_AZURE_ACCOUNT_NAME:?LITESTREAM_AZURE_ACCOUNT_NAME is not set}"
: "${LITESTREAM_AZURE_CONTAINER:?LITESTREAM_AZURE_CONTAINER is not set}"

mkdir -p /data

# 0. Single writer
acquire_lock

# 1. Database
if [ ! -e "$DB" ]; then
  rm -rf "$DB-wal" "$DB-shm" /data/.db.sqlite3-litestream
  log "no local database, restoring from the replica"
  # The Azure SDK retries for a long time when the storage is unreachable:
  # give up after RESTORE_TIMEOUT seconds so that the reason shows up in the logs.
  timeout -k 10 "${RESTORE_TIMEOUT:-60}" \
    litestream restore -config /etc/litestream.yml -if-replica-exists \
    -integrity-check full "$DB" &
  child=$!
  wait "$child" || die "restore failed or timed out (identity, permissions or network): refusing to start"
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
as_app litestream replicate -config /etc/litestream.yml -exec /start.sh &
main_pid=$!
if [ -n "$lease_id" ]; then
  keep_lock &
  keeper_pid=$!
fi
log "litestream + vaultwarden started as uid $APP_UID"

# 5. Private access through Tailscale (after the lock: one node at a time).
if [ "$TS_ENABLED" = "true" ]; then
  start_tailscale
fi

rc=0
wait "$main_pid" || rc=$?
main_pid=""
if [ -n "$keeper_pid" ] && ! kill -0 "$keeper_pid" 2>/dev/null && [ "$rc" -eq 0 ]; then
  rc=75 # the lock keeper stopped us: report a failure, not a clean exit
fi
cleanup
log "exited with code $rc"
exit "$rc"
