#!/usr/bin/env bash
# Roll out a new image.
#
# A single writer is guaranteed by the writer lock in the entrypoint: the new
# revision waits until the old one has stopped and released the lock. After the
# update every older revision is stopped explicitly (Container Apps may keep it
# alive), then the new one is checked; if it is not healthy, roll back the same way.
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

latest_revision() {
  $AZ containerapp show -g "$RG" -n "$APP" --query properties.latestRevisionName -o tsv
}

stop_old_revisions() {
  local latest rev
  latest=$(latest_revision)
  for rev in $($AZ containerapp revision list -g "$RG" -n "$APP" \
      --query "[?properties.active && name!='$latest'].name" -o tsv); do
    echo "stopping old revision $rev"
    $AZ containerapp revision deactivate -g "$RG" -n "$APP" --revision "$rev" -o none
  done
}

switch_to() {
  $AZ containerapp update -g "$RG" -n "$APP" --image "$1" -o none
  stop_old_revisions
  echo "running $1 (revision $(latest_revision))"
}

healthy() {
  local i latest state
  latest=$(latest_revision)
  for i in $(seq 1 18); do
    if [ -n "$URL" ]; then
      if curl -fsS --max-time 20 "$URL/alive" >/dev/null 2>&1; then
        echo "health check ok: $URL/alive"
        return 0
      fi
    else
      state=$($AZ containerapp revision show -g "$RG" -n "$APP" --revision "$latest" \
        --query properties.healthState -o tsv 2>/dev/null || true)
      if [ "$state" = Healthy ]; then
        echo "revision $latest is healthy"
        return 0
      fi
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
  healthy || echo "WARNING: the rollback is not healthy either, check the logs" >&2
  exit 1
fi

$AZ containerapp job update -g "$RG" -n "$JOB" --image "$IMAGE" -o none
echo "backup job updated"
