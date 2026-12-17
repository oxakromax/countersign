#!/usr/bin/env bash
# Instala la skill para Claude Code, OpenCode, Antigravity y Codex.
# ~/.agents/skills es la carpeta común; Claude Code la lee por un enlace.
set -euo pipefail

origen="$(cd "$(dirname "${BASH_SOURCE[0]}")/../skills/vistobueno" && pwd)"
comun="$HOME/.agents/skills/vistobueno"
claude="$HOME/.claude/skills/vistobueno"

if ! command -v vb >/dev/null; then
  echo "Falta instalar vb: sin él, la skill haría fallar a los agentes." >&2
  exit 1
fi
if ! vb estado >/dev/null 2>&1; then
  echo "vb no está listo. Ejecuta 'vb estado' para ver el motivo." >&2
  exit 1
fi
if [ -e "$claude" ] && [ ! -L "$claude" ]; then
  echo "Ya existe $claude y no es un enlace; no lo toco." >&2
  exit 1
fi

mkdir -p "$comun" "$(dirname "$claude")"
install -m 0644 "$origen/SKILL.md" "$comun/SKILL.md"
ln -sfn ../../.agents/skills/vistobueno "$claude"
echo "Skill instalada en $comun, con enlace en $claude"
