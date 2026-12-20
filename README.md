# countersign

Tu agente pide un secreto o una aprobación desde el PC; tú respondes en el celular con tu huella. El valor viaja
cifrado de extremo a extremo y llega solo al comando que lo necesita.

```sh
csign pedir --motivo "publicar el paquete" --env NPM_TOKEN -- npm publish

# varios datos a la vez, reutilizando credenciales guardadas en el celular
csign pedir --motivo "subir respaldo" --env AWS_KEY=@aws-id --env AWS_SECRET=@aws-clave -- ./respaldo.sh

# solo aprobar o rechazar
csign aprobar --motivo "¿Borro la rama vieja?"
```

Funciona con cualquier herramienta que ejecute comandos. La [skill](skills/countersign/SKILL.md) enseña a usarlo a
Claude Code, OpenCode, Antigravity y Codex; `scripts/instalar-skill.sh` la instala para todas cuando `csign` ya está
emparejado.

En construcción. Ver [plan](docs/PLAN.md), [protocolo](docs/PROTOCOLO.md) y [amenazas](docs/AMENAZAS.md).
