#!/bin/bash
# Tworzy SealedSecret dla alert-push: nowy sekret parowania i klucz konta usługi Firebase.
# Ponowne uruchomienie zmienia sekret parowania, więc telefon trzeba sparować od nowa.

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

SA_FILE="${1:-$HOME/.config/alert-push/service-account.json}"
APP_DIR="apps/alert-push"
KUSTOMIZATION_FILE="${APP_DIR}/kustomization.yaml"
OUTPUT_FILE="${APP_DIR}/sealed_secret.yaml"
CONTROLLER_NAME="${SEALED_SECRETS_CONTROLLER_NAME:-sealed-secrets-controller}"
CONTROLLER_NAMESPACE="${SEALED_SECRETS_CONTROLLER_NAMESPACE:-kube-system}"

for cmd in kubectl kubeseal openssl; do
    if ! command -v "$cmd" &> /dev/null; then
        echo "Error: $cmd is not installed."
        exit 1
    fi
done

if [[ ! -r "$SA_FILE" ]]; then
    echo "Error: Brak pliku klucza: $SA_FILE"
    exit 1
fi

if [[ -e "$OUTPUT_FILE" && "${FORCE:-}" != "1" ]]; then
    echo "Error: $OUTPUT_FILE już istnieje. FORCE=1 nadpisze go (telefon do ponownego sparowania)."
    exit 1
fi

TMP_OUTPUT="$(mktemp)"
trap 'rm -f "$TMP_OUTPUT"' EXIT

# Sekret idzie przez deskryptor pliku, więc nie widać go na liście procesów.
kubectl create secret generic alert-push \
    --namespace alert-push \
    --from-file=PAIRING_SECRET=<(openssl rand 32 | openssl base64 -A | tr '+/' '-_' | tr -d '=') \
    --from-file=service-account.json="$SA_FILE" \
    --dry-run=client \
    -o json \
    | kubeseal \
        --format yaml \
        --controller-name "$CONTROLLER_NAME" \
        --controller-namespace "$CONTROLLER_NAMESPACE" \
    > "$TMP_OUTPUT"

mv "$TMP_OUTPUT" "$OUTPUT_FILE"
chmod 644 "$OUTPUT_FILE"

if ! grep -q "sealed_secret.yaml" "$KUSTOMIZATION_FILE"; then
    echo "  - sealed_secret.yaml" >> "$KUSTOMIZATION_FILE"
fi

echo "✓ SealedSecret: ${OUTPUT_FILE}"
