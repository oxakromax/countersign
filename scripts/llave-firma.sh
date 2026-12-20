#!/usr/bin/env bash
# Llave de firma de la app Android guardada solo en Bitwarden.
#
#   scripts/llave-firma.sh crear      crea la llave y la guarda en Bitwarden (una sola vez)
#   scripts/llave-firma.sh compilar   compila el APK release firmado con esa llave
#
# La llave solo se escribe en /run/user (memoria). Gradle lee la contraseña de
# android/key.properties, que sí está en el disco mientras compila (modo 600). Los
# dos se borran al terminar.
set -euo pipefail

ITEM="Visto Bueno - llave de firma Android"
ADJUNTO="vistobueno-release.p12"
ALIAS="vistobueno"
raiz="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
props="$raiz/app/android/key.properties"
flutter_bin="${FLUTTER_BIN:-$HOME/development/flutter/bin/flutter}"
fcm_env="${CSIGN_FCM_ENV:-$HOME/.config/countersign/fcm-app.env}"

uso() { sed -n 2,8p "$0" | sed 's/^# \{0,1\}//'; exit 2; }

json() { python3 -I -c "$1" "${@:2}"; }

desbloquear() {
  command -v bw >/dev/null || { echo "Falta la CLI de Bitwarden (bw)." >&2; exit 1; }
  local estado
  estado="$(bw status | json 'import json,sys;print(json.load(sys.stdin)["status"])')"
  case "$estado" in
    unlocked) ;;
    locked)
      echo "Desbloquea Bitwarden (la contraseña va directo a bw):" >&2
      BW_SESSION="$(bw unlock --raw)"; export BW_SESSION ;;
    *) echo "Bitwarden no tiene sesión iniciada: ejecuta 'bw login' primero." >&2; exit 1 ;;
  esac
  bw sync >/dev/null
}

temporal() {
  tmp="$(mktemp -d "/run/user/$(id -u)/csign-firma.XXXXXX")"
  chmod 700 "$tmp"
  trap limpiar EXIT INT TERM
}

limpiar() {
  [ -n "${tmp:-}" ] && [ -d "$tmp" ] && { find "$tmp" -type f -exec shred -u {} + 2>/dev/null; rm -rf "$tmp"; }
  [ "${quitar_props:-0}" = 1 ] && [ -f "$props" ] && shred -u "$props"
  return 0
}

buscar_item() {
  bw list items --search "$ITEM" |
    json 'import json,sys
ids=[i["id"] for i in json.load(sys.stdin) if i["name"]==sys.argv[1]]
if len(ids)>1: sys.exit("Hay más de un ítem con ese nombre en Bitwarden.")
print(ids[0] if ids else "")' "$ITEM"
}

crear() {
  desbloquear
  if [ -n "$(buscar_item)" ]; then
    echo "Ya existe \"$ITEM\" en Bitwarden; no creo otra llave." >&2
    exit 1
  fi
  temporal
  CSIGN_PASS="$(openssl rand -base64 36 | tr -d '\n/+=')"; export CSIGN_PASS
  keytool -genkeypair -storetype PKCS12 -keystore "$tmp/$ADJUNTO" -alias "$ALIAS" \
    -keyalg RSA -keysize 4096 -validity 10000 -dname "CN=Countersign" \
    -storepass:env CSIGN_PASS -keypass:env CSIGN_PASS 2>/dev/null

  local id
  id="$(json 'import json,os,sys
t=dict(organizationId=None, collectionIds=None, folderId=None, favorite=False, reprompt=0)
t.update(type=2, name=sys.argv[1], secureNote={"type":0},
  notes="Llave de firma del APK de Countersign (dev.slimes.countersign). Si se pierde, la app instalada no se puede actualizar: hay que desinstalarla. Úsala con scripts/llave-firma.sh compilar.",
  fields=[{"name":"storePassword","value":os.environ["CSIGN_PASS"],"type":1},
          {"name":"keyAlias","value":sys.argv[2],"type":0}])
print(json.dumps(t))' "$ITEM" "$ALIAS" | bw encode | bw create item |
    json 'import json,sys;print(json.load(sys.stdin)["id"])')"
  bw create attachment --file "$tmp/$ADJUNTO" --itemid "$id" >/dev/null

  # Comprueba que lo guardado se puede recuperar tal cual y que la contraseña abre la llave.
  bw get attachment "$ADJUNTO" --itemid "$id" --output "$tmp/copia.p12" >/dev/null
  cmp -s "$tmp/$ADJUNTO" "$tmp/copia.p12" || { echo "La copia en Bitwarden no coincide." >&2; exit 1; }
  CSIGN_PASS="$(bw get item "$id" | json 'import json,sys
print([f["value"] for f in json.load(sys.stdin)["fields"] if f["name"]=="storePassword"][0])')"
  echo "Llave guardada en Bitwarden: \"$ITEM\"."
  echo "Huella SHA-256 del certificado:"
  keytool -list -v -keystore "$tmp/copia.p12" -storepass:env CSIGN_PASS | grep -m1 "SHA256"
  unset CSIGN_PASS
}

compilar() {
  [ -e "$props" ] && { echo "Ya existe $props; quítalo antes de compilar." >&2; exit 1; }
  [ -f "$fcm_env" ] || { echo "Falta $fcm_env con la configuración de Firebase." >&2; exit 1; }
  desbloquear
  local id
  id="$(buscar_item)"
  [ -n "$id" ] || { echo "No encuentro \"$ITEM\" en Bitwarden. Ejecuta primero: $0 crear" >&2; exit 1; }
  temporal
  bw get attachment "$ADJUNTO" --itemid "$id" --output "$tmp/$ADJUNTO" >/dev/null
  quitar_props=1
  ( umask 077
    bw get item "$id" | json 'import json,sys
f={x["name"]:x["value"] for x in json.load(sys.stdin)["fields"]}
print("storePassword="+f["storePassword"]); print("keyPassword="+f["storePassword"])
print("keyAlias="+f["keyAlias"]); print("storeFile="+sys.argv[1])' "$tmp/$ADJUNTO" > "$props" )
  ( cd "$raiz/app" && "$flutter_bin" build apk --release --split-per-abi --dart-define-from-file="$fcm_env" )
  echo "APK firmados (uno por arquitectura; los celulares actuales usan arm64-v8a):"
  ls -1 "$raiz"/app/build/app/outputs/flutter-apk/app-*-release.apk
}

case "${1:-}" in
  crear) crear ;;
  compilar) compilar ;;
  *) uso ;;
esac
