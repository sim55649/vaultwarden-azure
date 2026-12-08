#!/usr/bin/env bash
# One-time: create the RSA key Vaultwarden uses to sign sessions and store it
# in Key Vault. Vaultwarden generates the key itself in a RAM-only folder
# (/dev/shm), it is piped to Key Vault and never written to disk.
set -euo pipefail
cd "$(dirname "$0")/.."
source ./config.env
AZ=${AZ:-scripts/az}
VW_IMAGE=$(sed -n 's/^FROM \(docker.io\/vaultwarden\/server[^ ]*\).*/\1/p' image/Dockerfile)

kv=$($AZ keyvault list -g "$RG" --query '[0].name' -o tsv)
if $AZ keyvault secret show --vault-name "$kv" -n rsa-key --query id -o tsv >/dev/null 2>&1; then
  echo "rsa-key already exists in $kv"
  exit 0
fi

tmp=$(mktemp -d -p /dev/shm vwkey.XXXXXX)
trap 'podman rm -f vw-keygen >/dev/null 2>&1 || true; podman unshare rm -rf "$tmp" 2>/dev/null || rm -rf "$tmp"' EXIT
podman run -d --name vw-keygen -e I_REALLY_WANT_VOLATILE_STORAGE=true -v "$tmp:/data" "$VW_IMAGE" >/dev/null
for _ in $(seq 1 30); do
  [ -s "$tmp/rsa_key.pem" ] && break
  sleep 1
done
podman rm -f vw-keygen >/dev/null
[ -s "$tmp/rsa_key.pem" ] || { echo "key generation failed" >&2; exit 1; }

podman unshare cat "$tmp/rsa_key.pem" \
  | $AZ keyvault secret set --vault-name "$kv" -n rsa-key --file /dev/stdin --encoding utf-8 \
      --content-type application/x-pem-file --query id -o tsv
echo "rsa-key stored in $kv"
