# countersign

[English](README.md) · **Español**

Tu agente pide un secreto o una aprobación desde el PC; tú respondes en el celular con tu huella. El valor viaja
cifrado de extremo a extremo y llega solo al comando que lo necesita.

```sh
csign pedir --motivo "publicar el paquete" --env NPM_TOKEN -- npm publish

# varios datos a la vez, reutilizando credenciales guardadas en el celular
csign pedir --motivo "subir respaldo" --env AWS_KEY=@aws-id --env AWS_SECRET=@aws-clave -- ./respaldo.sh

# solo aprobar o rechazar
csign aprobar --motivo "¿Borro la rama vieja?"
```

## Empezar

1. Instala la app en el celular desde [countersign.slimes.dev](https://countersign.slimes.dev).
2. Instala `csign` en el PC. No pide permisos de administrador:

   ```sh
   curl -fsSL https://countersign.slimes.dev/install.sh | sh     # Linux
   irm https://countersign.slimes.dev/install.ps1 | iex          # Windows (PowerShell), en prueba
   ```

3. Ejecuta `csign emparejar`, o abre la app de escritorio y toca «Mostrar código QR».
4. Escanéalo con la app y escribe en el PC los 6 dígitos que muestra el celular.

Antes de instalar puedes comprobar que el APK está firmado por este proyecto. La huella SHA-256 del certificado es:

```
6c61feb975e3610375847386bf5224e579db3d1b23643ef9bec4ac109919af5b
```

No hay cuentas ni registro. También puedes usar [tu propio Worker](worker/README.md) con `csign emparejar --url`.

Funciona con cualquier herramienta que ejecute comandos. La [skill](skills/countersign/SKILL.md) le enseña a usarlo a tu
agente. Esta línea la instala en Claude Code, Codex, Cursor, Gemini CLI, Antigravity, OpenCode y otros (necesita Node.js):

```sh
npx skills add countersign.slimes.dev -g
```

## Estado

Beta. Lo uso a diario en Linux y Android. `csign` para Windows solo se ha probado con Wine y no tiene firma de editor;
no hay versión para iOS. Ver [plan](docs/PLAN.md), [protocolo](docs/PROTOCOLO.md) y [amenazas](docs/AMENAZAS.md).

Para reportar una falla de seguridad, lee [SECURITY.md](SECURITY.md). Licencia [Apache-2.0](LICENSE).
