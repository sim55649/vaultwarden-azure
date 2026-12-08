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

case "${ALLOWED_IP_RANGES:-}" in
  cloudflare) ranges=$(curl -fsS https://www.cloudflare.com/ips-v4 | jq -R . | jq -sc 'map(select(length > 0))') ;;
  "") ranges='[]' ;;
  *) ranges=$(printf '%s\n' $ALLOWED_IP_RANGES | jq -R . | jq -sc .) ;;
esac

# Never let two revisions write to the replica at the same time: if the app
# exists, stop its active revision before the template changes.
if $AZ containerapp show -g "$RG" -n "$APP" -o none 2>/dev/null; then
  for rev in $($AZ containerapp revision list -g "$RG" -n "$APP" --query '[?properties.active].name' -o tsv); do
    echo "stopping revision $rev"
    $AZ containerapp revision deactivate -g "$RG" -n "$APP" --revision "$rev" -o none
  done
  sleep 20
fi

$AZ deployment group create -g "$RG" -n vaultwarden \
  --template-file infra/main.bicep \
  --parameters prefix="$PREFIX" image="$image" adminPrincipalId="$admin" \
               githubRepo="$GITHUB_REPO" domain="${DOMAIN:-}" ipHeader="$IP_HEADER" \
               allowedIpRanges="$ranges" minReplicas="$MIN_REPLICAS" deployApp=true \
               "$@" \
  --query 'properties.outputs' -o json
