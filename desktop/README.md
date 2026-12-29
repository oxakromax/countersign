# Countersign para escritorio (Linux)

Cara de escritorio de `csign agente`: empareja el celular con un código QR,
muestra el estado del agente local, abre la bóveda con PIN, lista y administra
sus entradas y permite aprobar o rechazar solicitudes de este PC. Vive en la bandeja del sistema; cerrar la ventana la
esconde y «Salir» termina la app.

## Ejecutar en desarrollo

```sh
~/development/flutter/bin/flutter run -d linux
# o solo en la bandeja:
~/development/flutter/bin/flutter run -d linux -- --oculta
```

## Instalar

```sh
./instalar.sh
```

Compila en release, copia el paquete a `~/.local/share/countersign/escritorio/`
e instala el acceso en el menú y el inicio automático (`--oculta`).

## Pruebas

```sh
~/development/flutter/bin/flutter analyze
~/development/flutter/bin/flutter test
```

La app no guarda PIN ni valores en disco; solo habla con el socket Unix de
`csign agente` (`$XDG_RUNTIME_DIR/countersign/agente.sock`).

## Capturas (goldens)

`test/golden_test.dart` guarda capturas de la ventana (1100x720, o 558x820, 600x720 y 760x720 para las estrechas; claro, oscuro y
algunas con texto al 200 %) en `test/goldens/`, con datos de ejemplo y reloj fijo.
Para revisar la estética basta abrir esas imágenes. Tras un cambio de diseño
intencional, regenéralas con:

    flutter test --update-goldens test/golden_test.dart
