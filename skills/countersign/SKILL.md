---
name: countersign
description: Pide al usuario contraseñas, tokens, datos o aprobaciones en su celular con el comando `csign`, sin que el secreto pase por el chat. Úsala cuando un comando necesite una credencial que no tienes, o cuando necesites un sí o un dato del usuario y puede que no esté frente al PC. No la uses para permisos de la propia herramienta, para sudo, ni para secretos que el proyecto ya obtiene por su cuenta.
---

# countersign

`csign` envía una solicitud al celular del usuario. Él la aprueba con su huella y el valor llega solo al comando
que indicaste. Tú nunca ves el secreto.

## Qué comando usar

| Necesitas | Comando |
|---|---|
| Una o varias credenciales para un comando | `csign pedir` |
| Un sí o un no | `csign aprobar` |
| Datos que no son secretos | `csign preguntar` (devuelve JSON) |

```sh
csign pedir --motivo "publicar la versión 1.4 en npm" --env NPM_TOKEN -- npm publish

# varios datos; @nombre propone una credencial guardada en el celular
csign pedir --motivo "subir el respaldo" \
  --env AWS_ACCESS_KEY_ID=@aws-id --env AWS_SECRET_ACCESS_KEY=@aws-clave \
  --etiqueta AWS_ACCESS_KEY_ID="ID de la llave de AWS" -- ./respaldo.sh

# el comando lee el secreto por la entrada estándar
csign pedir --motivo "entrar al registro de imágenes" --stdin=@ghcr -- docker login ghcr.io -u USUARIO --password-stdin

csign aprobar --motivo "borrar la rama vieja del servidor" -- git push origin --delete rama-vieja
csign preguntar --motivo "datos del despliegue" --texto REGION --texto DOMINIO
```

`csign --help` muestra todas las opciones.

## Reglas

1. Nunca pidas un secreto por el chat ni lo escribas en un comando o un archivo. `csign` no acepta valores literales.
2. Pide solo lo que ese comando necesita, todo en una sola solicitud.
3. En `--motivo` di qué vas a hacer y para qué, en una frase que se entienda sin ver el chat.
4. Pon el comando real después de `--`. El usuario lo lee completo antes de aprobar: evita scripts largos en
   `sh -c` y no pidas aprobar una cosa para hacer otra.
5. No intentes mostrar, guardar, codificar ni transformar el secreto. `csign` oculta su valor exacto en la salida,
   pero no puede reconocer una versión transformada.
6. Con `@nombre`, usa el que el usuario te dio o el que ya se usó. Si la credencial es nueva, propón uno corto y
   claro (minúsculas, números, `.`, `_` o `-`): el usuario decide si la guarda.
7. Una aprobación vale para ese comando y esa vez.

## Espera lo suficiente

`csign` espera la respuesta hasta que vence la solicitud: 5 minutos por omisión; `--vence` acepta de `30s` a `15m`.
Si tu herramienta corta antes el comando, la solicitud se cancela. Dale el tiempo de `--vence` más lo que tarde
el comando, o ejecútalo en segundo plano y espera a que termine:

- Claude Code: `timeout: 420000` en Bash (máximo 600000) o `run_in_background`.
- OpenCode: `timeout: 420000` en shell (corta a los 2 minutos por omisión) o `background`.
- Otras herramientas, como Antigravity o Codex: usa el tiempo de espera o el modo en segundo plano que ofrezcan.

Antes de llamar a `csign`, avisa al usuario en una línea que le llegará una solicitud al celular.

## Códigos de salida

| Código | Qué pasó | Qué hacer |
|---|---|---|
| 120 | El usuario la rechazó | Detente y pregunta. No repitas la solicitud ni busques otra vía |
| 121 | Venció sin respuesta | Avisa. Repite solo si el usuario te lo pide |
| 122 | Sin emparejar o llavero bloqueado | Pide al usuario desbloquear el llavero o ejecutar `csign emparejar` |
| 123 | La respuesta no se pudo verificar | Detente y avisa: puede ser un problema de seguridad |
| 124 | Falló la red o el servidor | Reintenta una vez; si sigue, avisa |
| 2 | Opciones incorrectas | Corrige el comando |

Cualquier otro código es el del comando que ejecutaste. No ejecutes `csign emparejar` ni `csign desemparejar` por tu
cuenta: los hace el usuario.
