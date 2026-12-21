# countersign Worker

Intermediario de countersign v1, implementado como Cloudflare Worker en TypeScript estricto. Expone la sección
«API del Worker» de [`../docs/PROTOCOLO.md`](../docs/PROTOCOLO.md) sobre un Durable Object SQLite por buzón
(`idFromName(mailbox)`), con un limitador global para la creación de buzones y un binding de rate limiting por IP.

## Desarrollo local

Requisitos: Node.js 22.19 o superior (lo exige Wrangler) y `npm`.

```sh
cd worker
npm ci
npm run typecheck
npm test
npm run deploy:dry-run
```

Para levantar el Worker en local:

```sh
cd worker
npm run dev
```

`--local-upstream` hace que el Worker vea `http://127.0.0.1:8787` y no el dominio de `routes`: sin eso, la
API respondería `https_required`.

Las pruebas usan Vitest con `@cloudflare/vitest-pool-workers` y leen `../protocolo/vectores.json` para los hashes
de token y los cuerpos de ejemplo. No usan secretos reales.

## Secretos

Los secretos no viven en `wrangler.jsonc`. En producción se cargan con `wrangler secret put` (no ejecutar desde
este repositorio sin autorización):

- `FCM_SERVICE_ACCOUNT`: JSON de una cuenta de servicio de Firebase con `project_id`, `client_email`,
  `private_key` y, opcionalmente, `token_uri`. Si falta, las solicitudes se guardan igual y responden
  `{"pushed":false}`. El envío push tiene un plazo total de 4 s; si FCM responde `UNREGISTERED`, el Worker
  borra el `pushToken`.

Si quieres probar push contra un FCM simulado, pon `FCM_SERVICE_ACCOUNT` con una clave falsa en
`worker/.dev.vars` (está en `.gitignore`). No uses
credenciales reales en el repositorio.

## Límite por IP

`wrangler.jsonc` define el binding `IP_RATE_LIMITER` con `namespace_id: "1001"`, límite de 300 llamadas por minuto
y período de 60 s, según la API de rate limiting de Workers
(<https://developers.cloudflare.com/workers/runtime-apis/bindings/rate-limit/>). La clave es la IP del cliente
(`cf-connecting-ip`). Se aplica antes de llegar al Durable Object y responde `429` con `Retry-After`. Si el binding
no existe en local o falla, la petición continúa. El margen de 300/minuto permite un PC que espera con `wait=25`,
el sondeo de emparejamiento cada dos segundos y varios celulares consultando cada pocos segundos desde la misma IP.

## Alta abierta

`POST /v1/mailboxes` no pide credencial, para que cualquiera pueda emparejar sin cuenta. El ID del buzón son 16 bytes
aleatorios, así que dos personas no chocan, y solo lo usa quien tiene sus tokens. Lo que hay que cuidar es el gasto:

- 10 buzones por minuto por IP (`ENROLL_RATE_LIMITER`; en IPv6 cuenta la red /48) y 30 por día. El cupo diario guarda
  un hash de la IP con una sal que se borra cada día.
- 10 por minuto y 300 por día en todo el Worker (`EnrollLimiter`). Al llegar al tope no se pueden crear buzones
  nuevos, pero los ya emparejados siguen funcionando. Los cupos diarios solo cuentan los buzones creados (201).
- 120 peticiones por minuto por IP en el resto de la API (`IP_RATE_LIMITER`), y 60 por minuto por cada lado de un
  buzón, contadas en la memoria del objeto, sin escribir.
- Cada buzón: 4 esperas a la vez y 30 minutos de espera al día, porque esperar mantiene el objeto en memoria. Todos
  juntos, 6 horas al día (lo cuenta `EnrollLimiter`, y solo cuando de verdad se espera).
- Cada buzón: 10 solicitudes guardadas (respondidas o no) y 1,5 MiB entre solicitudes y respuestas; 40 cambios de la
  bóveda por sentido y 256 KiB entre los dos, que vencen a los 30 días; 300 avisos de FCM por día.

Ninguno evita que se gaste la cuota diaria de peticiones de la cuenta, que Cloudflare cuenta antes de ejecutar el Worker. Si
vas a abrir tu Worker a otras personas, agrega una regla de límite en el WAF de tu zona y una alerta de uso.

## Página de instalación

`/` muestra la página para instalar la app y `/countersign.apk` entrega el APK publicado, los dos desde el bucket R2
`countersign-downloads` (`DOWNLOADS`). `scripts/publicar-apk.sh` sube un APK ya firmado y solo después apunta
`publicado.json` a él. Sin nada publicado, la página lo dice y el APK responde 404.

`GET`/`HEAD /countersign.json` entrega la ficha de la versión vigente para que la app compruebe si hay una nueva:
`{"version","versionCode","size","sha256","certSha256","url":"/countersign.apk"}` (sin la clave interna de R2), con
`content-type: application/json` y `cache-control: public, max-age=300`. Responde 404 si no hay versión publicada o si
el manifiesto no trae `versionCode`.

## Comportamiento resumido

- Todas las respuestas llevan `cache-control: no-store` y `x-content-type-options: nosniff`; no hay CORS. Las de la
  API agregan `content-security-policy: default-src 'none'; frame-ancestors 'none'`,
  `cross-origin-resource-policy: same-origin` y `referrer-policy: no-referrer`.
- La API solo responde por https (400 `https_required`), salvo en `localhost`, `127.0.0.1` y `[::1]` para
  `wrangler dev`. La página y los instaladores siempre publican enlaces `https://`.
- Cuerpo máximo: 64 KiB, contando bytes en streaming aunque no venga `Content-Length`. `GET`, `HEAD` y `DELETE`
  van sin cuerpo: uno con bytes, o que no se puede leer, da `400`.
- Emparejamiento: el alta lleva `pcTokenHash` y `pairTokenHash`. La oferta del celular (`PUT /pairing`) incluye
  `ephPub` y solo acepta una; la revelación del PC (`PUT /pairing/reveal`) se acepta una sola vez y solo si ya hay
  oferta; el celular la consulta con `pairToken` (`GET /pairing/reveal`). `confirm` exige `phoneTokenHash` y que ya
  se haya revelado, guarda el hash nuevo, invalida `pairToken` y borra oferta y revelación conservando el
  `pushToken`. Antes de confirmar, `pairToken` solo vale para `PUT /pairing`, `GET /pairing/reveal` y `DELETE` del
  buzón; `phoneToken` devuelve `401` hasta confirmar y `pairToken` devuelve `401` después.
- Los nombres de dispositivo admiten de 1 a 64 caracteres imprimibles, sin controles C0/C1, saltos de línea ni
  marcas de dirección.
- Límites: vigencia de solicitudes 30–900 s, 10 guardadas por buzón (una respondida cuenta hasta que el PC la
  borra), `wait` de 0 a 25 s, y emparejamiento sin confirmar de 5 minutos. `pushToken`: `""` o hasta 512
  caracteres `[A-Za-z0-9_:-]`.
- Frecuencia por buzón: 60 peticiones autenticadas por minuto para cada rol por separado (PC y celular no
  comparten cupo), más los topes de creación de buzones. Al excederlas responde `429` con `Retry-After`.
- Los errores son `{"error":"codigo"}`. Token inválido y buzón inexistente comparten el mismo `401`
  `unauthorized`; un buzón inexistente no crea tablas ni alarma.
- Una alarma borra lo vencido y reprograma la siguiente; leer también vence lo vencido aunque la alarma se atrase.
- Un buzón confirmado sin peticiones autenticadas durante 180 días se borra por alarma. La marca de último uso se
  actualiza como mucho una vez al día, no en cada petición.
- La espera de respuesta usa promesas en memoria del Durable Object: despierta al llegar la respuesta, al vencer
  el plazo, al vencer la solicitud o al cancelarse; no sondea el almacenamiento.
- La observabilidad no registra cuerpos, tokens ni URLs con IDs: no hay logs de invocación y el código no emite
  logs con datos de peticiones; un error 500 solo registra el nombre de la ruta y la clase del error.

## Estructura

- `src/index.ts`: enrutador y manejadores HTTP.
- `src/mailbox.ts`: Durable Objects `Mailbox` (buzón, emparejamiento, solicitudes, alarma, esperas) y
  `EnrollLimiter`.
- `src/notifier.ts`: interfaz `Notifier`, `NoopNotifier` y `FcmNotifier` (JWT RS256 y OAuth en memoria).
- `src/validation.ts`, `src/crypto.ts`, `src/limits.ts`, `src/types.ts`: validación, base64url/hashes en tiempo
  constante, límites y tipos compartidos.
- `test/`: pruebas de API, FCM y vectores.
