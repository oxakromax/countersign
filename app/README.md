# vistobueno (Android)

Celular de [vistobueno](../docs/PROTOCOLO.md): escanea el QR del PC, recibe solicitudes de
secreto o aprobación y las responde con huella. Hecho con Flutter y Material 3 (claro y oscuro).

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

La compilación release firma con la clave de depuración **solo** si falta
`android/key.properties`, mostrando un aviso en la salida. Para firmar en serio, crea
`android/key.properties` con `storeFile`, `storePassword`, `keyAlias` y `keyPassword`
(no lo subas al repositorio).

## Seguridad

- La clave `phSig` (EC P-256, propósito SIGN, SHA-256) vive en Android Keystore, exige
  biometría fuerte en cada uso (`AUTH_BIOMETRIC_STRONG`, timeout 0), se invalida al cambiar
  la huella, prefiere StrongBox y cae a TEE solo si falla. Se comprueba
  `KeyInfo.securityLevel`; una clave solo de software nunca se acepta para emparejar.
- Las aprobaciones se firman con `BiometricPrompt(CryptoObject(Signature))`; el diálogo
  muestra un resumen de lo que se aprueba. Rechazar no pide huella. No existe una ruta de
  aprobación sin biometría.
- `S` y los datos del emparejamiento se guardan cifrados con AES-GCM usando una clave no
  exportable de Android Keystore. `allowBackup="false"` y las reglas de copia excluyen todo.
- Toda la app usa `FLAG_SECURE`. El campo del secreto está oculto, sin autocorrección,
  sugerencias, autocompletado ni aprendizaje del teclado; se limpia (junto con los buffers)
  al enviar, cancelar, vencer o pasar a segundo plano.
- Solo HTTPS; en builds debug también se permite `http://localhost` y `http://127.0.0.1`
  (validado en Dart y en `network_security_config`).
- El protocolo está en `lib/protocol/` en Dart puro (`cryptography` para X25519, Ed25519,
  HKDF, AES-GCM y HMAC; `pointycastle` solo para verificar firmas P-256 DER en vectores y en
  la comprobación de respuestas). Los rechazos fallan cerrado y los `id` respondidos se
  recuerdan hasta que vencen.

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

- `lib/protocol/`: codificación estricta, LP, claves, QR, apertura/creación de solicitudes
  y respuestas, `AnsweredIds`.
- `lib/services/`: canal Kotlin de seguridad, cliente HTTP del Worker, push.
- `lib/state/`: estado guardado cifrado y `AppController`.
- `lib/ui/`: pantallas Emparejar, Inicio, Solicitud y Ajustes.
- `android/app/src/main/kotlin/dev/oxakromax/vistobueno/`: `HardwareKeyStore.kt`,
  `SecureStore.kt`, `SecurityChannel.kt`, `MainActivity.kt`.
- `test/`: vectores de `../protocolo/vectores.json`, rechazos, texto no confiable,
  controlador y pantallas con cliente y firma simulados.
