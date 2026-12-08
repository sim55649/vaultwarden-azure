#!/usr/bin/env bash
# Roll out a new image without ever running two Litestream writers at the same
# time: stop the active revision first (graceful shutdown + final sync), then
# start the new one. If the new revision is not healthy, roll back the same way.
#
# Usage: scripts/rollout.sh <resource-group> <image@sha256:...> [public-url]
# Env:   AZ (default: az), APP (default: ca-vw), JOB (default: caj-vw-backup)
set -euo pipefail

RG=$1
IMAGE=$2
URL=${3:-}
AZ=${AZ:-az}
APP=${APP:-ca-vw}
JOB=${JOB:-caj-vw-backup}

current_image() {
  $AZ containerapp show -g "$RG" -n "$APP" \
    --query 'properties.template.containers[0].image' -o tsv
}

stop_active_revisions() {
  local rev n i
  for rev in $($AZ containerapp revision list -g "$RG" -n "$APP" \
      --query '[?properties.active].name' -o tsv); do
    echo "stopping revision $rev"
    $AZ containerapp revision deactivate -g "$RG" -n "$APP" --revision "$rev" -o none
    for i in $(seq 1 24); do
      n=$($AZ containerapp replica list -g "$RG" -n "$APP" --revision "$rev" \
        --query 'length(@)' -o tsv 2>/dev/null || echo 0)
      [ "${n:-0}" = 0 ] && break
      sleep 5
    done
  done
}

switch_to() {
  stop_active_revisions
  $AZ containerapp update -g "$RG" -n "$APP" --image "$1" -o none
  local latest
  latest=$($AZ containerapp show -g "$RG" -n "$APP" \
    --query 'properties.latestRevisionName' -o tsv)
  $AZ containerapp revision activate -g "$RG" -n "$APP" --revision "$latest" -o none 2>/dev/null || true
  echo "running $1 (revision $latest)"
}

healthy() {
  [ -z "$URL" ] && return 0
  local i
  for i in $(seq 1 18); do
    if curl -fsS --max-time 20 "$URL/alive" >/dev/null 2>&1; then
      echo "health check ok: $URL/alive"
      return 0
    fi
    sleep 10
  done
  return 1
}

previous=$(current_image)
if [ "$previous" = "$IMAGE" ]; then
  echo "already running $IMAGE"
  exit 0
fi

switch_to "$IMAGE"
if ! healthy; then
  echo "new image is not healthy: rolling back to $previous" >&2
  switch_to "$previous"
  healthy || echo "WARNING: rollback is not healthy either, check the logs" >&2
  exit 1
fi

$AZ containerapp job update -g "$RG" -n "$JOB" --image "$IMAGE" -o none
echo "backup job updated"
