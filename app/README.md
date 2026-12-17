# vistobueno (Android)

Celular de [vistobueno](../docs/PROTOCOLO.md): escanea el QR del PC, recibe solicitudes con
campos (`secret` o `text`, de 0 a 8) o aprobaciones simples y las responde con huella. El
diseño aprobado está en [../docs/DISENO.md](../docs/DISENO.md); la app usa Material 3 con los
colores y medidas de `lib/ui/theme.dart`, claro y oscuro según el sistema.

## Compilar y probar

Usa Flutter, el SDK de Android y JDK 21 del entorno (sin cambiar la configuración global):

```sh
export PATH=/home/oxa/development/flutter/bin:$PATH
export ANDROID_SDK_ROOT=/home/oxa/Android/Sdk
export ANDROID_HOME=/home/oxa/Android/Sdk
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
`android/key.properties`; nunca se firma con la llave de depuración. Para firmar en serio,
crea `android/key.properties` con `storeFile`, `storePassword`, `keyAlias` y `keyPassword`
(no lo subas al repositorio).

## Seguridad y comportamiento

- **Emparejamiento nuevo:** el QR trae `{v,u,m,k,c}` (buzón, URL, `S` y el compromiso `C`
  del PC). La app crea `phSig` si no existe y un par X25519 efímero, sube la oferta firmada
  con `kPair` y consulta la revelación cada 2 s hasta que vence. Verifica `C` en tiempo
  constante antes de aceptar el nombre del PC, deriva `R` y el código de 6 dígitos, y
  descarta `S`, `kPair`, el efímero y el nonce. Guarda `R`, nunca el secreto del QR. Un
  compromiso distinto muestra un error claro y borra el buzón y lo creado. El nombre del
  celular se adapta al contrato (1 a 64 caracteres imprimibles).
- **Emparejamiento sin confirmar:** al derivar el código queda como pendiente, no como PC
  activo. Al volver a la app aparece como «sin confirmar» en Inicio y en PC, con las
  opciones «Comprobar» y «Borrar». «Ya lo escribí» consulta las solicitudes con `phoneToken`:
  200 confirma y pasa a activo; 401 muestra «El PC todavía no confirma. Revisa que
  escribiste el código». Borrar antes de confirmar usa `pairToken`; desemparejar un PC
  activo usa `phoneToken`.
- **Keystore:** `phSig` EC P-256 vive en Android Keystore con protección hardware
  (StrongBox o TEE), biometría fuerte en cada uso (`timeout 0`) e invalidación al cambiar
  huellas. Solo `KeyPermanentlyInvalidatedException` (directa o como causa) significa
  «huellas cambiadas». Alias ausente, `UnrecoverableKeyException` u otros errores son «no
  disponible»: se reintenta sin borrar nada. Agregar un segundo PC reutiliza la llave
  existente y nunca la reemplaza. Volver a emparejar explica qué emparejamientos y
  credenciales se perderán y pide confirmación antes de borrar. Si el estado de los
  fragmentos está guardado (`isStateSaved`), el diálogo de huella no se abre y responde
  `cancelled`, dejando todo listo para reintentar.
- **Aprobación:** una sola huella en el orden del protocolo: `initSign` →
  `BiometricPrompt` con `CryptoObject(Signature)` → descifrar credenciales → cifrar la
  respuesta → `update` y `sign`. El diálogo muestra primero el PC emparejado y el comando;
  el motivo no aparece ahí. Rechazar no pide huella ni espera a ver el comando. Si ya hay una
  respuesta en camino (`isResponsePending`), Aprobar, Rechazar y los campos quedan
  bloqueados. Un 409 solo confirma la decisión si esa es la única que se firmó para la
  solicitud.
- **Credenciales guardadas:** viven por emparejamiento en el estado cifrado con AES-GCM y
  sus valores con una clave AES-256-GCM propia de Android Keystore, no exportable, con
  `setUserAuthenticationParameters(10, AUTH_BIOMETRIC_STRONG)` e invalidación al cambiar
  huellas. La lista y el formulario de reemplazo muestran y permiten cambiar el tipo
  (`secret` o `text`); pasar a «dato visible» exige escribir un valor nuevo. Una credencial
  `secret` nunca se ofrece ni se acepta en un campo `text`. Los valores nunca se muestran
  después de guardados. Guardar, reemplazar, renombrar y usar exigen huella; desemparejar
  borra las credenciales del PC y, si no quedan PCs ni pendientes, las llaves. Si falla la
  escritura local al desemparejar, se avisa y no se da por borrado.
- **Estado guardado:** los emparejamientos activos, pendientes, credenciales cifradas y los
  `id` respondidos se guardan con una clave AES-GCM de Android Keystore.
  `allowBackup="false"` y las reglas de copia excluyen todo. Un fallo de lectura bloquea
  escrituras y emparejamiento hasta reintentar; un estado dañado se puede borrar con
  confirmación.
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
  bidireccionales, U+FFFD, U+0338, U+FFF0–U+FFF8, U+1BCA0–U+1BCA3, U+1D159,
  U+1D173–U+1D17A, U+13430–U+1343F, invisibles y espacios no ASCII se ven como `[U+XXXX]`.
  Se avisa si el comando, la carpeta o el solicitante tienen letras no latinas; las tildes,
  la ñ y los emojis comunes no alarman en el motivo. El protocolo descarta solicitudes con
  surrogates sueltos.
- **Transporte y protocolo:** solo HTTPS; en builds debug también se permite
  `http://localhost` y `http://127.0.0.1` (validado en Dart y en
  `network_security_config`). El protocolo está en `lib/protocol/` en Dart puro
  (`cryptography` para X25519, Ed25519, HKDF, AES-GCM y HMAC; `pointycastle` solo para
  verificar firmas P-256 DER en vectores y respuestas). La lectura de respuestas HTTP se
  corta en cuanto supera 512 KiB, sin cargar todo en memoria.
- **Envío incierto:** si falla la red, vence el tiempo, o el Worker responde 429 o 5xx al
  responder, se conserva y reenvía la misma respuesta firmada con espera creciente hasta
  que venza; un 204 o 409 del reenvío cuenta como enviada. Un 404 o 410 en el primer envío
  (o tras un envío sin confirmar), un error definitivo o el vencimiento tras un envío sin
  confirmar muestran «No sabemos si llegó tu respuesta», nunca «El PC canceló» ni «No se
  envió nada», y aplican igual lo autorizado (guardar credencial y registrar uso). «El PC
  canceló la solicitud» queda solo para cuando desaparece sin haberse enviado nada.

## Tipografías

Roboto (Regular, Medium, Bold) y Roboto Mono (Regular, Bold) están incluidas como archivos
locales en `assets/fonts/`, con sus licencias `LICENSE-Roboto.txt` y
`LICENSE-RobotoMono.txt`. La app no descarga fuentes en tiempo de ejecución.

## Push opcional (FCM)

Sin `google-services.json`. La app usa `firebase_messaging` inicializado con valores de
compilación:

```sh
flutter build apk --release \
  --dart-define=VB_FCM_API_KEY=valor-falso \
  --dart-define=VB_FCM_APP_ID=valor-falso \
  --dart-define=VB_FCM_SENDER_ID=valor-falso \
  --dart-define=VB_FCM_PROJECT_ID=valor-falso
```

Si falta alguno, la app compila y funciona sin push (`NoopPushService`). El mensaje de datos
solo contiene `m` e `id`; la notificación local dice únicamente «Tienes una solicitud
pendiente» y al tocarla abre la solicitud.

## Estructura

- `lib/protocol/`: codificación estricta, LP, claves, QR, `inputs`, apertura/creación de
  solicitudes y respuestas con lista de valores, `AnsweredIds`.
- `lib/services/`: canal Kotlin de seguridad, cliente HTTP del Worker, push.
- `lib/state/`: estado guardado cifrado (emparejamientos activos y pendientes, credenciales)
  y `AppController`.
- `lib/ui/`: tema único (`theme.dart`), navegación (`shell.dart`) y pantallas Solicitudes,
  Solicitud, Credenciales, PC y Emparejar, más estados reutilizables.
- `android/app/src/main/kotlin/dev/oxakromax/vistobueno/`: `HardwareKeyStore.kt`
  (`phSig` y clave de credenciales), `SecureStore.kt`, `SecurityChannel.kt`, `MainActivity.kt`.
- `test/`: vectores de `../protocolo/vectores.json` (incluido `pairing`), rechazos, texto
  no confiable, controlador con credenciales y emparejamiento pendiente, pantallas con
  cliente y firma simulados, desbordes al 200 % y pruebas golden.
