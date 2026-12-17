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
dart format --output=none --set-exit-if-changed lib test
flutter analyze
flutter test
flutter build apk --debug
flutter build apk --release
```

Las capturas de las pantallas (claro, oscuro y texto al 200 %) se generan con las pruebas
golden en `test/goldens/` usando las fuentes locales. Para regenerarlas:

```sh
flutter test --update-goldens test/golden_test.dart
```

La compilación release firma con la clave de depuración **solo** si falta
`android/key.properties`, mostrando un aviso en la salida. Para firmar en serio, crea
`android/key.properties` con `storeFile`, `storePassword`, `keyAlias` y `keyPassword`
(no lo subas al repositorio).

## Seguridad

- La clave `phSig` (EC P-256, propósito SIGN, SHA-256) vive en Android Keystore, exige
  biometría fuerte en cada uso (`AUTH_BIOMETRIC_STRONG`, timeout 0), se invalida al cambiar
  la huella, prefiere StrongBox y cae a TEE solo si falla. Se comprueba
  `KeyInfo.securityLevel`; una clave solo de software nunca se acepta para emparejar.
- Las aprobaciones usan una sola huella en el orden del protocolo: `initSign` →
  `BiometricPrompt` con `CryptoObject(Signature)` → descifrar credenciales si hace falta →
  cifrar la respuesta → `update` y `sign`. El diálogo muestra un resumen de lo aprobado.
  Rechazar no pide huella ni espera a ver el comando.
- Las credenciales guardadas viven por emparejamiento en el estado cifrado con AES-GCM, y
  sus valores se cifran además con una clave AES-256-GCM propia de Android Keystore, no
  exportable, con `setUserAuthenticationParameters(10, AUTH_BIOMETRIC_STRONG)` e
  invalidación al cambiar las huellas. Guardar, reemplazar, renombrar y usar exigen huella
  (si el descifrado pide autenticación de nuevo se muestra una segunda huella; nunca se
  relaja la clave). Desemparejar borra las credenciales del PC y, al quedar sin PCs, las
  llaves. Los valores nunca se muestran después de guardados.
- `S`, los emparejamientos, credenciales cifradas y los `id` respondidos se guardan con una
  clave AES-GCM de Android Keystore. `allowBackup="false"` y las reglas de copia excluyen
  todo.
- Toda la app usa `FLAG_SECURE` y oculta superposiciones (`HIDE_OVERLAY_WINDOWS` en Android
  12+). Los campos `secret` están ocultos, sin autocorrección, sugerencias, autocompletado ni
  aprendizaje del teclado, con botón de mostrar mientras se mantiene pulsado. Lo escrito se
  conserva hasta 60 s fuera de la app (perder el foco, como el diálogo de huella, no borra
  nada); `detached`, vencer, responder o salir de la pantalla lo borran de inmediato. Los
  buffers de una aprobación en curso los limpia solo quien la lanzó. El interruptor de
  guardar indica el nombre («Guardar como …» o «Reemplazar … guardada») y empieza apagado.
  Las credenciales recuerdan su tipo (`secret` o `text`); una `secret` nunca se ofrece ni se
  acepta en un campo `text`.
- Solo HTTPS; en builds debug también se permite `http://localhost` y `http://127.0.0.1`
  (validado en Dart y en `network_security_config`).
- El protocolo está en `lib/protocol/` en Dart puro (`cryptography` para X25519, Ed25519,
  HKDF, AES-GCM y HMAC; `pointycastle` solo para verificar firmas P-256 DER en vectores y en
  la comprobación de respuestas). Los rechazos fallan cerrado, se validan las reglas de
  `inputs`, se rechaza U+0000 en valores y los `id` respondidos se recuerdan hasta que vencen.
- Si falla la red, vence el tiempo, o el Worker responde 429 o 5xx al responder, se conserva
  y reenvía la misma respuesta firmada con espera creciente hasta que venza; un 204 o 409
  del reenvío cuenta como enviada. Un 404 o una solicitud que desaparece de un refresh
  correcto, sin reintentos inciertos, se muestra como «El PC canceló la solicitud». Si ya
  hubo un envío sin confirmar y luego llega 404, 410, un error definitivo (como 401) o vence
  el plazo, se muestra «No sabemos si llegó tu respuesta» y se aplica igual lo que la
  persona autorizó (guardar la credencial y registrar el uso). Un fallo al leer el estado
  guardado bloquea escrituras y emparejamiento hasta reintentar; un estado dañado se puede
  borrar con confirmación.
- Todo texto ajeno se escapa con `escapeUntrusted`: controles y bidireccionales se ven como
  `[U+XXXX]`, y los caracteres invisibles del comando se señalan indicando el argumento.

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
- `lib/state/`: estado guardado cifrado (emparejamientos y credenciales) y `AppController`.
- `lib/ui/`: tema único (`theme.dart`), navegación (`shell.dart`) y pantallas Solicitudes,
  Solicitud, Credenciales, PC y Emparejar, más estados reutilizables.
- `android/app/src/main/kotlin/dev/oxakromax/vistobueno/`: `HardwareKeyStore.kt`
  (`phSig` y clave de credenciales), `SecureStore.kt`, `SecurityChannel.kt`, `MainActivity.kt`.
- `test/`: vectores de `../protocolo/vectores.json`, rechazos, texto no confiable,
  controlador con credenciales, pantallas con cliente y firma simulados, desbordes al 200 %
  y pruebas golden.
