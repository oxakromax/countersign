# `vb` — CLI de vistobueno

Cliente de línea de comandos en Go para pedir secretos, textos y aprobaciones
desde el PC, responderlos en el celular y ejecutar el comando solo si se aprueban.

## Compilar y probar

```sh
cd cli
gofmt -l .
go vet ./...
go test -race ./...
CGO_ENABLED=0 go build -o vb ./cmd/vb
./vb --help
GOOS=darwin GOARCH=arm64 CGO_ENABLED=0 go build -o /tmp/vb-mac ./cmd/vb
```

## Uso

```sh
# Emparejar: lee VB_ENROLL_TOKEN o pide el token de forma oculta en la terminal.
VB_ENROLL_TOKEN=... vb emparejar --url https://worker.example

# Pedir un secreto y entregarlo por variable de entorno al comando aprobado.
vb pedir --motivo "publicar el paquete" --env NPM_TOKEN -- npm publish

# Varios campos en orden: secretos, texto visible y secreto por stdin.
vb pedir --motivo "configurar despliegue" \
  --env TOKEN=@token-npm --texto REGION --stdin=@clave \
  --etiqueta TOKEN="Token de npm" --etiqueta REGION="Región" \
  -- ./configurar.sh

# Pedir una aprobación sin campos, con o sin comando.
vb aprobar --motivo "desplegar a producción" -- ./desplegar.sh
vb aprobar --motivo "confirmar operación"

# Preguntar solo textos: imprime un objeto JSON por stdout.
vb preguntar --motivo "datos de contacto" --texto NOMBRE --texto EMAIL=@email --vence 5m

# Ver estado y borrar el emparejamiento (Worker y local).
vb estado
vb desemparejar
```

### Campos de `pedir`

- `--env NOMBRE[=@credencial]` crea un campo `secret` que se entrega al comando
  como variable de entorno `NOMBRE`.
- `--texto NOMBRE[=@credencial]` crea un campo `text` visible que también se
  entrega como variable de entorno `NOMBRE`.
- `--stdin[=@credencial]` crea como máximo un campo `secret` llamado `STDIN` y
  lo entrega por la entrada estándar del comando, no por entorno.
- `--etiqueta NOMBRE=descripción` asigna una etiqueta de hasta 80 caracteres al
  campo indicado.
- `@credencial` llena el campo `saved` de la solicitud. No se admiten valores
  literales (`--env X=abc` es error de uso y el mensaje no repite el valor).
- Se requieren de 1 a 8 campos y nombres únicos.

`emparejar` exige una terminal interactiva real para confirmar el código de 6
dígitos que debe coincidir con el del celular. Consulta el emparejamiento cada
2 s y respeta `Retry-After` si el Worker responde `429`, sin abandonar mientras
no venza. Si ya hay un emparejamiento, sale con `2` e indica usar
`vb desemparejar`. Si se rechaza, falla o se interrumpe, borra el buzón en el
Worker.

`--vence` acepta entre `30s` y `15m` (por omisión `5m`). El comando se ejecuta
directo, sin shell, y su ruta se resuelve antes de molestar a la persona.

`aprobar` no acepta campos. Si se indica comando, lo ejecuta al aprobar; sin
comando, sale con `0` si se aprueba y con `120` si se rechaza.

`preguntar` no ejecuta comandos, solo acepta campos `text` y, al aprobarse,
imprime por stdout un objeto JSON `{"NOMBRE":"valor"}` solo con esos campos.
Rechaza campos secretos (`--env` o `--stdin`) bajo cualquier forma. Acepta
`--vence` entre `30s` y `15m` (por omisión `5m`).

Sin `--stdin`, el comando hijo recibe `/dev/null` como entrada estándar (no se le
pasa la entrada de `vb`, porque lo que entra por stdin no se ve en el celular).
Si la entrada de `vb` es una tubería o un archivo, se avisa por stderr.

## Secretos y salida

- No existe ninguna opción para imprimir o guardar el secreto.
- Se rechazan nombres inválidos o peligrosos (`PATH`, `LD_*`, `DYLD_*`,
  `BASH_ENV`, `ENV`, `IFS`, `NODE_OPTIONS`, `PYTHON*`, `GIT_SSH*` y similares)
  tanto para `--env` como para `--texto`. Se permiten expresamente
  `NODE_AUTH_TOKEN` y `YARN_NPM_AUTH_TOKEN`. Un secreto con byte NUL no se puede
  entregar por entorno.
- La salida del comando se filtra en stdout y stderr: todos los valores de los
  campos `secret` se reemplazan a la vez por `[oculto]`, también si uno contiene
  a otro (se aplica primero el patrón más largo) o si quedan partidos entre
  lecturas. En secretos multilínea también se oculta cada línea de 8 o más
  caracteres. Los campos `text` no se ocultan. Los secretos de menos de 4
  caracteres no se ocultan y se avisa por stderr.
- SIGINT, SIGTERM y SIGHUP se propagan al hijo; si se interrumpe la espera
  (incluido SIGHUP, código `129`), se cancela la solicitud en el Worker. En una
  terminal, Ctrl+C no se reenvía dos veces al hijo; el comando conserva el
  grupo y la terminal de control para que `/dev/tty` funcione.
- El proceso desactiva volcados de memoria (`RLIMIT_CORE 0` y
  `PR_SET_DUMPABLE 0`).

## Almacenamiento y red

- Claves y tokens viven en el Secret Service del sistema mediante
  `github.com/zalando/go-keyring`. Si el llavero no está disponible, la CLI
  falla cerrado y nunca escribe claves en disco.
- Lo no secreto se guarda en `~/.config/vistobueno/config.json` con permisos
  `0600`.
- El cliente HTTP exige `https` salvo en `localhost`/loopback, no sigue
  redirecciones, limita tiempos y tamaño de respuesta (64 KiB), espera con
  `wait=25` y solo reintenta con espera creciente las operaciones GET seguras de
  repetir. Durante la espera de la respuesta, los fallos transitorios de red,
  tiempos agotados y `429`/`5xx` se reintentan con espera creciente (máximo
  10 s) hasta que venza la solicitud; `401`, `404`, `410` y las respuestas no
  verificables terminan de inmediato. Un `429` con `Retry-After` respeta esa
  espera tanto al emparejar como al esperar la respuesta.

## Códigos de salida

| Código | Significado |
|---|---|
| `0` | Éxito (o código del comando ejecutado si es `0`) |
| `2` | Uso incorrecto (opciones, entorno peligroso, comando inexistente, sin terminal para confirmar) |
| `120` | Solicitud rechazada por el celular (o emparejamiento rechazado) |
| `121` | Solicitud o emparejamiento vencido |
| `122` | Sin emparejar o llavero no disponible |
| `123` | Fallo de verificación (MAC, firma, respuesta alterada/repetida, cantidad de valores incorrecta, identidad o secreto con NUL para `--env`) |
| `124` | Fallo de red o del servidor |
| otro | Si el comando llega a ejecutarse, se devuelve su código tal cual; si muere por señal, `128+N` |
