#!/usr/bin/env bash
# Instala la skill para Claude Code, OpenCode, Antigravity y Codex.
# ~/.agents/skills es la carpeta común; Claude Code la lee por un enlace.
set -euo pipefail

origen="$(cd "$(dirname "${BASH_SOURCE[0]}")/../skills/countersign" && pwd)"
comun="$HOME/.agents/skills/countersign"
claude="$HOME/.claude/skills/countersign"

if ! command -v csign >/dev/null; then
  echo "Falta instalar csign: sin él, la skill haría fallar a los agentes." >&2
  exit 1
fi
if ! csign estado >/dev/null 2>&1; then
  echo "csign no está listo. Ejecuta 'csign estado' para ver el motivo." >&2
  exit 1
fi
if [ -e "$claude" ] && [ ! -L "$claude" ]; then
  echo "Ya existe $claude y no es un enlace; no lo toco." >&2
  exit 1
fi

mkdir -p "$comun" "$(dirname "$claude")"
install -m 0644 "$origen/SKILL.md" "$comun/SKILL.md"
ln -sfn ../../.agents/skills/countersign "$claude"
echo "Skill instalada en $comun, con enlace en $claude"
