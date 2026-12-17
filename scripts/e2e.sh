#!/usr/bin/env bash
# Prueba conjunta: CLI real + Worker real en local + celular simulado. Solo usa valores falsos.
set -euo pipefail
raiz=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
puerto=${VB_E2E_PORT:-8799}
token="token-falso-$RANDOM$RANDOM"
pid=
fin() {
  [ -z "$pid" ] || kill -- "-$pid" 2>/dev/null || true
  rm -rf "$tmp"
}
trap fin EXIT

cd "$raiz/worker"
[ -d node_modules ] || npm ci --silent
setsid npx wrangler dev --port "$puerto" --persist-to "$tmp/estado" --var "ENROLL_TOKEN:$token" \
  --show-interactive-dev-session=false >"$tmp/worker.log" 2>&1 &
pid=$!
for _ in $(seq 60); do
  curl -s -o /dev/null "http://127.0.0.1:$puerto/" && break
  kill -0 "$pid" 2>/dev/null || { cat "$tmp/worker.log"; exit 1; }
  sleep 0.5
done

cd "$raiz/cli"
VB_E2E_URL="http://127.0.0.1:$puerto" VB_E2E_ENROLL="$token" go test -race -tags e2e -count=1 -run '^TestE2E$' -v ./internal/cli

if grep -rqaE 'secreto-falso-e2e|sa-east-1|prueba ñ' "$tmp"; then
  echo "El Worker guardó o registró datos en claro" >&2
  exit 1
fi
echo "Sin datos en claro en el almacenamiento ni en los registros del Worker."
