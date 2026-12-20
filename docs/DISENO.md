# Diseño de la app countersign

Dirección aprobada el 17 de diciembre de 2026. Maqueta: [`diseno/pantallas.html`](diseno/pantallas.html) (tema claro y oscuro,
texto al 100, 150 y 200 %). Si la maqueta y `PROTOCOLO.md` difieren, manda el protocolo; si la maqueta y las reglas de abajo difieren, mandan las reglas.

App Android (Flutter, Material 3) para una sola persona. Un agente de IA en su PC pide datos o permiso; la persona
responde desde el celular con su huella. Se usa de pie, con una mano y en pocos segundos, a menudo desde una notificación.

**La pregunta que cada pantalla debe responder:** ¿quién pide qué, para ejecutar qué, y es seguro aprobarlo?

## Principios
- El comando y el motivo pesan más que la marca. Es una herramienta de confianza, no una app de consumo.
- Rechazar es siempre tan fácil como aprobar. Aprobar nunca parece automático ni urgente.
- El motivo lo escribe el agente: se presenta como dicho por él, no como un hecho verificado por la app.
- Nada de candados, escudos ni verde "seguro" que prometan más de lo que la app puede garantizar.
- Español de Chile, claro y breve. Tuteo.

## Pantallas (412 × 915, claro y oscuro)
1. **Inicio** con dos solicitudes pendientes y cuenta regresiva; y el estado vacío.
2. **Solicitud con un secreto:** Claude, en `oxa-pc`, pide `NPM_TOKEN` ("Token de npm") para `/usr/bin/npm publish --access public`
   en `~/Documentos/Github/demo`. Motivo: "publicar la versión 1.2.0". Vence en 4:32.
3. **Solicitud con tres campos:** un secreto que usa la credencial guardada `aws-clave`, un secreto nuevo con "Guardar en este
   celular" apagado y un texto visible ("Región"). Un solo botón responde todo.
4. **Aprobación simple**, sin campos ni comando: "¿Borro la rama feature/vieja?".
5. **Advertencia:** la credencial `npm-publicar` nunca se ha usado con `/usr/bin/curl`. Debe frenar sin bloquear.
6. **Comando largo** con muchos argumentos y un carácter invisible señalado.
7. **Credenciales guardadas:** lista con nombre, fecha y último uso. Los valores nunca se muestran.
8. **Emparejar:** código de 6 dígitos para escribirlo en el PC.
9. **Estados:** aprobada, rechazada, vencida mientras escribías, sin conexión y huellas cambiadas (hay que volver a emparejar).

## Restricciones
- Objetivos táctiles de 48 dp o más, contraste AA, texto al 200 % sin cortes y orden correcto para TalkBack.
- El estado nunca depende solo del color. Los comandos van en tipografía monoespaciada.
- Los botones Aprobar y Rechazar quedan al alcance del pulgar y no cambian de lugar entre pantallas.
- El diálogo de huella es el del sistema: no se dibuja uno propio.

## Reglas de comportamiento
- **Motivo:** título de la solicitud, con "Motivo escrito por <solicitante>, sin verificar" debajo.
- **Comando:** ejecutable en negrita y un argumento por línea, completo, sin recortar ni unir. Carpeta absoluta al pie. Los
  caracteres invisibles se muestran como `[U+XXXX]` y un aviso arriba dice en qué argumento están.
- **Aprobar se activa** cuando el comando completo se vio en pantalla (si cabe, de inmediato) y todos los campos tienen valor.
  Mientras tanto, el texto sobre los botones dice qué falta. Cambiar el tamaño del texto o girar no reinicia lo ya visto.
- **Credencial guardada:** si el par (programa, campo) ya se aprobó antes, viene elegida. Si es nuevo, aparece el aviso y **nada
  viene elegido**: la persona escoge "Usar <credencial> con <programa>" o "Escribir otro valor".
- **Sin comando:** se explica que la app no puede comprobar qué hará el agente después.
- **Rechazar** tiene el mismo tamaño que Aprobar, no pide huella ni confirmación y nunca espera a que se vea el comando.
- **Emparejar:** tras leer el QR dice "Conectando con el PC…" y luego muestra el código con "Escribe este código en el PC". Hay
  dos salidas: "Cancelar" (borra el buzón y lo creado) y "Ya lo escribí", que comprueba si el PC confirmó. Si todavía no, lo
  dice y deja seguir en la pantalla; solo vuelve al inicio cuando el PC confirmó.
- **De qué PC viene:** la lista, la solicitud, el diálogo de huella y las pantallas finales muestran el nombre del PC emparejado,
  que está verificado. El solicitante aparece como dicho por ese PC ("dice ser claude"). Si la solicitud declara otro equipo,
  se avisa.
- **Diálogo de huella:** título "Aprobar en <PC>", el comando como subtítulo y, debajo, la acción y quién dice ser. El motivo no
  aparece ahí: es texto libre y podría imitar un comando.
- **Muchos datos pendientes:** sobre los botones va solo la cantidad cuando falta más de uno. Los botones nunca salen de la pantalla.
- **Texto engañoso:** además de los invisibles, se avisa si el comando, la carpeta o el solicitante tienen letras fuera del
  alfabeto latino común (ASCII y U+00C0–U+017F), y se marcan las tachaduras combinadas y las barras que imitan a `/`.
- **Después de aprobar:** "Tu respuesta se envió". La app no sabe si el comando funcionó y no lo insinúa.
- **Al vencer:** se borra lo escrito y se dice que no se envió nada.
- **Salir un momento:** lo escrito se conserva hasta 60 s fuera de la app, para poder copiar otro valor del gestor de
  contraseñas. Perder el foco (diálogo de huella, panel de avisos) no borra nada.
- **Guardar:** el interruptor dice con qué nombre se guarda ("Guardar como npm-publicar") o que reemplaza la existente. Se guarda
  antes de enviar la respuesta. Si no se puede guardar, no se envía nada y se dice.
- **Memoria de la respuesta:** antes de enviar se guarda qué se respondió. Si Android cierra la app a mitad del envío, al volver
  esa solicitud aparece como "No sabemos si llegó tu respuesta" y no se puede contestar otra cosa.
- **Envío sin confirmar:** si la red falla al responder, se reenvía la misma respuesta hasta que venza. Mientras tanto se
  dice que no se sabe si llegó; no se pide otra huella. Cuenta como sin confirmar todo fallo que no sea una respuesta
  definitiva del Worker: sin red, tiempo agotado, 429 y 5xx. Desde que sale el primer envío, ninguna respuesta de error prueba
  que no llegó, tampoco un 401: el Worker no es de confianza. El PC borra la solicitud en cuanto lee la respuesta, así que
  un 404 o un vencimiento después de un envío sin confirmar no prueba que no llegara: la app dice "No sabemos si llegó tu
  respuesta" y manda a mirar el PC, nunca "El PC canceló" ni "No se envió nada".
- **Cancelada por el PC:** si la solicitud desaparece y no se envió nada, se dice así y no se invita a reintentar. Si pasa con el
  diálogo de huella abierto, el diálogo se cierra y no se firma ni se envía nada.
- **Huellas o llave perdidas:** si la llave ya no está y la huella sí funciona (por ejemplo, se quitó el bloqueo de pantalla),
  se ofrece volver a emparejar. Nada se borra sin confirmarlo.
- **No se pudo comprobar** es distinto de "venció" y de "no hay nada": sin conexión se conservan las solicitudes ya vistas, y una
  notificación que no se puede abrir lo dice así.
- **Sin conexión:** los botones quedan en su lugar, desactivados, con la razón.

## Colores

| Uso | Claro | Oscuro |
|---|---|---|
| Fondo / superficie | `#F7F7F5` / `#FFFFFF` | `#121317` / `#1C1E24` |
| Texto / secundario | `#1B1D22` / `#5A5E68` | `#ECEEF2` / `#A9ADB8` |
| Línea / borde de control | `#D3D4D1` / `#7B7F88` | `#363943` / `#858A96` |
| Principal / texto encima | `#27407A` / `#FFFFFF` | `#B3C5F5` / `#13234D` |
| Selección | `#E6EAF4` | `#27304A` |
| Aviso: fondo / texto / borde | `#FDEECB` / `#5C3D00` / `#A87400` | `#3D2E0C` / `#FFDF9A` / `#D09B2C` |

Roboto y Roboto Mono incluidas en la app, sin descargarlas en tiempo de ejecución. Cuerpo 16, motivo 24, secundario 14. Márgenes de
20, botones de 56 de alto, radios de 12 (campos), 16 (tarjetas) y 28 (botones).
