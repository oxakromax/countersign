# `vb` — CLI de vistobueno

Cliente de línea de comandos en Go para pedir secretos y aprobaciones desde el
PC, responderlos en el celular y ejecutar el comando solo si se aprueban.

## Compilar y probar

```sh
cd cli
gofmt -l .
go vet ./...
go test -race ./...
CGO_ENABLED=0 go build -o vb ./cmd/vb
./vb --help
```

## Uso

```sh
# Emparejar: lee VB_ENROLL_TOKEN o pide el token de forma oculta en la terminal.
VB_ENROLL_TOKEN=... vb emparejar --url https://worker.example

# Pedir un secreto y entregarlo por variable de entorno al comando aprobado.
vb pedir --motivo "publicar el paquete" --env NPM_TOKEN -- npm publish

# Pedir un secreto y entregarlo por stdin.
vb pedir --motivo "iniciar sesión" --stdin -- mi-herramienta login

# Pedir una aprobación sin secreto.
vb aprobar --motivo "desplegar a producción" -- ./desplegar.sh

# Ver estado y borrar el emparejamiento (Worker y local).
vb estado
vb desemparejar
```

`emparejar` exige una terminal interactiva real para confirmar el código de 6
dígitos que debe coincidir con el del celular. Si se rechaza, falla o se
interrumpe, borra el buzón en el Worker.

`--vence` acepta entre `30s` y `15m` (por omisión `5m`). El comando se ejecuta
directo, sin shell, y su ruta se resuelve antes de molestar a la persona.

## Secretos y salida

- No existe ninguna opción para imprimir o guardar el secreto.
- El secreto se entrega al comando aprobado por la variable indicada con `--env`
  o por stdin con `--stdin`.
- Se rechazan nombres de entorno inválidos o peligrosos (`PATH`, `LD_*`,
  `DYLD_*`, `BASH_ENV`, `ENV`, `IFS`, `NODE_OPTIONS`, `PYTHON*`, `GIT_SSH*` y
  similares). Un secreto con byte NUL no se puede entregar por entorno.
- La salida del comando se filtra en stdout y stderr: el secreto exacto se
  reemplaza por `[oculto]`, incluso si llega partido entre lecturas. En secretos
  multilínea también se oculta cada línea de 8 o más caracteres. Los secretos de
  menos de 4 caracteres no se ocultan y se avisa por stderr.
- SIGINT y SIGTERM se propagan al hijo; si se interrumpe la espera, se cancela
  la solicitud en el Worker.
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
  repetir.

## Códigos de salida

| Código | Significado |
|---|---|
| `0` | Éxito (o código del comando ejecutado si es `0`) |
| `2` | Uso incorrecto (opciones, entorno peligroso, comando inexistente, sin terminal para confirmar) |
| `120` | Solicitud rechazada por el celular (o emparejamiento rechazado) |
| `121` | Solicitud o emparejamiento vencido |
| `122` | Sin emparejar o llavero no disponible |
| `123` | Fallo de verificación (MAC, firma, respuesta alterada/repetida, identidad o secreto con NUL para `--env`) |
| `124` | Fallo de red o del servidor |
| otro | Si el comando llega a ejecutarse, se devuelve su código tal cual; si muere por señal, `128+N` |
