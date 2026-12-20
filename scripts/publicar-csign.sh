#!/usr/bin/env bash
# Compila `csign` para Linux y Windows y lo publica en https://countersign.slimes.dev.
#
#   scripts/publicar-csign.sh 1.2.0
#
# Solo publica lo que está en un commit y pasa las pruebas. Primero sube los binarios
# y al final `csign.json`, que es lo que los deja vigentes.
set -euo pipefail

BUCKET="countersign-downloads"
SITIO="https://countersign.slimes.dev"
DESTINOS=(linux-amd64 linux-arm64 windows-amd64 windows-arm64)

version="${1:-}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Uso: $0 1.2.0" >&2; exit 2; }
raiz="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[ -z "$(git -C "$raiz" status --porcelain -- cli)" ] ||
  { echo "Hay cambios sin commit en cli/; no publico algo que no quede en el historial." >&2; exit 1; }

tmp="$(mktemp -d -p "${XDG_CACHE_HOME:-$HOME/.cache}")"
trap 'rm -rf "$tmp"' EXIT

cd "$raiz/cli"
go vet ./...
GOOS=windows go vet ./...
go test ./... >"$tmp/pruebas" 2>&1 || { cat "$tmp/pruebas" >&2; exit 1; }
for destino in "${DESTINOS[@]}"; do
  echo "Compilando $destino"
  # -buildvcs=false y -trimpath: el mismo código da el mismo binario.
  CGO_ENABLED=0 GOOS="${destino%-*}" GOARCH="${destino#*-}" go build -trimpath -buildvcs=false \
    -ldflags="-s -w -X github.com/oxakromax/countersign/cli/internal/cli.Version=$version" \
    -o "$tmp/$destino" ./cmd/csign
done
[ "$(go version -m "$tmp/linux-amd64" | grep -c 'GOARCH=amd64')" = 1 ]
[ "$("$tmp/linux-$(go env GOARCH)" version)" = "csign $version" ] || { echo "La versión no quedó en el binario." >&2; exit 1; }

python3 -I - "$version" "$tmp" "${DESTINOS[@]}" <<'PY'
import hashlib, json, pathlib, sys
version, tmp, targets = sys.argv[1], pathlib.Path(sys.argv[2]), sys.argv[3:]
files = {}
for t in targets:
    data = (tmp / t).read_bytes()
    sha = hashlib.sha256(data).hexdigest()
    files[t] = dict(key=f"csign-{version}-{t}-{sha[:8]}", size=len(data), sha256=sha)
(tmp / "csign.json").write_text(json.dumps(dict(version=version, files=files)))
PY
campo() { python3 -I -c 'import json,sys;print(json.load(open(sys.argv[1]))["files"][sys.argv[2]][sys.argv[3]])' "$tmp/csign.json" "$1" "$2"; }

cd "$raiz/worker"
export WRANGLER_HIDE_BANNER=true
if npx wrangler r2 object get "$BUCKET/csign.json" --remote --file "$tmp/vigente.json" >"$tmp/log" 2>&1; then
  vigente="$(python3 -I -c 'import json,sys;print(json.load(open(sys.argv[1]))["version"])' "$tmp/vigente.json")"
  [ "$(printf '%s\n%s\n' "$vigente" "$version" | sort -V | tail -1)" = "$version" ] ||
    { echo "Ya está publicada la $vigente; no publico la $version." >&2; exit 1; }
  [ "$vigente" != "$version" ] || cmp -s "$tmp/vigente.json" "$tmp/csign.json" ||
    { echo "La $version ya está publicada con otro contenido; sube el número de versión." >&2; exit 1; }
elif ! grep -qi "does not exist\|not found\|no such key" "$tmp/log"; then
  echo "No se pudo leer la versión publicada:" >&2; cat "$tmp/log" >&2; exit 1
fi

for destino in "${DESTINOS[@]}"; do
  clave="$(campo "$destino" key)"
  npx wrangler r2 object put "$BUCKET/$clave" --remote --file "$tmp/$destino" --content-type application/octet-stream
  npx wrangler r2 object get "$BUCKET/$clave" --remote --file "$tmp/subido" >/dev/null
  cmp -s "$tmp/$destino" "$tmp/subido" || { echo "$destino no quedó igual al subirlo; no lo dejo vigente." >&2; exit 1; }
done
npx wrangler r2 object put "$BUCKET/csign.json" --remote --file "$tmp/csign.json" --content-type application/json

for destino in "${DESTINOS[@]}"; do
  nombre="csign-$destino"; [[ "$destino" == windows-* ]] && nombre+=".exe"
  [ "$(curl -fsS "$SITIO/$nombre" | sha256sum | cut -d' ' -f1)" = "$(campo "$destino" sha256)" ] ||
    { echo "Lo que entrega $SITIO/$nombre no coincide con lo subido." >&2; exit 1; }
done
echo "Publicado csign $version en $SITIO"
