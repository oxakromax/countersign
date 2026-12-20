# `csign` — CLI de countersign

Cliente de línea de comandos en Go para pedir secretos, textos y aprobaciones
desde el PC, responderlos en el celular y ejecutar el comando solo si se aprueban.

## Compilar y probar

```sh
cd cli
gofmt -l .
go vet ./...
go vet -tags e2e ./...
go test -race -count=1 ./...
CGO_ENABLED=0 go build -o csign ./cmd/csign
./csign --help
GOOS=darwin GOARCH=arm64 CGO_ENABLED=0 go build -o /tmp/csign-mac ./cmd/csign
```

## Uso

```sh
# Muestra el QR y pide el código del celular. Sin cuenta ni registro.
csign emparejar
# Con un Worker propio:
csign emparejar --url https://worker.example
# O para todo, también el agente y la app de escritorio: CSIGN_WORKER_URL=https://worker.example

# Pedir un secreto y entregarlo por variable de entorno al comando aprobado.
csign pedir --motivo "publicar el paquete" --env NPM_TOKEN -- npm publish

# Varios campos en orden: secretos, texto visible y secreto por stdin.
csign pedir --motivo "configurar despliegue" \
  --env TOKEN=@token-npm --texto REGION --stdin=@clave \
  --etiqueta TOKEN="Token de npm" --etiqueta REGION="Región" \
  -- ./configurar.sh

# Pedir una aprobación sin campos, con o sin comando.
csign aprobar --motivo "desplegar a producción" -- ./desplegar.sh
csign aprobar --motivo "confirmar operación"

# Preguntar solo textos: imprime un objeto JSON por stdout.
csign preguntar --motivo "datos de contacto" --texto NOMBRE --texto EMAIL=@email --vence 5m

# Ver estado y borrar el emparejamiento (Worker y local).
csign estado
csign desemparejar
# Si el Worker no responde, borrar solo lo local (el buzón remoto puede quedar vivo):
csign desemparejar --solo-local
```

### Emparejamiento

`emparejar` crea el buzón y muestra el QR (válido 5 minutos) con `S`, el
compromiso y la URL del Worker. Espera la oferta del celular, la fija con
`protocol.PCPairing.Accept` (MAC, clave P-256 y nombre validados), publica la
revelación y luego pide **escribir el código de 6 dígitos que muestra el
celular**. El PC nunca imprime su propio código, tampoco en errores. Acepta
espacios dentro del código, compara en tiempo constante y tras 3 intentos
equivocados borra el buzón y sale con `120`.

Al terminar (bien, mal o con Ctrl+C/SIGHUP) borra el QR de la pantalla y del
historial visible cuando la salida es una terminal, y borra el buzón si no se
confirmó. Si ya hay un emparejamiento, sale con `2` e indica usar
`csign desemparejar`. Consulta el emparejamiento cada 2 s y respeta `Retry-After`
si el Worker responde `429`, sin abandonar mientras no venza.

Se guarda en el llavero la raíz `Root` (no el secreto `S` del QR, que se
descarta), la semilla Ed25519 del PC y el `pcToken`. El nombre del PC se adapta
para cumplir `ValidDeviceName` (si queda vacío, `PC`). Los nombres mostrados se
validan siempre; `csign estado` no imprime nombres inválidos del Worker o config.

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

`--vence` acepta entre `30s` y `15m` (por omisión `5m`). El comando se ejecuta
directo, sin shell. El motivo, los argumentos, la carpeta y las etiquetas deben
ser UTF-8 válido; si no, se rechaza con `2` antes de crear la solicitud.

La ruta del ejecutable se resuelve a absoluta y la carpeta con
`filepath.EvalSymlinks` (sin confiar en `$PWD`) antes de pedir; se usan esas
mismas rutas para mostrar y para ejecutar. Se calcula el SHA-256 del ejecutable
al pedir y otra vez justo antes de ejecutar: si cambió o ya no se puede leer, no
se ejecuta y se sale con `123`. Si al pedir no se puede leer pero sí ejecutar,
se informa y no se pide.

`aprobar` no acepta campos. Si se indica comando, lo ejecuta al aprobar; sin
comando, sale con `0` si se aprueba y con `120` si se rechaza.

`aprobar --comprobante` no ejecuta el comando: lo muestra en el celular y, al
aprobarse, imprime `{"request":"b64(P)","response":{"body","alg","sig"}}`. Sirve
para que un programa con más privilegios (`root-lease`, como root) verifique la
firma con su propia copia de la clave pública del celular, sin confiar en el
código de salida de `csign`. No se puede aprobar desde el escritorio.

`preguntar` no ejecuta comandos, solo acepta campos `text` y, al aprobarse,
imprime por stdout un objeto JSON `{"NOMBRE":"valor"}` solo con esos campos.
Rechaza campos secretos (`--env` o `--stdin`) bajo cualquier forma. Acepta
`--vence` entre `30s` y `15m` (por omisión `5m`).

Sin `--stdin`, el comando hijo recibe `/dev/null` como entrada estándar (no se le
pasa la entrada de `csign`, porque lo que entra por stdin no se ve en el celular).
Si la entrada de `csign` es una tubería o un archivo, se avisa por stderr.

## Secretos, entorno y salida

- No existe ninguna opción para imprimir o guardar el secreto.
- Se rechazan nombres inválidos o peligrosos (`PATH`, `LD_*`, `DYLD_*`,
  `BASH_ENV`, `ENV`, `IFS`, `NODE_OPTIONS`, `PYTHON*`, `GIT_SSH*`,
  `GIT_CONFIG*`, `GIT_PROXY_COMMAND` y similares) tanto para `--env` como para
  `--texto`. Se permiten expresamente `NODE_AUTH_TOKEN` y `YARN_NPM_AUTH_TOKEN`.
  Un secreto con byte NUL no se puede entregar por entorno.
- El entorno heredado del hijo se limpia: se quitan las variables peligrosas
  (también `BASH_FUNC_*` con caracteres raros) salvo `PATH`, `NODE_ENV` y
  `PNPM_HOME`; de `PATH` se quitan las entradas vacías o relativas. Se avisa
  por stderr solo con los nombres de lo quitado.
- La salida del comando se filtra en stdout y stderr: todos los valores de los
  campos `secret` se reemplazan a la vez por `[oculto]`, también si uno contiene
  a otro (se aplica primero el patrón más largo) o si quedan partidos entre
  lecturas. También se oculta la versión del secreto recortada de espacios y
  saltos de línea al principio y al final (salvo recortes de 0, 1 o 2
  caracteres). En secretos multilínea también se oculta cada línea de 8 o más
  caracteres. Los campos `text` no se ocultan. Los secretos de menos de 4
  caracteres no se ocultan y se avisa por stderr.
- La solicitud se registra para borrarla antes del POST, de modo que un corte
  de conexión o Ctrl+C al crearla no la deje viva en el Worker.
- SIGINT, SIGTERM y SIGHUP se propagan al hijo; si se interrumpe la espera
  (incluido SIGHUP, código `129`), se cancela la solicitud en el Worker. En una
  terminal, Ctrl+C no se reenvía dos veces al hijo; el comando conserva el
  grupo y la terminal de control para que `/dev/tty` funcione.
- En Linux se desactivan los volcados de memoria de `csign` y del comando
  (`RLIMIT_CORE 1`, porque con 0 systemd-coredump guarda igual el entorno con
  los secretos) y `csign` usa `PR_SET_DUMPABLE 0`.
- Si el comando termina pero deja procesos en segundo plano con su salida
  heredada, `csign` espera 2 s y termina con el código del comando (si fue 0,
  también avisa).

## Almacenamiento y red

- Claves y tokens viven en el Secret Service del sistema mediante
  `github.com/zalando/go-keyring`. Si el llavero no está disponible, la CLI
  falla cerrado y nunca escribe claves en disco.
- Lo no secreto se guarda en `~/.config/countersign/config.json` con permisos
  `0600`.
- El cliente HTTP exige `https` salvo en `localhost`/loopback, no sigue
  redirecciones, limita tiempos y tamaño de respuesta (64 KiB), espera con
  `wait=25` y solo reintenta con espera creciente las operaciones GET seguras de
  repetir. Durante la espera de la respuesta, los fallos transitorios de red,
  tiempos agotados y `429`/`5xx` se reintentan con espera creciente (máximo
  10 s) hasta que venza la solicitud; `401`, `404`, `410` y las respuestas no
  verificables terminan de inmediato. Un `429` con `Retry-After` respeta esa
  espera tanto al emparejar como al esperar la respuesta.
- El transporte usa solo HTTP/1.1 (HTTP/2 desactivado) para que
  `GODEBUG=http2debug=1` no pueda volcar tokens en los registros.

## Códigos de salida

| Código | Significado |
|---|---|
| `0` | Éxito (o código del comando ejecutado si es `0`) |
| `2` | Uso incorrecto (opciones, entorno peligroso, UTF-8 inválido, comando inexistente, sin terminal) |
| `120` | Solicitud rechazada, emparejamiento rechazado o código incorrecto 3 veces |
| `121` | Solicitud o emparejamiento vencido |
| `122` | Sin emparejar o llavero no disponible |
| `123` | Fallo de verificación (MAC, firma, oferta, respuesta alterada/repetida, cantidad de valores incorrecta, identidad, ejecutable cambiado o ilegible, secreto con NUL para `--env`) |
| `124` | Fallo de red o del servidor |
| otro | Si el comando llega a ejecutarse, se devuelve su código tal cual; si muere por señal, `128+N` |
