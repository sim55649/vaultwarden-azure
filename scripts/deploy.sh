#!/usr/bin/env bash
# Deploy or update the Azure infrastructure (infra/main.bicep).
# Settings come from config.env; extra Bicep parameters can be appended, e.g.
#   scripts/deploy.sh deployApp=false
#   scripts/deploy.sh allowEmptyStart=true signupsAllowed=true
set -euo pipefail
cd "$(dirname "$0")/.."
source ./config.env
AZ=${AZ:-scripts/az}
APP="ca-$PREFIX"

$AZ group create -n "$RG" -l "$LOCATION" -o none
admin=$($AZ ad signed-in-user show --query id -o tsv)

# Image: keep the one running now, unless IMAGE is set in the environment.
image=${IMAGE:-$($AZ containerapp show -g "$RG" -n "$APP" \
  --query 'properties.template.containers[0].image' -o tsv 2>/dev/null || true)}
if [ -z "$image" ]; then
  echo "IMAGE is not set and no app is running yet: IMAGE=$IMAGE_REPO@sha256:... $0" >&2
  exit 1
fi

# Custom domains and certificates are bound with `az containerapp hostname`:
# pass the current bindings back so that a deployment never removes them.
domains=$($AZ containerapp show -g "$RG" -n "$APP" \
  --query 'properties.configuration.ingress.customDomains' -o json 2>/dev/null || true)
[ -n "$domains" ] && [ "$domains" != null ] || domains='[]'
domains=$(echo "$domains" | jq -c .)

case "${ALLOWED_IP_RANGES:-}" in
  cloudflare) ranges=$(curl -fsS https://www.cloudflare.com/ips-v4 | jq -R . | jq -sc 'map(select(length > 0))') ;;
  "") ranges='[]' ;;
  *) ranges=$(printf '%s\n' $ALLOWED_IP_RANGES | jq -R . | jq -sc .) ;;
esac

$AZ deployment group create -g "$RG" -n vaultwarden \
  --template-file infra/main.bicep \
  --parameters prefix="$PREFIX" image="$image" adminPrincipalId="$admin" \
               githubRepo="$GITHUB_REPO" domain="${DOMAIN:-}" ipHeader="$IP_HEADER" \
               allowedIpRanges="$ranges" customDomains="$domains" \
               minReplicas="$MIN_REPLICAS" deployApp=true \
               "$@" \
  --query 'properties.outputs' -o json

# Single writer: a new revision waits for the writer lock held by the old one.
# Stop every older revision Container Apps may keep alive, so it can take over.
if $AZ containerapp show -g "$RG" -n "$APP" -o none 2>/dev/null; then
  latest=$($AZ containerapp show -g "$RG" -n "$APP" --query properties.latestRevisionName -o tsv)
  for rev in $($AZ containerapp revision list -g "$RG" -n "$APP" \
      --query "[?properties.active && name!='$latest'].name" -o tsv); do
    echo "stopping old revision $rev" >&2
    $AZ containerapp revision deactivate -g "$RG" -n "$APP" --revision "$rev" -o none
  done
fi
