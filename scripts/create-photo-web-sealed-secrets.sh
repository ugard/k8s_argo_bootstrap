#!/bin/bash
# Sekrety photo-web (ns photo-web) i photo-helper (ns syncthing): wspólny token helperów, klucze S3 garage, klucz API Immicha.
# Domyślnie bierze klucze z tego komputera: remote "garage" z rclone.conf i ~/.config/tripsort/immich.env.
# Zapisuje tylko zaszyfrowane pliki i token dla lokalnego helpera; wartości nie wypisuje.

set -euo pipefail
cd "$(dirname "$0")/.."

CONTROLLER_NAME="${SEALED_SECRETS_CONTROLLER_NAME:-sealed-secrets-controller}"
CONTROLLER_NAMESPACE="${SEALED_SECRETS_CONTROLLER_NAMESPACE:-kube-system}"
TOKEN_FILE="${TOKEN_FILE:-$HOME/.config/photo-helper/token}"
IMMICH_ENV="${IMMICH_ENV:-$HOME/.config/tripsort/immich.env}"

for c in kubectl kubeseal jq rclone openssl; do
    command -v "$c" > /dev/null || { echo "Error: brak programu $c"; exit 1; }
done

rclone_key() {
    rclone config dump | jq -r --arg k "$1" '.garage[$k] // empty'
}

ACCESS_KEY="${GARAGE_ACCESS_KEY_ID:-$(rclone_key access_key_id)}"
SECRET_KEY="${GARAGE_SECRET_ACCESS_KEY:-$(rclone_key secret_access_key)}"
IMMICH_KEY="${IMMICH_API_KEY:-$(sed -nE 's/^(export )?IMMICH_API_KEY=//p' "$IMMICH_ENV" | tr -d "\"'")}"
[[ -n "$ACCESS_KEY" && -n "$SECRET_KEY" ]] || { echo "Error: brak kluczy garage (remote garage w rclone)"; exit 1; }
[[ -n "$IMMICH_KEY" ]] || { echo "Error: brak IMMICH_API_KEY w $IMMICH_ENV"; exit 1; }

# istniejący token zostaje: helpery, które już go mają, nie stracą dostępu
if [[ ! -s "$TOKEN_FILE" ]]; then
    mkdir -p "$(dirname "$TOKEN_FILE")"
    (umask 077; openssl rand -hex 24 > "$TOKEN_FILE")
    echo "nowy token: $TOKEN_FILE"
fi
TOKEN="$(< "$TOKEN_FILE")"

# seal <ns> <nazwa> <plik> KLUCZ=wartość...  (wartości przez /dev/fd, nie w argumentach programów)
seal() {
    local ns="$1" name="$2" out="$3" sealed
    shift 3
    sealed="$(kubectl create secret generic "$name" -n "$ns" --dry-run=client -o json --from-env-file=<(printf '%s\n' "$@") \
        | kubeseal --controller-name "$CONTROLLER_NAME" --controller-namespace "$CONTROLLER_NAMESPACE" --format yaml)"
    printf '%s\n' "$sealed" > "$out"
    echo "zapisano $out"
}

seal photo-web photo-web apps/photo-web/sealed_secret.yaml \
    "PHOTOWEB_TOKEN=$TOKEN" "IMMICH_API_KEY=$IMMICH_KEY" \
    "RCLONE_CONFIG_GARAGE_ACCESS_KEY_ID=$ACCESS_KEY" "RCLONE_CONFIG_GARAGE_SECRET_ACCESS_KEY=$SECRET_KEY"
seal syncthing photo-helper apps/syncthing/sealed_secret_photo_helper.yaml \
    "PHOTOWEB_TOKEN=$TOKEN" \
    "RCLONE_CONFIG_GARAGE_ACCESS_KEY_ID=$ACCESS_KEY" "RCLONE_CONFIG_GARAGE_SECRET_ACCESS_KEY=$SECRET_KEY"

sed -i 's/^  # - sealed_secret.yaml$/  - sealed_secret.yaml/' apps/photo-web/kustomization.yaml
echo "Dalej: git add apps/photo-web apps/syncthing/sealed_secret_photo_helper.yaml, commit, push, sync w Argo"
