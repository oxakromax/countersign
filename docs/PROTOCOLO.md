# Protocolo countersign v1 y v2

Contrato único entre `cli/` (PC), `worker/` (intermediario) y `app/` (celular). Si el código y este
documento difieren, manda este documento. La implementación de referencia es `cli/internal/protocol`
y los valores exactos están en `protocolo/vectores.json` y `protocolo/sincronizacion.json`.

## Convenciones

- El prefijo `vistobueno/v1/` (nombre anterior del proyecto) es parte del protocolo: separa los usos de cada clave y firma.
  Cambiarlo rompería los vectores y a quienes verifican firmas por su cuenta, así que se conserva.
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
| `S` 32 bytes | Viaja solo en el QR y se descarta al emparejar | Autentica el emparejamiento |
| `R` 32 bytes | Secret Service / Keystore. Nunca viaja | Deriva las claves definitivas |

Todas las claves de 32 bytes salen de HKDF con `salt = bytes UTF-8 de mailbox`:

- Solo para emparejar, con `ikm = S`: `kPair = HKDF(info="vistobueno/v1/pair-mac")` y
  `pairToken = b64(HKDF(info="vistobueno/v1/pair-token"))`.
- Definitivas, con `ikm = R`:
  - `kMeta = HKDF(info="vistobueno/v1/meta")`: cifra las solicitudes.
  - `kMac = HKDF(info="vistobueno/v1/mac")`: autentica los rechazos.
  - `phoneToken = b64(HKDF(info="vistobueno/v1/phone-token"))`: bearer del celular ante el Worker.
  - `kSync = HKDF(info="vistobueno/v1/sync")`: cifra los cambios de las bóvedas.

El PC genera aparte `pcToken` (b64 de 32 bytes aleatorios). El Worker guarda solo
`b64(SHA-256(UTF-8 del token))` de cada token y nunca recibe `S` ni `R`.

## Emparejamiento

El QR sirve solo durante el emparejamiento. Una foto posterior no da acceso a nada, y una foto tomada durante el
emparejamiento, incluso con el Worker bajo control ajeno, hace que los códigos no coincidan.

El PC prepara `S`, un par X25519 efímero (`ePc`), un nonce `N` de 32 bytes y el compromiso
`C = SHA-256(LP("vistobueno/v1/pair-commit", pcSigPub, ePcPub, N, nombrePC))`.

QR: `countersign://pair?d=` + b64 de `{"v":1,"u":urlWorker,"m":mailbox,"k":b64(S),"c":b64(C)}`.

1. El PC crea el buzón con el hash de `pairToken` y muestra el QR (válido 5 minutos). No muestra ni publica `N`.
2. El celular crea `phSig` y un par X25519 efímero (`ePh`). Calcula
   `T = SHA-256(LP("vistobueno/v1/pair", mailbox, C, spki, ePhPub, nombreCelular))` y sube
   `{spki, ephPub, name, mac}` con `mac = HMAC-SHA256(kPair, T)`.
3. El PC recalcula `T` con su propio `C`, verifica `mac` y que `spki` sea P-256, y **fija esa oferta**: no acepta otra en
   el mismo intento. Si no es válida, borra el buzón y termina.
4. **Solo después de fijarla**, el PC revela `{sigPub, ephPub, nonce, name}`. El celular recalcula `C` y, si no es igual al
   del QR, se detiene y borra lo creado.
5. Ambos calculan `Z = X25519(ePc, ePh)` (se rechaza todo ceros), `R = HKDF(ikm = S || Z, salt = T, info="vistobueno/v1/root")`
   y el código de 6 dígitos `uint32be(SHA-256(LP("vistobueno/v1/sas", T, N))[0:4]) mod 1000000`.
6. El celular muestra el código. La persona **lo escribe en el PC**, que nunca muestra el suyo. Tras 3 códigos equivocados,
   el PC borra el buzón.
7. Si coincide, el PC confirma enviando el hash de `phoneToken`. Desde ese momento `pairToken` no sirve.
8. Ambos descartan `S`, los pares efímeros, `N` y `kPair`. El PC guarda `R` y `spki`; el celular, `R` y `pcSigPub`.

Nombres de dispositivo: de 1 a 64 caracteres imprimibles (sin controles, saltos de línea ni marcas de dirección). El PC
rechaza un nombre que no cumpla; cada lado adapta el suyo antes de enviarlo.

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

## Ejecución en el PC

- `csign` resuelve el ejecutable a ruta absoluta y la carpeta a su ruta real (sin enlaces ni `$PWD`) **antes** de pedir, y usa
  exactamente esas dos. Rechaza motivo, comando o carpeta que no sean UTF-8 válido.
- Calcula el SHA-256 del ejecutable al pedir y otra vez justo antes de ejecutar. Si cambió, no ejecuta (código 123).
- Quita del entorno heredado las variables que hacen cargar código ajeno (`LD_PRELOAD`, `BASH_ENV`, `NODE_OPTIONS` y las demás
  que tampoco se aceptan como destino, salvo `PATH`, `NODE_ENV` y `PNPM_HOME`) y las entradas vacías o relativas de `PATH`. Dice en stderr qué nombres quitó.
- Nunca usa un shell. Los valores llegan solo como variables de entorno del hijo.

## Credenciales guardadas

Viven solo en el celular, por emparejamiento, y el PC únicamente conoce el nombre que pide.

- Si existe una credencial con el nombre `saved`, la app ofrece usarla; si no, muestra el campo vacío con la opción
  "Guardar en este celular", **apagada** por defecto. La persona siempre puede escribir otro valor.
- En v1, **cada uso requiere huella** y ver la solicitud completa. La v2 agrega dos excepciones que la persona activa
  a propósito: ver "Versión 2".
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

## Versión 2: entrega automática y recordar en el PC

La v2 cambia solo la versión de `P`, dos campos de `B` y un algoritmo nuevo. Sobres, cajas, cifrado de valores y API del
Worker siguen iguales. Todo lo de v1 que no se menciona aquí sigue vigente.

**Negociación.** Un PC con v2 envía `"v":2` en `P`. El celular acepta `P` con `v` 1 o 2 (lo demás se rechaza) y responde
con la misma `v` que trae `P`. El PC rechaza una respuesta cuya `v` no sea la de su solicitud.

**Campos nuevos de `B` en v2**, siempre presentes (en v1 no existen y se rechazan):

- `remember`: entero en segundos, de 0 a 28800. Distinto de 0 solo en `approve` con `ES256` y solo si al menos un campo
  tiene `saved`. Pide al PC recordar esos valores en memoria ("Recordar en el PC").
- `autoKey`: b64 del SPKI P-256 de `phAuto`, o `""`. Solo puede ser distinto de `""` en `approve` con `ES256`.

**Clave `phAuto`**: ECDSA P-256 en Android Keystore, no exportable, **sin** biometría. Se crea al activar la primera regla
automática y se borra al quitar la última o al desemparejar. Es distinta de `phSig` y nunca firma con `ES256`.

**Entrega de `phAuto` al PC.** Cada `approve` v2 con `ES256` lleva en `autoKey` la clave vigente o `""`. El PC verifica la
firma y **reemplaza** la `autoKey` guardada de ese emparejamiento por la recibida; `""` la borra. Así, la clave solo llega
firmada por `phSig` con huella, y quitar las reglas se propaga en la siguiente aprobación con huella. El celular marca el
emparejamiento como "clave entregada" solo cuando el Worker aceptó esa respuesta (204).

**Algoritmo `ES256A`**: firma ECDSA P-256/SHA-256 en DER con `phAuto` sobre el mismo mensaje de respuesta. Solo `approve`.
El PC lo acepta **solo si** todo esto se cumple; si no, falla cerrado:

1. Tiene una `autoKey` guardada para ese emparejamiento y la firma verifica con ella.
2. La solicitud tiene al menos un campo y **todos** tienen `saved` distinto de `""`.
3. `remember` es 0 y `autoKey` es `""`.

**Reglas automáticas (celular).** Una regla pertenece a una credencial guardada de un emparejamiento y vence a la hora que
elige la persona (1 h, 8 h, 24 h, 7 días o "hasta que la quite"). La app responde sola con `ES256A` solo si todos los campos
tienen `saved`, cada uno nombra una credencial con regla vigente y tipo compatible (las reglas de tipo de "Credenciales
guardadas" siguen igual), el emparejamiento tiene "clave entregada" y la solicitud pasó todas las validaciones de siempre.
Si falta algo, sigue el flujo normal con huella. Nunca hay respuesta automática sin campos. Cada entrega automática deja
una notificación en el celular con la credencial y el PC, y queda en el registro de uso de la credencial.

**Recordar en el PC.** Si `remember` > 0, `csign` entrega a `csign agente` (proceso local del mismo usuario) los valores de los
campos con `saved`, con su tipo y vencimiento `decidedAt + remember`. El agente los guarda solo en memoria y los borra al
vencer, al bloquear la sesión, al cerrar sesión o con `csign olvidar`. Una solicitud cuyos campos tengan todos `saved`
recordados y de tipo compatible se responde desde el agente sin contactar al celular. `csign` lo dice en stderr y con un aviso de
escritorio. Una credencial `secret` recordada nunca llena un campo `text`.

## Sincronización de las bóvedas

La bóveda de `csign agente` y las credenciales del celular se mantienen iguales en lo que la persona comparte:

- **Del PC al celular va todo**, y el celular lo guarda al llegar, sin elegir y sin huella, pero **sellado**: el valor sigue
  cifrado a la clave pública del celular y solo se abre con la huella (ver «Sellado»).
- **Del celular al PC va solo lo marcado** con «Tener también en este PC», apagado por defecto, y marcarlo pide huella.
- **Borrar se propaga** en los dos sentidos, después de confirmar en el lado donde se borra. No pide huella: no revela nada.
  El celular guarda 30 días lo que se borró desde el PC, para recuperarlo.

Cada lado tiene un par X25519 para recibir valores. El del PC vive dentro de la bóveda cifrada con el PIN; la clave privada del
celular está cifrada con la llave de credenciales, que exige huella. `R` no basta para leer un valor en tránsito.

**Mensaje.** `{seq, nonce, box}`, en una dirección `dir`: `"pc"` (lo manda el PC) o `"phone"`. `seq` es
`max(anterior + 1, hora en milisegundos)`.

- `M` (JSON): `{"v":1, "seq", "seen", "key", "to", "ops":[{"op","name","type"}], "eph", "nonce", "ct"}`.
  - `seen`: último `seq` del otro lado que tenía guardado quien envía, o `0`.
  - `key`: clave pública X25519 de quien envía. `to`: la de quien recibe; `""` si aún no se conoce, y entonces `ops` es `[]`.
  - `ops`: hasta 32, sin nombres repetidos. `op` es `set` (`type` es `secret` o `text`) o `delete` (`type` es `""`).
  - `eph`, `nonce` y `ct` son `""` si no hay ningún `set`.
  - `cat` (opcional, solo en `dir:"phone"`): el catálogo del celular, `[{"name","type","auto"}]`, para que el PC sepa qué
    credenciales existen sin ver ningún valor.
    - Valida igual que `ops`: hasta 200 entradas, ordenadas por `name` (orden de bytes) y sin repetir, `name` con la forma
      de un nombre guardable, `type` `secret` o `text`, y `auto` un entero entre `-1` y 2^53. Un `cat` inválido, o en un
      mensaje del PC, invalida el mensaje entero (no se aplica nada). `"cat":null` equivale a no ponerlo; `[]` es un
      catálogo vacío, distinto de no mandarlo.
    - Lista **todas** las credenciales de ese emparejamiento: compartidas o no, selladas o no.
    - `auto`: `0` si ninguna regla automática puede responder por ella ahora; `-1` si responde sin vencimiento; si no, el
      vencimiento de la regla en milisegundos Unix. Cuenta como automática solo si la regla está vigente **y** la clave
      de reglas ya se entregó a este PC (la «clave entregada» de las aprobaciones automáticas).
    - Cada mensaje del celular puede llevarlo, y el celular manda uno nuevo, solo con el catálogo (sin `ops`, sin firma y
      sin huella) cuando cambia: no al vencer una regla por el paso del tiempo, sí al quitarla o podarla. Con valores
      de por medio (`set`) no se adjunta, para no pasar el tope de caja del Worker (36 KiB).
    - Compatibilidad: sigue `"v":1`. Un PC anterior ignora el campo (campo desconocido de `M`, que no está firmado
      aparte: la firma cubre `M` completo), y un PC nuevo acepta mensajes sin él. El PC guarda el catálogo del `seq`
      más alto que verificó.
    - Privacidad: revela al PC emparejado, y solo a él (viaja cifrado con `kSync`), nombres, tipos y vencimientos de reglas.
- Valores: `ct = AES-GCM(kVal, nonce, relleno(JSON [valores de los set, en orden]), aad)`, con el mismo relleno y tope que
  los valores de una respuesta.
  - `kVal = HKDF(ikm = X25519(eph, to), salt = vacío, info = LP("vistobueno/v1/sync-values-key", to, eph))`; se rechaza un
    secreto compartido de todo ceros.
  - `aad = LP("vistobueno/v1/sync-values", mailbox, dir, seq, key, to) ‖ LP(op, name, type)` de cada cambio.
- Firma `s` sobre `LP("vistobueno/v1/sync", mailbox, dir, M)`: `pcSig` si la manda el PC; `phSig` en DER, con huella, si la
  manda el celular. Solo puede faltar en mensajes del celular sin ningún `set`, y entonces `key` debe ser la ya fijada.
- `box = AES-GCM(kSync, nonce, JSON {"p":b64(M),"s":b64(s)}, aad = LP("vistobueno/v1/sync-box", mailbox, dir, seq))`.

En los `LP`, `seq` va como texto decimal. Quien recibe ignora un `seq` que no sea mayor que el último que confirmó, y descarta
sin aplicar nada un mensaje que no verifique.

**Activación.**

1. Al abrirse, la bóveda del PC saluda: un mensaje firmado con su `key`, sin `to` ni cambios.
2. El celular ofrece activar la sincronización. Con la huella fija esa `key`, crea su par y contesta firmado con la suya.
3. El PC fija la clave del celular y manda toda la bóveda. El celular la guarda al llegar, sellada, sin pedir huella ni elegir.

Si después llega otra `key` del PC (bóveda creada de nuevo), el celular no aplica nada, avisa que la bóveda cambió y pide
activarla otra vez. Ninguna credencial queda marcada como compartida hasta que la persona la marque de nuevo. Un
emparejamiento nuevo empieza de cero.

**Sellado.** Un mensaje del PC que verifica (firma `pcSig`, `key` igual a la fijada, `to` igual a la clave del celular) se
guarda al llegar, sin huella: cada `set` queda como credencial compartida con el valor «sellado», y se conserva el mensaje
verificado, que la credencial cita por su `seq`. En claro no se guarda nada; los nombres y los tipos sí se muestran. Uno que no
verifica, o con otra `to` o `key`, no guarda ninguna credencial (una `key` nueva solo se ofrece, como en la activación).

- Abrir lo sellado ocurre dentro de la huella que la acción ya pedía (responder una solicitud, activar una regla, compartir,
  reemplazar, renombrar, cambiar de tipo o reactivar la bóveda), nunca con una huella propia. Con esa huella se descifra la clave
  privada del celular, se abren los valores con ella y se vuelven a cifrar con la llave de credenciales, como cualquier otra.
  Se abren todos los sellados de una vez, no solo el que hacía falta, y se borran la clave y los valores en claro. Si el PC
  mandó otro valor mientras tanto, ese queda sellado.
- Al reactivar la bóveda con otra clave del celular, lo sellado se abre antes con la huella de la activación; lo que no se pueda
  abrir se descarta.

**Conflictos.** Gana el PC en cada nombre. Entre los cambios de los dos lados gana el último, salvo que quien lo hizo no hubiera
visto uno del otro lado:

- El PC no aplica un cambio del celular sobre un nombre que él agregó, cambió o borró después de `seen`, o que aún no le
  manda. El suyo llega al celular, y ahí decide la persona.
- Si el PC manda un valor para un nombre que el celular ya tenía con un valor propio distinto (no compartido, o desactualizado
  en el PC), el del PC lo reemplaza y el valor del celular va a la lista «Quitadas por el PC», 30 días, para recuperarlo. Como
  no se pueden comparar valores sin la huella, no se distingue si eran iguales. Una compartida (el PC ya tiene ese valor) o una
  sellada se reemplaza sin dejar copia, salvo que el celular la haya cambiado con un mensaje que el PC aún no había visto (el
  `seen` del mensaje del PC es menor que el `seq` del celular): entonces el valor del celular también va a la lista. Si había una regla automática de ese nombre, se quita junto con su clave.
- Si el PC manda otro valor de un nombre mientras el celular firma un cambio de ese mismo nombre, aunque llegue con la huella ya
  abierta, el celular no manda su cambio («el PC cambió esta credencial mientras tanto»).
- Si al aprobar una solicitud se guarda un valor nuevo sobre una credencial compartida, el celular avisa que el PC tiene el
  anterior y ofrece enviarlo, con huella.

**Entrega.** Cada lado guarda lo que no pudo enviar y lo reintenta. Solo confirma con `ack` lo que ya escribió en su disco. El Worker conserva cada mensaje hasta que el otro lado lo
confirma con `ack`. Para gastar pocas llamadas:

- Los cambios del PC llegan al celular dentro del push de FCM cuando caben (3.600 caracteres) y no hay otro sin confirmar. Si
  no, el push solo avisa. Con la app cerrada, el proceso de fondo del push verifica y guarda sellado lo que llegó (con el
  mensaje en el push, o pidiéndolo al Worker), igual que con la app abierta, y no muestra ningún aviso. Solo si no puede (o hay
  una bóveda nueva que aceptar) muestra el aviso genérico, y los cambios se recogen al abrir la app.
- El proceso de fondo y la app son dos isolates con su copia del estado y sin un candado entre ambos. El de fondo lee el estado
  guardado justo antes de aplicar y escribir, y comprueba que quedó. No confirma con `ack`: la confirmación sale con la
  siguiente consulta de la app, que antes adopta lo que el fondo guardó si es más nuevo que su copia. Si un guardado se pisara,
  el Worker aún tendría el mensaje y la app lo recogería al abrirse.
- El celular recoge y confirma en la misma consulta de solicitudes que ya hace (`?sync=`).
- El PC no consulta cada cierto tiempo: sincroniza al abrir la bóveda, 2 s después de un cambio, al volver a la app de
  escritorio si pasó más de 1 minuto, o cuando una respuesta trae `"sync":true`. Mientras espera la activación o tras un
  error reintenta cada vez más espaciado, hasta 7 veces.
- Si el Worker rechaza un envío del celular, este lo reintenta a los 30 s y luego cada vez más espaciado, hasta 15 minutos.

## Aprobación en el escritorio (local, fuera del protocolo)

`csign agente` puede abrir una bóveda local cifrada con una clave derivada de un PIN (Argon2id) que se escribe una vez por sesión.
Una solicitud de **este mismo PC** también puede responderse desde el escritorio: con la bóveda abierta, una ventana local
(zenity) o una app de escritorio conectada al agente permiten aprobar o rechazar con los valores de la bóveda o escritos
ahí. Gana la primera respuesta, del celular o del escritorio; la otra se cancela. No pasa por el Worker ni sirve para otros
PC. Bloquear la sesión cierra la bóveda.

Órdenes del agente sobre la bóveda, una línea JSON por conexión:

- `{"op":"vault_list"}` → `entries:[{name, type, sync}]`, sin valores. `sync` es `sent` (el celular ya la recibió), `skip` (no se
  puede enviar: vacía o muy larga) o falta si está pendiente.
- `{"op":"catalog"}` → `catalog:{active, received, entries:[{name, type, auto}]}`, el último catálogo que mandó el celular
  (ver `cat` en la sincronización), sin valores. `csign credenciales` lo une con `vault_list`. Mismas comprobaciones de
  UID que el resto de órdenes de la bóveda.
- `{"op":"vault_remove","names":["…"]}` quita todas o ninguna; un nombre que no existe responde `not_found`.
- `{"op":"vault_send","names":["…"]}` vuelve a mandarlas al celular.
- `{"op":"sync"}` sincroniza ahora. Con `"type":"auto"` no repite una de hace menos de 1 minuto.

### Conexión `watch` de la app de escritorio

La app mantiene una conexión larga al socket del agente (`$XDG_RUNTIME_DIR/countersign/agente.sock`, 0600, mismo UID
verificado por `SO_PEERCRED`) y envía una línea JSON:

```json
{"op":"watch"}
```

El agente responde de inmediato `{"ok":true}` y deja la conexión abierta sin el límite `callTimeout`; desde ese momento
solo escribe eventos, una línea JSON por cada uno. Hay como máximo 4 conexiones `watch` a la vez: la quinta recibe
`{"ok":false,"error":"too_many"}` y se cierra. Si el cliente escribe cualquier línea por esa conexión o se desconecta, la
conexión se cierra y se quita. Cada 30 s sin eventos el agente envía `{"event":"ping"}` para mantenerla viva.

Al conectarse, el agente envía de inmediato un evento `status` y un evento `pending` por cada solicitud local en curso.
Los eventos posibles son:

- `{"event":"status","status":{"vaultOpen":bool,"remembered":int,"saved":["nombres"]}}` — al conectar y cada vez que
  cambie el estado: abrir o cerrar la bóveda, recordar u olvidar valores, agregar o quitar entradas de la bóveda y
  bloqueo de sesión. `saved` son solo nombres, nunca valores. Con la bóveda abierta y un celular emparejado trae
  `"sync":{"state":"waiting"|"syncing"|"ok"|"error","pending":int}`: `waiting` es que el celular aún no activa la
  sincronización, y `pending` son los cambios que le faltan.
- `{"event":"pending","pending":{"id":"…","reason":"…","requester":"…","command":["…"],"cwd":"…","inputs":[{"name":"","label":"","type":"","saved":"","fromVault":bool}],"expires":"RFC3339"}}` —
  una solicitud local esperando decisión. `id` son 16 bytes aleatorios en b64url sin relleno (22 caracteres). `fromVault`
  es `true` si la bóveda está abierta y tiene una entrada con ese nombre y tipo compatible. **Nunca incluye valores.**
  Tras cada `status` (abrir o cerrar la bóveda, agregar o quitar entradas…), el agente vuelve a enviar `pending` de
  cada solicitud en curso con `fromVault` recalculado; la app reemplaza la que tenga el mismo `id`.
- `{"event":"resolved","id":"…","outcome":"approved"|"denied"|"cancelled"|"expired"}` — una solicitud terminó.
  `cancelled` es cuando `csign` canceló la espera (por ejemplo, porque ganó el celular o se cortó la conexión).

### Decisión de la app: `gui_decide`

La app responde con una conexión normal (una línea JSON):

```json
{"op":"gui_decide","id":"…","approved":true,"values":["…"]}
```

- `approved:false` rechaza la solicitud (`LocalDecision{Approved:false}`), sin exigir que la bóveda esté abierta.
- `approved:true` exige la bóveda abierta; si está cerrada responde `{"ok":false,"error":"unavailable"}` y la solicitud
  sigue esperando. `values` tiene el mismo largo que `inputs`: para entradas con `fromVault`, la app manda `""` y el
  agente vuelve a leer y comprobar el tipo en la bóveda y pone el valor él mismo; si ya no está o el tipo no sirve,
  responde `{"ok":false,"error":"not_found"}`. Para las demás, el valor debe ser no vacío y UTF-8 válido; si no,
  responde `{"ok":false,"error":"invalid"}`. Es todo o nada.
- `id` desconocido o ya resuelto responde `{"ok":false,"error":"not_found"}`.
- Si todo está bien responde `{"ok":true}` y emite un evento `resolved` a todas las conexiones `watch`.

### Emparejar desde la app: `pair`

La app abre una conexión aparte y la mantiene mientras dura el emparejamiento:

```json
{"op":"pair"}
```

El agente responde `{"ok":true}` cuando el buzón existe, o un error: `pair_busy` (ya hay otro en curso), `paired`,
`keyring`, `network`, `worker_busy` (esperar unos minutos), `worker_full` (esperar horas) o `internal`. Después solo escribe eventos `pair`:

```json
{"event":"pair","pair":{"state":"qr","uri":"countersign://pair?d=…","expires":"2026-12-20T12:05:00Z"}}
{"event":"pair","pair":{"state":"code","phone":"Mi celular","left":3}}
{"event":"pair","pair":{"state":"done","phone":"Mi celular"}}
{"event":"pair","pair":{"state":"failed","reason":"denied"}}
```

- Con cada `code`, la app manda `{"op":"pair_code","value":"123456"}`. Si no coincide y quedan intentos, llega otro `code`
  con `left` menor. El agente nunca dice cuál era el código.
- `reason` es uno de los errores de arriba o `expired`, `verification` o `denied`. El buzón se borra antes de avisar `failed`.
- Cerrar la conexión, escribir cualquier otra cosa o mandar un código que el agente no pidió cancela y borra el buzón.
- El QR contiene `S`: va solo por esta conexión, nunca a las `watch`, y no se registra.
- Al terminar bien, el agente olvida lo recordado del celular anterior. `status` informa `paired` y `phone`.

### Cuándo usa la app y cuándo usa zenity

- Si hay al menos una conexión `watch` al llegar `approve_local`, el agente registra la solicitud aunque la bóveda esté
  cerrada, emite `pending` y espera `gui_decide`, la cancelación del contexto de `csign` (`cancelled`) o el vencimiento
  (`expired`). No lanza zenity. La app puede ofrecer abrir la bóveda con el PIN para aprobar; aprobar con la bóveda
  cerrada nunca pasa.
- Si no hay ninguna conexión `watch`, se mantiene el comportamiento anterior: zenity con la bóveda abierta y
  `unavailable` si está cerrada.
- Si se desconecta la app mientras hay solicitudes esperando y ya no queda ninguna conexión `watch`, esas solicitudes
  pasan a zenity si la bóveda está abierta; si está cerrada, terminan con `unavailable` y el celular sigue solo.
- Bloquear la bóveda o la sesión no cancela las solicitudes pendientes de la app, pero emite `status`. Mientras la
  bóveda esté cerrada, `gui_decide` con `approved:true` responde `unavailable`.

Los valores viajan solo en `gui_decide` y en la respuesta a `csign`; nunca aparecen en eventos, errores ni registros. El
agente los borra de memoria en cuanto puede y aplica la misma verificación de UID a todas las conexiones, incluidas
`watch`.

## API del Worker

JSON, `Authorization: Bearer <token>`. Errores: `{"error":"codigo"}`. Cuerpo máximo 64 KiB; `GET` y `DELETE` van sin
cuerpo (si no, 400). Solo por https: por http responde 400 `https_required`, salvo en `localhost`, `127.0.0.1` y `[::1]`.

| Método y ruta | Token | Cuerpo → respuesta |
|---|---|---|
| `POST /v1/mailboxes` | ninguno | `{mailbox, pcTokenHash, pairTokenHash}` → 201 `{pairingExpiresAt}`; 409 si existe |
| `PUT /v1/mailboxes/:m/pairing` | `pairToken` | `{spki, ephPub, name, mac, pushToken}` → 204; 409 si ya hay uno; 410 si venció |
| `GET /v1/mailboxes/:m/pairing` | PC | 200 `{spki, ephPub, name, mac}`; 404 si aún no |
| `PUT /v1/mailboxes/:m/pairing/reveal` | PC | `{sigPub, ephPub, nonce, name}` → 204; 409 si no hay oferta o ya se reveló |
| `GET /v1/mailboxes/:m/pairing/reveal` | `pairToken` | 200 `{sigPub, ephPub, nonce, name}`; 404 si aún no |
| `POST /v1/mailboxes/:m/pairing/confirm` | PC | `{phoneTokenHash}` → 204; 409 si no se ha revelado. Antes de esto no se aceptan solicitudes (409) |
| `PUT /v1/mailboxes/:m/push` | celular | `{pushToken}` (puede ser `""`) → 204 |
| `DELETE /v1/mailboxes/:m` | PC, celular o `pairToken` antes de confirmar | → 204, borra todo |
| `POST /v1/mailboxes/:m/requests` | PC | `{id, expiresAt, nonce, box}` → 201 `{pushed}` |
| `GET /v1/mailboxes/:m/requests[?sync=ACK]` | celular | 200 `{requests:[{id, expiresAt, nonce, box}]}`, solo pendientes. Con `sync`, confirma hasta `ACK` y agrega `sync:[{seq, nonce, box}]` |
| `PUT /v1/mailboxes/:m/requests/:id/response` | celular | `{body, alg, sig}` → 204; 409 si ya respondida; 410 si venció |
| `GET /v1/mailboxes/:m/requests/:id/response?wait=0..25` | PC | 200 `{body, alg, sig}`, más `"sync":true` si el celular dejó cambios; 204 si sigue pendiente; 410 si venció; 404 si no existe |
| `DELETE /v1/mailboxes/:m/requests/:id` | PC | → 204 (confirma recepción o cancela) |
| `POST /v1/mailboxes/:m/sync` | PC o celular | `{ack, message}` (`message` puede ser `null`) → 200 `{messages:[{seq, nonce, box}], pushed}`. Confirma lo del otro lado hasta `ack` y devuelve lo que falte, por páginas; 409 si `seq` no es mayor que el último guardado; 429 con 40 sin confirmar de ese lado o 256 KiB entre los dos |

`wait` es una petición, no una garantía: un buzón tiene como máximo 4 esperas a la vez y 30 minutos de espera por día (UTC), y
todos los buzones juntos, 6 horas por día. Al pasarse de cualquiera, el Worker contesta 204 de inmediato y el PC consulta cada vez
más espaciado, hasta cada 4 s.

`body` es b64(`B`), `box` es b64 y `sig` es b64. Límites: vigencia de 30 a 900 s (el Worker tolera 5 s de diferencia de reloj) y
10 solicitudes guardadas por buzón. Una respondida sigue ocupando su lugar hasta que el PC la borra con `DELETE` o vence. Lo guardado
en solicitudes y respuestas de un buzón no pasa de 1,5 MiB. Al pasarse de cualquiera de los dos, 429 `too_many_pending`.
Al vencer, una alarma borra la solicitud y su respuesta. Emparejamiento sin confirmar en 5 minutos: se borra
el buzón. Al confirmar se borran `pairToken`, la oferta y lo revelado. 401 para token ausente o inválido **y también** para buzón inexistente, sin distinguirlos.

Cambios de la bóveda: hasta 40 sin confirmar por sentido y 256 KiB entre los dos. Uno que nadie confirma en 30 días se borra.

`pushToken` es `""` o un token de FCM: hasta 512 caracteres, solo letras, dígitos, `_`, `:` y `-` (si no, 400).

Crear un buzón no pide credencial: el ID son 16 bytes aleatorios del PC y solo lo usa quien tiene sus tokens. Se limita
a 10 por minuto y 30 por día por IP (en IPv6, por /48) y a 10 por minuto y 300 por día en todo el Worker; al pasarse responde 429
con `Retry-After`. Solo cuenta para el cupo del día un buzón que se crea (201), no un 409 ni un error. Exige
`Content-Type: application/json` (si no, 415), para que una página web ajena no pueda crear buzones desde
el navegador de quien la visita. Las demás rutas también se limitan por IP antes de llegar al buzón, y cada lado de un buzón (PC
y celular) a 60 peticiones por minuto. Un buzón confirmado que nadie usa en 180 días se borra.

Push (FCM, opcional): mensaje de datos `{"m":mailbox,"id":id}`, prioridad alta, TTL hasta el vencimiento. Nunca
lleva motivo, comando ni etiqueta. Un fallo de push no hace fallar la solicitud: devuelve `pushed:false`. Un buzón manda
como máximo 300 avisos por día (UTC); después la solicitud se guarda igual, sin aviso, con `pushed:false`. Para sincronizar es
`{"m":mailbox,"sync":…}`, con el mensaje cifrado o `""`. Solo el PC genera estos avisos.
