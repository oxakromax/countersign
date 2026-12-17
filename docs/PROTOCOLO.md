# Protocolo vistobueno v1

Contrato único entre `cli/` (PC), `worker/` (intermediario) y `app/` (celular). Si el código y este
documento difieren, manda este documento. La implementación de referencia es `cli/internal/protocol`
y los valores exactos están en `protocolo/vectores.json`.

## Convenciones

- `b64` es base64url **sin relleno**. Horas en segundos Unix (enteros). Textos en UTF-8.
- `LP(a, b, …)`: por cada campo, largo `uint32` big-endian seguido de sus bytes.
- Se firman y autentican **los bytes exactos recibidos**. Nunca se vuelve a serializar JSON para verificar.
- IDs (`mailbox`, `id`): 16 bytes aleatorios en b64 (22 caracteres).
- HKDF es HKDF-SHA256 con salida de 32 bytes. AEAD es AES-256-GCM con nonce aleatorio de 12 bytes y
  etiqueta de 16 bytes al final del texto cifrado.

## Claves

| Clave | Dónde vive | Uso |
|---|---|---|
| `pcSig` Ed25519 | PC, Secret Service | Firma solicitudes |
| `phSig` ECDSA P-256 | Android Keystore, no exportable, biometría fuerte **en cada uso** | Firma aprobaciones |
| `S` 32 bytes | Viaja solo en el QR; luego Secret Service / Keystore | Deriva las claves de abajo |

Con `salt = bytes UTF-8 de mailbox` e `ikm = S`:

- `kMeta = HKDF(info="vistobueno/v1/meta")`: cifra las solicitudes.
- `kMac = HKDF(info="vistobueno/v1/mac")`: autentica el emparejamiento y los rechazos.
- `phoneToken = b64(HKDF(info="vistobueno/v1/phone-token"))`: bearer del celular ante el Worker.

El PC genera aparte `pcToken` (b64 de 32 bytes aleatorios). El Worker guarda solo
`b64(SHA-256(UTF-8 del token))` de ambos y nunca recibe `S`.

## Emparejamiento

QR: `vistobueno://pair?d=` + b64 de `{"v":1,"u":urlWorker,"m":mailbox,"k":b64(S),"p":b64(pcSigPub),"n":nombrePC}`.

1. El PC crea el buzón y muestra el QR (válido 5 minutos).
2. El celular crea `phSig` y envía su clave pública (SPKI DER), su nombre y
   `mac = HMAC-SHA256(kMac, LP("vistobueno/v1/pair", mailbox, spki, nombre))`.
3. El PC verifica `mac`. Ambos muestran el código de 6 dígitos:
   `uint32be(SHA-256(LP("vistobueno/v1/sas", mailbox, pcSigPub, spki))[0:4]) mod 1000000`.
4. La persona confirma en el PC que coinciden. Solo entonces el PC fija `spki`.

## Solicitud

`P` son los bytes JSON de:

```json
{"v":1,"id":"…","reason":"…","command":["/usr/bin/npm","publish"],
 "inputs":[{"name":"NPM_TOKEN","label":"Token de npm","type":"secret","saved":"npm-publicar"}],
 "cwd":"/…","host":"…","requester":"claude","createdAt":0,"expiresAt":0,"ephPub":"b64 X25519"}
```

- `inputs` tiene de 0 a 8 campos. Con 0 es una aprobación simple y `ephPub` es `""`. Siempre es una lista, nunca `null`.
- `name`: `^[A-Za-z_][A-Za-z0-9_]{0,63}$`, sin repetir. `type`: `secret` (oculto) o `text` (visible).
- `label`: texto para la persona, hasta 80 caracteres; puede ser `""`.
- `saved`: nombre de la credencial guardada que se pide usar, `^[a-z0-9][a-z0-9._-]{0,63}$`, o `""`. Es solo una
  sugerencia del PC: ver "Credenciales guardadas".
- `command` puede estar vacío (`[]`) cuando no se va a ejecutar nada.
- `signed = LP("vistobueno/v1/request", mailbox, id, P)`; `sig = Ed25519(pcSig, signed)`;
  `requestHash = SHA-256(signed)`.
- Caja: `box = AES-GCM(kMeta, nonce, JSON {"p":b64(P),"s":b64(sig)}, aad)` con
  `aad = LP("vistobueno/v1/request-box", mailbox, id, decimal(expiresAt))`.

El celular **debe** rechazar si: falla GCM o la firma; `v`, `id` o `expiresAt` de `P` no coinciden con el
sobre; ya venció; `createdAt` está más de 120 s en el futuro; ya respondió ese `id`; o `inputs` no cumple
las reglas de arriba.

## Respuesta

Aprobar una solicitud con campos:

1. Par X25519 efímero del celular; `Z = X25519(ephPhone, ephPub)`. Rechazar `Z` todo ceros.
2. `k = HKDF(ikm=Z, salt=requestHash, info=LP("vistobueno/v1/secret", ephPub, ephPhonePub))`.
3. `V` son los bytes JSON de la lista de valores, **en el mismo orden que `inputs`** y con el mismo largo: `["valor1","valor2"]`.
   Relleno: `uint32be(largo) || V || ceros` hasta el siguiente múltiplo de 256. `V` mide 16384 bytes como máximo.
   Es todo o nada: no hay aprobaciones parciales.
4. `ct = AES-GCM(k, nonce, relleno, LP("vistobueno/v1/secret-box", mailbox, id))`.

`B` son los bytes JSON de
`{"v":1,"id":"…","requestHash":"b64","decision":"approve","ephPub":"…","nonce":"…","ct":"…","decidedAt":0}`.
En solicitudes sin campos y en rechazos, `ephPub`, `nonce` y `ct` son `""`.

Autenticación sobre `LP("vistobueno/v1/response", mailbox, id, requestHash, B)`:

- `approve`: `alg="ES256"`, firma ECDSA P-256/SHA-256 en **DER** con `phSig`, tras la biometría.
- `deny`: `alg="HS256"`, HMAC con `kMac`. No pide huella. Un `approve` con HS256 **siempre** se rechaza.

## Credenciales guardadas

Viven solo en el celular, por emparejamiento, y el PC únicamente conoce el nombre que pide.

- Si existe una credencial con el nombre `saved`, la app ofrece usarla; si no, muestra el campo vacío con la opción
  "Guardar en este celular", **apagada** por defecto. La persona siempre puede escribir otro valor.
- **Cada uso requiere huella** y ver la solicitud completa. No hay aprobación automática ni "recordar permiso".
- La app guarda con cada credencial los pares (ejecutable `command[0]`, `name`) ya aprobados y advierte cuando el par es nuevo.
- Cada credencial recuerda su tipo, `secret` o `text`: el del campo con que se guardó, o el que eligió la persona al
  agregarla a mano (por defecto `secret`). Una credencial `secret` **nunca** se ofrece ni se acepta en un campo `text`,
  porque quien lo pide vería el valor. Una `text` sí puede usarse en un campo `secret`.
- La respuesta es idéntica si el valor se escribió o estaba guardado. La app no informa al PC qué credenciales existen.
- Los valores se cifran con una clave AES-256-GCM de Android Keystore propia, no exportable, que exige biometría fuerte
  reciente (10 s) y se invalida si cambian las huellas registradas. No se respaldan ni se muestran: solo se usan,
  reemplazan, renombran o borran. Desemparejar las borra.
- Orden para pedir una sola huella: `initSign` → `BiometricPrompt` con `CryptoObject(Signature)` → descifrar credenciales →
  cifrar la respuesta → `update` y `sign`.

## API del Worker

JSON, `Authorization: Bearer <token>`. Errores: `{"error":"codigo"}`. Cuerpo máximo 64 KiB.

| Método y ruta | Token | Cuerpo → respuesta |
|---|---|---|
| `POST /v1/mailboxes` | `ENROLL_TOKEN` | `{mailbox, pcTokenHash, phoneTokenHash}` → 201 `{pairingExpiresAt}`; 409 si existe |
| `PUT /v1/mailboxes/:m/pairing` | celular | `{spki, name, mac, pushToken}` → 204; 409 si ya hay uno; 410 si venció |
| `GET /v1/mailboxes/:m/pairing` | PC | 200 `{spki, name, mac}`; 404 si aún no |
| `POST /v1/mailboxes/:m/pairing/confirm` | PC | → 204. Antes de esto no se aceptan solicitudes (409) |
| `PUT /v1/mailboxes/:m/push` | celular | `{pushToken}` (puede ser `""`) → 204 |
| `DELETE /v1/mailboxes/:m` | PC o celular | → 204, borra todo |
| `POST /v1/mailboxes/:m/requests` | PC | `{id, expiresAt, nonce, box}` → 201 `{pushed}` |
| `GET /v1/mailboxes/:m/requests` | celular | 200 `{requests:[{id, expiresAt, nonce, box}]}`, solo pendientes |
| `PUT /v1/mailboxes/:m/requests/:id/response` | celular | `{body, alg, sig}` → 204; 409 si ya respondida; 410 si venció |
| `GET /v1/mailboxes/:m/requests/:id/response?wait=0..25` | PC | 200 `{body, alg, sig}`; 204 si sigue pendiente; 410 si venció; 404 si no existe |
| `DELETE /v1/mailboxes/:m/requests/:id` | PC | → 204 (confirma recepción o cancela) |

`body` es b64(`B`), `box` es b64 y `sig` es b64. Límites: vigencia de 30 a 900 s, 10 pendientes por buzón.
Al vencer, una alarma borra la solicitud y su respuesta. Emparejamiento sin confirmar en 5 minutos: se borra
el buzón. 401 para token ausente o inválido **y también** para buzón inexistente, sin distinguirlos.

Push (FCM, opcional): mensaje de datos `{"m":mailbox,"id":id}`, prioridad alta, TTL hasta el vencimiento. Nunca
lleva motivo, comando ni etiqueta. Un fallo de push no hace fallar la solicitud: devuelve `pushed:false`.
