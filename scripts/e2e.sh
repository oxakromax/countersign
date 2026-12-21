#!/usr/bin/env bash
# Prueba conjunta: CLI real + Worker real en local + celular simulado. Solo usa valores falsos.
set -euo pipefail
raiz=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
puerto=${CSIGN_E2E_PORT:-8799}
pid=
fin() {
  [ -z "$pid" ] || kill -- "-$pid" 2>/dev/null || true
  rm -rf "$tmp"
}
trap fin EXIT

cd "$raiz/worker"
[ -d node_modules ] || npm ci --silent
setsid npx wrangler dev --port "$puerto" --local-upstream "127.0.0.1:$puerto" --persist-to "$tmp/estado" \
  --show-interactive-dev-session=false >"$tmp/worker.log" 2>&1 &
pid=$!
for _ in $(seq 60); do
  curl -s -o /dev/null "http://127.0.0.1:$puerto/" && break
  kill -0 "$pid" 2>/dev/null || { cat "$tmp/worker.log"; exit 1; }
  sleep 0.5
done

cd "$raiz/cli"
CSIGN_E2E_URL="http://127.0.0.1:$puerto" go test -race -tags e2e -count=1 -run '^TestE2E$' -v ./internal/cli

# La sincronización usa la app de verdad; sin Flutter (p. ej. en CI) se omite.
CSIGN_E2E_FLUTTER=${FLUTTER:-$(command -v flutter || true)} CSIGN_E2E_URL="http://127.0.0.1:$puerto" \
  go test -race -tags e2e -count=1 -run '^TestE2ESync$' -v ./internal/agent

python3 - "$tmp" <<'PY'
import base64
import os
import re
import sys

root = sys.argv[1]
needles = [
    b"secreto-falso-e2e",
    b"sa-east-1",
    "prueba ñ".encode("utf-8"),
]
b64_run = re.compile(rb"[A-Za-z0-9_-]+")


def decode_b64url(data):
    if len(data) % 4 == 1:
        return None
    try:
        return base64.urlsafe_b64decode(data + b"=" * ((-len(data)) % 4))
    except Exception:
        return None


def contains_needle(data: bytes) -> bool:
    return any(n in data for n in needles)


def scan_bytes(data: bytes) -> bool:
    if contains_needle(data):
        return True
    # Lo que guarda el Worker puede estar codificado en base64url. Se prueban
    # los tres desplazamientos posibles dentro de cada tramo base64url (y el
    # alineado), con y sin recortes de 1 a 3 caracteres en el borde.
    for match in b64_run.finditer(data):
        run = match.group(0)
        for shift in range(4):
            for trim in range(4):
                if len(run) <= shift + trim:
                    continue
                end = len(run) - trim if trim else len(run)
                decoded = decode_b64url(run[shift:end])
                if decoded is not None and contains_needle(decoded):
                    return True
    return False


# La búsqueda debe encontrar de verdad texto plano y base64url en los tres
# desplazamientos; si no, la prueba no sirve.
probe = b"secreto-falso-e2e-AAAA"
encoded = base64.urlsafe_b64encode(probe).rstrip(b"=")
for shift in range(3):
    if not scan_bytes(b"x" * shift + encoded + b"\x00"):
        print(f"Autoprueba fallida: no detectó base64url con desplazamiento {shift}", file=sys.stderr)
        sys.exit(1)
if not scan_bytes(b"prefijo " + probe + b" sufijo"):
    print("Autoprueba fallida: no detectó texto plano", file=sys.stderr)
    sys.exit(1)
if scan_bytes(b"contenido limpio sin secretos"):
    print("Autoprueba fallida: falso positivo", file=sys.stderr)
    sys.exit(1)

leaks = []
for base, _dirs, files in os.walk(root):
    for name in files:
        path = os.path.join(base, name)
        try:
            with open(path, "rb") as fh:
                raw = fh.read()
        except OSError:
            continue
        if scan_bytes(raw):
            leaks.append(path)

if leaks:
    print("El Worker guardó o registró datos en claro o en base64url:", file=sys.stderr)
    for path in leaks:
        print("  " + path, file=sys.stderr)
    sys.exit(1)
print("Sin datos en claro ni en base64url en el almacenamiento ni en los registros del Worker.")
PY
