# vistobueno Worker

Intermediario de vistobueno v1, implementado como Cloudflare Worker en TypeScript estricto. Expone la sección
«API del Worker» de [`../docs/PROTOCOLO.md`](../docs/PROTOCOLO.md) sobre un Durable Object SQLite por buzón
(`idFromName(mailbox)`), con un limitador global para la creación de buzones.

## Desarrollo local

Requisitos: Node.js 22.19 o superior (lo exige Wrangler) y `npm`.

```sh
cd worker
npm ci
npm run typecheck
npm test
npx wrangler deploy --dry-run
```

Para levantar el Worker en local:

```sh
cd worker
npx wrangler dev
```

Las pruebas usan Vitest con `@cloudflare/vitest-pool-workers` y leen `../protocolo/vectores.json` para los hashes
de token y los cuerpos de ejemplo. No usan secretos reales.

## Secretos

Los secretos no viven en `wrangler.jsonc`. En producción se cargan con `wrangler secret put` (no ejecutar desde
este repositorio sin autorización):

- `ENROLL_TOKEN`: bearer necesario para `POST /v1/mailboxes`. Si falta, esa ruta responde `503`.
- `FCM_SERVICE_ACCOUNT`: JSON de una cuenta de servicio de Firebase con `project_id`, `client_email`,
  `private_key` y, opcionalmente, `token_uri`. Si falta, las solicitudes se guardan igual y responden
  `{"pushed":false}`. El envío push tiene un plazo total de 4 s; si FCM responde `UNREGISTERED`, el Worker
  borra el `pushToken`.

Para desarrollo local, crea `worker/.dev.vars` (está en `.gitignore`) con valores falsos:

```dotenv
ENROLL_TOKEN=token-falso-solo-para-local
```

Si quieres probar push contra un FCM simulado, añade `FCM_SERVICE_ACCOUNT` con una clave falsa. No uses
credenciales reales en el repositorio.

## Comportamiento resumido

- Todas las respuestas llevan `cache-control: no-store` y `x-content-type-options: nosniff`; no hay CORS.
- Cuerpo máximo: 64 KiB, contando bytes en streaming aunque no venga `Content-Length`.
- Límites: vigencia de solicitudes 30–900 s, 10 pendientes por buzón, `wait` de 0 a 25 s, y emparejamiento sin
  confirmar de 5 minutos.
- Frecuencia: 60 peticiones autenticadas por buzón y minuto para cada rol por separado (PC y celular no
  comparten cupo); 20 creaciones de buzón por minuto. Al excederlas responde `429` con `Retry-After`.
- Los errores son `{"error":"codigo"}`. Token inválido y buzón inexistente comparten el mismo `401`
  `unauthorized`; un buzón inexistente no crea tablas ni alarma.
- Una alarma borra lo vencido y reprograma la siguiente; leer también vence lo vencido aunque la alarma se atrase.
- La espera de respuesta usa promesas en memoria del Durable Object: despierta al llegar la respuesta, al vencer
  el plazo, al vencer la solicitud o al cancelarse; no sondea el almacenamiento.
- La observabilidad no registra cuerpos, tokens ni URLs con IDs: no hay logs de invocación y el código no emite
  logs con datos de peticiones.

## Estructura

- `src/index.ts`: enrutador y manejadores HTTP.
- `src/mailbox.ts`: Durable Objects `Mailbox` (buzón, solicitudes, alarma, esperas) y `EnrollLimiter`.
- `src/notifier.ts`: interfaz `Notifier`, `NoopNotifier` y `FcmNotifier` (JWT RS256 y OAuth en memoria).
- `src/validation.ts`, `src/crypto.ts`, `src/limits.ts`, `src/types.ts`: validación, base64url/hashes en tiempo
  constante, límites y tipos compartidos.
- `test/`: pruebas de API, FCM y vectores.
