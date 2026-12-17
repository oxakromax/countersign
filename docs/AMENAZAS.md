# Modelo de amenazas

**Protege de:** secretos que terminan en chats, historiales o repos; un Worker, una cuenta de Cloudflare o un
servicio de push que lean, alteren o reenvíen datos; reutilizar aprobaciones viejas; aprobar sin biometría.

**No protege de:**
- Un proceso malicioso con tu mismo usuario en el PC: puede leer el entorno del comando o usar el Secret Service.
- El comando que recibe el secreto. La CLI tapa el valor exacto en su salida, pero un comando puede codificarlo.
- Un celular comprometido con root.
- El Worker puede negar el servicio, observar horarios y tamaños, y demorar una respuesta, siempre antes de que venza. Puede
  contestar "no existe" después de recibir una aprobación: por eso la app no afirma que no llegó.
- **Lo que hace el programa aprobado.** Se aprueba una ruta con argumentos, no su contenido. Si el ejecutable cambia durante la
  espera, `vb` no lo ejecuta, pero no vigila los scripts ni los archivos que el programa lea. Aprobar `bash x.sh` o
  `./deploy.sh` es confiar en lo que haya ahí en ese momento.
- **El aviso de programa nuevo** solo mira el ejecutable. Si ya aprobaste `bash` o `node` con una credencial, no avisará
  cuando ejecuten otra cosa.
- **`PATH` y el resto del entorno.** `vb` quita las variables más peligrosas, pero el comando hereda las demás del agente.
- **Quién pide.** El nombre del solicitante es una pista que cualquier proceso puede imitar. La app lo muestra como dicho por el
  PC. Lo verificado es desde qué PC emparejado llega.
- **FCM.** Google ve el buzón, el ID y la hora de cada aviso. Quien controle la cuenta de Firebase puede mostrar una
  notificación con cualquier texto, pero no crear una solicitud.

**Emparejamiento:** quien vea el QR durante los 5 minutos puede estorbar, pero no quedar emparejado: para eso el código que
muestra tu celular tendría que coincidir por azar (1 en un millón por intento). Terminado el emparejamiento, el QR no sirve.
El celular sabe que el PC confirmó porque lo dice el Worker. Si miente, la app muestra un PC emparejado que no funciona, pero
el Worker no obtiene ninguna llave.

**Credenciales guardadas:** un agente engañado puede pedir una credencial válida para un comando dañino. Por eso cada
uso muestra el comando exacto, exige huella y advierte si el programa es nuevo para esa credencial. Perder el celular
significa perder las credenciales guardadas, no exponerlas.

**Regla para `sudo` (etapa 2):** la clave pública del celular vive en un archivo de root, y la solicitud y la
verificación ocurren en el helper de root. Nunca se confía en un "aprobado" que informe un proceso del usuario.
