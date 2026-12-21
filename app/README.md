# countersign (Android)

Celular de [countersign](../docs/PROTOCOLO.md): escanea el QR del PC, recibe solicitudes con
campos (`secret` o `text`, de 0 a 8) o aprobaciones simples y las responde con huella. El
diseño aprobado está en [../docs/DISENO.md](../docs/DISENO.md); la app usa Material 3 con los
colores y medidas de `lib/ui/theme.dart`, claro y oscuro según el sistema.

## Compilar y probar

Usa Flutter, el SDK de Android y JDK 21 del entorno (sin cambiar la configuración global):

```sh
export PATH=$HOME/development/flutter/bin:$PATH
export ANDROID_SDK_ROOT=$HOME/Android/Sdk
export ANDROID_HOME=$HOME/Android/Sdk
export JAVA_HOME=/usr/lib/jvm/java-21-openjdk
export PATH=$JAVA_HOME/bin:$PATH

cd app
dart format --output=none --set-exit-if-changed .
flutter analyze
flutter test
flutter build apk --debug
```

Las capturas de las pantallas (claro, oscuro y texto al 200 %) se generan con las pruebas
golden en `test/goldens/` usando las fuentes locales. Para regenerarlas:

```sh
flutter test --update-goldens test/golden_test.dart
```

`minSdk` es 31. Cualquier compilación release **falla** con un mensaje claro si falta
`android/key.properties`; nunca se firma con la llave de depuración. La llave de firma vive
solo en Bitwarden: `scripts/llave-firma.sh crear` la genera una vez y
`scripts/llave-firma.sh compilar` la baja a memoria (`/run/user`), escribe
`android/key.properties`, compila el APK release y borra ambos al terminar.

## Seguridad y comportamiento

- **Emparejamiento nuevo:** el QR trae `{v,u,m,k,c}` (buzón, URL, `S` y el compromiso `C`
  del PC). La app crea `phSig` si no existe y un par X25519 efímero, sube la oferta firmada
  con `kPair` y consulta la revelación cada 2 s hasta que vence. Verifica `C` en tiempo
  constante antes de aceptar el nombre del PC, deriva `R` y el código de 6 dígitos, y
  descarta `S`, `kPair`, el efímero y el nonce. Guarda `R`, nunca el secreto del QR. Un
  compromiso distinto muestra un error claro y borra el buzón y lo creado. El nombre del
  celular se adapta al contrato (1 a 64 caracteres imprimibles). La generación del intento
  se comprueba después de cada espera: un intento cancelado no borra la llave ni guarda
  nada ni cambia al intento nuevo.
- **Emparejamiento sin confirmar:** al derivar el código queda como pendiente, no como PC
  activo. Guarda la hora en que se inició el intento. Al volver a la app aparece como «sin
  confirmar» en Inicio y en PC, con las opciones «Comprobar» y «Borrar». «Ya lo escribí»
  consulta las solicitudes con `phoneToken`: 200 confirma y pasa a activo; 401 antes de 5
  minutos muestra «El PC todavía no confirma. Revisa que escribiste el código» y pasados 5
  minutos «El emparejamiento venció. Bórralo y genera otro código en el PC». Borrar antes
  de confirmar usa `pairToken`; desemparejar un PC activo usa `phoneToken`.
- **Keystore:** `phSig` EC P-256 vive en Android Keystore con protección hardware
  (StrongBox o TEE), biometría fuerte en cada uso (`timeout 0`) e invalidación al cambiar
  huellas. Solo `KeyPermanentlyInvalidatedException` (directa o como causa) significa
  «huellas cambiadas». Alias ausente, `UnrecoverableKeyException` u otros errores son «no
  disponible»: se reintenta sin borrar nada. Si hay PC emparejados, la huella está
  disponible y `hasKey` es falso, se muestra «No encontramos la llave de este celular…» con
  la sugerencia de reiniciar antes y confirmación; «necesitas configurar una huella» queda
  solo para cuando la huella de verdad falta. Agregar un segundo PC reutiliza la llave
  existente y nunca la reemplaza. Volver a emparejar explica qué emparejamientos y
  credenciales se perderán y pide confirmación antes de borrar. Si el estado de los
  fragmentos está guardado (`isStateSaved`), el diálogo de huella no se abre y responde
  `cancelled`, dejando todo listo para reintentar. Borrar una llave verifica que el alias
  ya no exista; si sigue, devuelve error y no se informa «desemparejado».
- **Aprobación:** una sola huella en el orden del protocolo: `initSign` →
  `BiometricPrompt` con `CryptoObject(Signature)` → descifrar credenciales → cifrar la
  respuesta → `update` y `sign`. El diálogo recibe por el canal tres textos escapados:
  título «Aprobar en <PC>», subtítulo solo con el comando («Sin comando» si no hay) y
  descripción con la acción y «dice ser <solicitante>»; el motivo no aparece ahí. Rechazar
  no pide huella ni espera a ver el comando. Si ya hay una respuesta en camino
  (`isResponsePending`), Aprobar, Rechazar y los campos quedan bloqueados. Un 409 solo
  confirma la decisión si esa es la única que se firmó para la solicitud. Si el PC canceló
  una solicitud con el diálogo de huella abierto, el diálogo se cierra, no se firma ni se
  envía nada y se muestra «El PC canceló»; una vez firmada la respuesta, manda el resultado
  del envío.
- **Credenciales guardadas:** viven por emparejamiento en el estado cifrado con AES-GCM y
  sus valores con una clave AES-256-GCM propia de Android Keystore, no exportable, con
  `setUserAuthenticationParameters(10, AUTH_BIOMETRIC_STRONG)` e invalidación al cambiar
  huellas. La lista y el formulario de reemplazo muestran y permiten cambiar el tipo
  (`secret` o `text`); pasar a «dato visible» exige escribir un valor nuevo. Una credencial
  `secret` nunca se ofrece ni se acepta en un campo `text`. Los valores nunca se muestran
  después de guardados. Guardar, reemplazar, renombrar y usar exigen huella; desemparejar
  borra las credenciales del PC y, si no quedan PCs ni pendientes, las llaves. Si falla la
  escritura local o el borrado de llaves al desemparejar, se avisa y no se da por borrado.
  Dos campos no pueden guardar con el mismo nombre: se explica junto al campo y no se
  aprueba.
- **Estado guardado:** los emparejamientos activos, pendientes, credenciales cifradas, los
  `id` respondidos y las respuestas pendientes de confirmar se guardan con una clave
  AES-GCM de Android Keystore. `allowBackup="false"` y las reglas de copia excluyen todo.
  Leer el almacén nunca crea una llave: si hay datos cifrados y falta la llave es un error
  permanente, distinto de uno pasajero. La pantalla de error de lectura ofrece «Reintentar»
  y, con confirmación que explica qué se pierde, «Borrar y empezar de nuevo». Un estado
  dañado se puede borrar con confirmación. No hay `_persistSafe` para datos que la persona
  pidió guardar: si la escritura falla antes de enviar, no se envía nada y se dice.
- **Pantalla y foco:** toda la app usa `FLAG_SECURE` y oculta superposiciones
  (`HIDE_OVERLAY_WINDOWS` y `setHideOverlayWindows`). Los campos `secret` están ocultos, sin
  autocorrección, sugerencias, autocompletado ni aprendizaje del teclado, con botón de
  mostrar mientras se mantiene pulsado. Lo escrito se conserva hasta 60 s fuera de la app
  (perder el foco, como el diálogo de huella, no borra nada); `detached`, vencer, responder
  o salir de la pantalla lo borran de inmediato. Con más de un dato pendiente, sobre los
  botones va solo la cantidad; los dos botones siguen visibles con 8 campos al 200 %.
- **De qué PC viene:** la lista, la solicitud, el diálogo de huella y las pantallas finales
  muestran el nombre del PC emparejado. El solicitante aparece como «dice ser …». Si la
  solicitud declara otro `host`, se avisa.
- **Texto engañoso:** todo texto ajeno se escapa con `escapeUntrusted`: controles,
  bidireccionales, U+FFFD, U+0334–U+0338, U+FFF0–U+FFF8, U+1BCA0–U+1BCA3, U+1D159,
  U+1D173–U+1D17A, U+13430–U+1343F, las barras U+2044, U+2215, U+29F8, U+FF0F,
  invisibles y espacios no ASCII se ven como `[U+XXXX]`. Se avisa «Hay letras poco comunes
  en el comando» (o carpeta/solicitante) cuando hay letras fuera de ASCII y U+00C0–U+017F;
  las tildes, la ñ y los emojis comunes no alarman en el motivo. El protocolo descarta
  solicitudes con surrogates sueltos.
- **Transporte y protocolo:** solo HTTPS; en builds debug también se permite
  `http://localhost` y `http://127.0.0.1` (validado en Dart y en
  `network_security_config`). El protocolo está en `lib/protocol/` en Dart puro
  (`cryptography` para X25519, Ed25519, HKDF, AES-GCM y HMAC; `pointycastle` solo para
  verificar firmas P-256 DER en vectores y respuestas). La lectura de respuestas HTTP se
  corta en cuanto supera 512 KiB, sin cargar todo en memoria.
- **Envío incierto y memoria:** antes de enviar se guarda en una sola escritura el id, el
  vencimiento, la decisión, las credenciales marcadas «Guardar» y el uso de credenciales. Si
  esa escritura falla, no se envía nada y se dice; nunca se muestra «Aprobaste» sin haber
  guardado. Al volver a abrir tras un cierre a mitad del envío, la solicitud aparece como
  «sin confirmar» y no se puede contestar otra cosa aunque el Worker la siga mostrando; no
  se reenvía tras reiniciar. Un 204 la cierra con su resultado real. Si falla la red, vence
  el tiempo, o el Worker responde 429 o 5xx al responder, se conserva y reenvía la misma
  respuesta firmada con espera creciente hasta que venza; 204 o 409 cuentan como enviada.
  Desde que sale el primer byte, **cualquier** error definitivo (incluido 401) deja «No
  sabemos si llegó tu respuesta», nunca «El PC canceló» ni «No se envió nada», conserva la
  decisión firmada y no permite responder otra. «El PC canceló la solicitud» queda solo para
  cuando desaparece sin haberse enviado nada.
- **Red y notificaciones:** si un buzón no respondió, se conservan en la lista las
  solicitudes vigentes ya vistas y nunca se dice «Nada por responder». Una notificación
  espera la consulta en curso y hace otra si hace falta; si no se pudo comprobar dice «No se
  pudo comprobar la solicitud. Revisa la conexión», no que venció. Desemparejar durante una
  consulta no repone sus solicitudes.

## Actualizar la app

La app avisa cuando hay una versión nueva y se actualiza con tu toque. Las versiones se publican solo en
`https://countersign.slimes.dev` (no en GitHub), así que la app consulta ese origen fijo; no lo toma de lo que escribas ni
de lo que lea de un PC.

- **Cuándo consulta:** al abrir la app y al volver a ella, como máximo cada 6 horas. «PC» → «Buscar actualizaciones» consulta
  al momento. Nunca lo hace el proceso de fondo de las notificaciones. La consulta es un `GET /countersign.json` sin cookies,
  identificadores ni parámetros, con 10 s de tiempo máximo. Si algo no cuadra (red, JSON, campos), no ofrece nada y no avisa.
- **El aviso:** «Hay una versión nueva (X.Y.Z)» en Solicitudes, con «Actualizar». Si lo cierras, no vuelve hasta que
  aparezca una versión más nueva; ajustes lo sigue mostrando.
- **Qué hace «Actualizar»:** descarga `/countersign.apk` a `cache/updates/` (se corta si pasa del tamaño publicado) y, antes de
  nada más, comprueba en este orden: tamaño exacto y SHA-256 de la ficha; que el APK sea `dev.slimes.countersign`, con el
  `versionCode` y la versión de la ficha y mayor que el instalado; y que su certificado (un solo firmante) tenga el SHA-256 de la
  ficha **y** sea el mismo de la app instalada. Cualquier diferencia borra el archivo y dice «La descarga no es una versión
  válida de Countersign». Si Android aún no deja instalar desde Countersign, lo explica y abre el ajuste «Permitir de esta
  fuente»; al volver hay que tocar «Instalar». El archivo se vuelve a comprobar justo antes de abrir el instalador de Android
  (por un `content://` de un `FileProvider` que solo expone `cache/updates/`), que es quien pide la confirmación final.
- **Restos:** las descargas parciales o viejas se borran al fallar y en el próximo arranque.
- Android también rechaza por su cuenta un APK firmado con otra llave, así que la comprobación de firma es una segunda barrera.
  La limitación de siempre sigue en pie ([AMENAZAS](../docs/AMENAZAS.md)): quien controle el dominio no puede instalar una app con
  otra firma, pero sí podría dejar de publicar versiones nuevas.

## Tipografías

Roboto (Regular, Medium, Bold) y Roboto Mono (Regular, Bold) están incluidas como archivos
locales en `assets/fonts/`, con sus licencias `LICENSE-Roboto.txt` y
`LICENSE-RobotoMono.txt`. La app no descarga fuentes en tiempo de ejecución.

## Push opcional (FCM)

Sin `google-services.json`. La app usa `firebase_messaging` inicializado con valores de
compilación:

```sh
flutter build apk --release \
  --dart-define=CSIGN_FCM_API_KEY=valor-falso \
  --dart-define=CSIGN_FCM_APP_ID=valor-falso \
  --dart-define=CSIGN_FCM_SENDER_ID=valor-falso \
  --dart-define=CSIGN_FCM_PROJECT_ID=valor-falso
```

Si falta alguno, la app compila y funciona sin push (`NoopPushService`). El mensaje de datos
solo contiene `m` e `id`; la notificación local dice únicamente «Tienes una solicitud
pendiente» y al tocarla abre la solicitud.

## Estructura

- `lib/protocol/`: codificación estricta, LP, claves, QR, `inputs`, apertura/creación de
  solicitudes y respuestas con lista de valores, `AnsweredIds`.
- `lib/services/`: canal Kotlin de seguridad, cliente HTTP del Worker, push y `update_service.dart` (ficha de versión).
- `lib/state/`: estado guardado cifrado (emparejamientos activos y pendientes, credenciales)
  y `AppController`.
- `lib/ui/`: tema único (`theme.dart`), navegación (`shell.dart`) y pantallas Solicitudes,
  Solicitud, Credenciales, PC y Emparejar, más estados reutilizables.
- `android/app/src/main/kotlin/dev/slimes/countersign/`: `HardwareKeyStore.kt`
  (`phSig` y clave de credenciales), `SecureStore.kt`, `SecurityChannel.kt`, `MainActivity.kt`,
  `UpdateChannel.kt` y `UpdateVerifier.kt` (descarga y verificación de actualizaciones).
- `test/`: vectores de `../protocolo/vectores.json` (incluido `pairing`), rechazos, texto
  no confiable, controlador con credenciales y emparejamiento pendiente, pantallas con
  cliente y firma simulados, desbordes al 200 % y pruebas golden.
