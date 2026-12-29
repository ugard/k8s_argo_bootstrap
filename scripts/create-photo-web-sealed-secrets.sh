#!/bin/bash
# Zakłada bazę i użytkownika photoweb we współdzielonym postgresie, wczytuje do pustej bazy katalog z tripsort-lib
# i generuje sekrety photo-web (ns photo-web) i photo-helper (ns syncthing): wspólny token helperów, klucze S3 garage, klucz API Immicha.
# Domyślnie bierze klucze z tego komputera: remote "garage" z rclone.conf i ~/.config/tripsort/immich.env.
# Ponowne uruchomienie nadaje nowe hasło do bazy: potem trzeba wdrożyć nowy sekret.
# Zapisuje tylko zaszyfrowane pliki i token dla lokalnego helpera; wartości nie wypisuje.

set -euo pipefail
cd "$(dirname "$0")/.."

CONTROLLER_NAME="${SEALED_SECRETS_CONTROLLER_NAME:-sealed-secrets-controller}"
CONTROLLER_NAMESPACE="${SEALED_SECRETS_CONTROLLER_NAMESPACE:-kube-system}"
TOKEN_FILE="${TOKEN_FILE:-$HOME/.config/photo-helper/token}"
PHOTO_WEB_REPO="${PHOTO_WEB_REPO:-$HOME/work/photo-web}"
DB=photoweb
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

# --- baza (hasło idzie przez stdin psql, nie w argumentach)
PGPASS="$(openssl rand -hex 24)"
psql_postgres() {
    kubectl exec -i -n postgres postgres-0 -- psql -v ON_ERROR_STOP=1 -U postgres -qtA "$@"
}
if [[ "$(psql_postgres -c "SELECT 1 FROM pg_roles WHERE rolname = '$DB'")" == 1 ]]; then
    echo "użytkownik $DB istnieje - ustawiam nowe hasło"
    psql_postgres <<< "ALTER ROLE $DB WITH LOGIN PASSWORD '$PGPASS';"
else
    psql_postgres <<< "CREATE ROLE $DB WITH LOGIN PASSWORD '$PGPASS';"
fi
if [[ "$(psql_postgres -c "SELECT 1 FROM pg_database WHERE datname = '$DB'")" != 1 ]]; then
    # LC_COLLATE C: sortowanie po bajtach, odporne na zmianę glibc przy podbiciu obrazu postgresa
    psql_postgres -c "CREATE DATABASE $DB OWNER $DB TEMPLATE template0 LC_COLLATE 'C';"
    echo "założono bazę $DB"
fi

# --- katalog z tripsort-lib, tylko gdy baza jest jeszcze pusta
has_albums() {
    [[ -n "$(psql_postgres -d "$DB" -c "SELECT to_regclass('album')")" ]] && [[ "$(psql_postgres -d "$DB" -c "SELECT count(*) FROM album")" != 0 ]]
}
if has_albums; then
    echo "baza ma już albumy - importu nie powtarzam"
else
    PF_LOG="$(mktemp)"
    kubectl port-forward -n postgres pod/postgres-0 :5432 > "$PF_LOG" &
    PF=$!
    trap 'kill $PF 2> /dev/null || true; rm -f "$PF_LOG"' EXIT
    PORT=""
    for _ in $(seq 50); do
        PORT="$(sed -nE 's/^Forwarding from 127\.0\.0\.1:([0-9]+).*/\1/p' "$PF_LOG")"
        [[ -n "$PORT" ]] && break
        sleep 0.2
    done
    [[ -n "$PORT" ]] || { echo "Error: port-forward do postgresa nie wstał"; exit 1; }
    PHOTOWEB_DB="" PGHOST=127.0.0.1 PGPORT="$PORT" PGDATABASE="$DB" PGUSER="$DB" PGPASSWORD="$PGPASS" \
        "$PHOTO_WEB_REPO/.venv/bin/photo-web" import-tripsort
fi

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
    "PGPASSWORD=$PGPASS" "PHOTOWEB_TOKEN=$TOKEN" "IMMICH_API_KEY=$IMMICH_KEY" \
    "RCLONE_CONFIG_GARAGE_ACCESS_KEY_ID=$ACCESS_KEY" "RCLONE_CONFIG_GARAGE_SECRET_ACCESS_KEY=$SECRET_KEY"
seal syncthing photo-helper apps/syncthing/sealed_secret_photo_helper.yaml \
    "PHOTOWEB_TOKEN=$TOKEN" \
    "RCLONE_CONFIG_GARAGE_ACCESS_KEY_ID=$ACCESS_KEY" "RCLONE_CONFIG_GARAGE_SECRET_ACCESS_KEY=$SECRET_KEY"

sed -i 's/^  # - sealed_secret.yaml$/  - sealed_secret.yaml/' apps/photo-web/kustomization.yaml
echo "Dalej: git add apps/photo-web apps/syncthing/sealed_secret_photo_helper.yaml, commit, push, sync w Argo"
