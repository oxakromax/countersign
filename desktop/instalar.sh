#!/usr/bin/env bash
# Compila Countersign para escritorio (Linux) y lo instala en el usuario.
# No se ejecuta solo: revísalo y ejecútalo cuando quieras instalar o actualizar.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
FLUTTER="${FLUTTER:-$HOME/development/flutter/bin/flutter}"
DEST="$HOME/.local/share/countersign/escritorio"
BUNDLE="$SCRIPT_DIR/build/linux/x64/release/bundle"

if [[ ! -x "$FLUTTER" ]]; then
  echo "No se encontró Flutter en: $FLUTTER" >&2
  echo "Define FLUTTER=/ruta/a/flutter/bin/flutter y vuelve a intentarlo." >&2
  exit 1
fi

echo "Compilando en release…"
(cd "$SCRIPT_DIR" && "$FLUTTER" build linux --release)

if [[ ! -x "$BUNDLE/countersign_desktop" ]]; then
  echo "La compilación no generó $BUNDLE/countersign_desktop" >&2
  exit 1
fi

echo "Copiando el paquete a $DEST…"
rm -rf "$DEST"
mkdir -p "$DEST"
cp -a "$BUNDLE/." "$DEST/"

echo "Instalando entradas de menú y arranque automático…"
mkdir -p "$HOME/.local/share/applications" "$HOME/.config/autostart"
# Los .desktop del repo son plantillas con @HOME@: los archivos instalados
# llevan la ruta absoluta real del usuario (KDE/XDG no expande %h).
sed "s|@HOME@|$HOME|g" "$SCRIPT_DIR/linux/packaging/dev.slimes.countersign.desktop" \
  > "$HOME/.local/share/applications/dev.slimes.countersign.desktop"
sed "s|@HOME@|$HOME|g" "$SCRIPT_DIR/linux/packaging/dev.slimes.countersign-autostart.desktop" \
  > "$HOME/.config/autostart/dev.slimes.countersign-autostart.desktop"
chmod 0644 "$HOME/.local/share/applications/dev.slimes.countersign.desktop" \
  "$HOME/.config/autostart/dev.slimes.countersign-autostart.desktop"

if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database "$HOME/.local/share/applications" >/dev/null 2>&1 || true
fi

echo "Listo. Abre «Countersign» desde el menú o inicia sesión de nuevo."
