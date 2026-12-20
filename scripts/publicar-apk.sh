#!/usr/bin/env bash
# Publica el APK firmado en https://countersign.slimes.dev (bucket R2 del Worker).
#
#   scripts/publicar-apk.sh [ruta.apk]
#
# Sin ruta usa el APK arm64 de `scripts/llave-firma.sh compilar`. No publica nada que
# no esté firmado con la llave de Countersign. Primero sube el APK y al final
# `publicado.json`, que es lo que lo deja vigente.
set -euo pipefail

PAQUETE="dev.slimes.countersign"
# Certificado de la llave guardada en Bitwarden (es público: va dentro de cada APK).
CERT="6c61feb975e3610375847386bf5224e579db3d1b23643ef9bec4ac109919af5b"
BUCKET="countersign-downloads"
SITIO="https://countersign.slimes.dev"

raiz="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
apk="$(realpath "${1:-$raiz/app/build/app/outputs/flutter-apk/app-arm64-v8a-release.apk}")"
[ -f "$apk" ] || { echo "No existe $apk. Compila antes con scripts/llave-firma.sh compilar." >&2; exit 1; }

sdk="${ANDROID_HOME:-$HOME/Android/Sdk}"
herramientas="$(find "$sdk/build-tools" -mindepth 1 -maxdepth 1 -type d | sort -V | tail -1)"
[ -x "$herramientas/aapt2" ] || { echo "Faltan las build-tools de Android en $sdk." >&2; exit 1; }

certs="$("$herramientas/apksigner" verify --print-certs "$apk" 2>/dev/null |
  sed -n 's/^.*certificate SHA-256 digest: //p' | sort -u)"
[ "$certs" = "$CERT" ] || { echo "El APK no está firmado con la llave de Countersign; no lo publico." >&2; exit 1; }

datos="$("$herramientas/aapt2" dump badging "$apk")"
campo() { sed -n "s/^package:.* $1='\([^']*\)'.*/\1/p" <<<"$datos"; }
[ "$(sed -n "s/^package: name='\([^']*\)'.*/\1/p" <<<"$datos")" = "$PAQUETE" ] ||
  { echo "El APK no es $PAQUETE." >&2; exit 1; }
grep -q "^application-debuggable" <<<"$datos" && { echo "El APK es de depuración; no lo publico." >&2; exit 1; }
grep -q "^native-code: 'arm64-v8a'$" <<<"$datos" || { echo "El APK no es solo arm64-v8a." >&2; exit 1; }

version="$(campo versionName)"
codigo="$(campo versionCode)"
sha="$(sha256sum "$apk" | cut -d' ' -f1)"
# Van en el nombre del archivo y en la página: solo el formato esperado.
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$codigo" =~ ^[0-9]+$ ]] ||
  { echo "Versión inesperada: $version ($codigo)." >&2; exit 1; }
tamano="$(stat -c %s "$apk")"
clave="countersign-$version-$codigo-${sha:0:8}.apk"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
python3 -I -c 'import json,sys
k,v,c,n,s,cert=sys.argv[1:]
print(json.dumps(dict(key=k,version=v,versionCode=int(c),size=int(n),sha256=s,certSha256=cert)))' \
  "$clave" "$version" "$codigo" "$tamano" "$sha" "$CERT" > "$tmp/publicado.json"

cd "$raiz/worker"
export WRANGLER_HIDE_BANNER=true

# Android no instala una versión menor sobre una mayor, y publicar una vieja por
# error dejaría a la gente sin los arreglos.
if npx wrangler r2 object get "$BUCKET/publicado.json" --remote --file "$tmp/vigente.json" >"$tmp/log" 2>&1; then
  vigente="$(python3 -I -c 'import json,sys;print(int(json.load(open(sys.argv[1]))["versionCode"]))' "$tmp/vigente.json")"
  [ "$codigo" -ge "$vigente" ] || { echo "Ya está publicado el código $vigente; no publico el $codigo." >&2; exit 1; }
elif ! grep -qi "does not exist\|not found\|no such key" "$tmp/log"; then
  echo "No se pudo leer la versión publicada:" >&2; cat "$tmp/log" >&2; exit 1
fi

npx wrangler r2 object put "$BUCKET/$clave" --remote --file "$apk" \
  --content-type application/vnd.android.package-archive
npx wrangler r2 object get "$BUCKET/$clave" --remote --file "$tmp/subido.apk" >/dev/null
cmp -s "$apk" "$tmp/subido.apk" || { echo "El APK subido no quedó igual; no lo dejo vigente." >&2; exit 1; }
npx wrangler r2 object put "$BUCKET/publicado.json" --remote --file "$tmp/publicado.json" \
  --content-type application/json

bajado="$(curl -fsS "$SITIO/countersign.apk" | sha256sum | cut -d' ' -f1)"
[ "$bajado" = "$sha" ] || { echo "Lo que entrega $SITIO no coincide con el APK subido." >&2; exit 1; }
echo "Publicada la versión $version ($codigo) en $SITIO"
