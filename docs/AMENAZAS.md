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
  espera, `csign` no lo ejecuta, pero no vigila los scripts ni los archivos que el programa lea. Aprobar `bash x.sh` o
  `./deploy.sh` es confiar en lo que haya ahí en ese momento.
- **El aviso de programa nuevo** solo mira el ejecutable. Si ya aprobaste `bash` o `node` con una credencial, no avisará
  cuando ejecuten otra cosa.
- **`PATH` y el resto del entorno.** `csign` quita las variables más peligrosas, pero el comando hereda las demás del agente.
- **Quién pide.** El nombre del solicitante es una pista que cualquier proceso puede imitar. La app lo muestra como dicho por el
  PC. Lo verificado es desde qué PC emparejado llega.
- **FCM.** Google ve el buzón, el ID y la hora de cada aviso, y pasa cifrados los cambios de la bóveda. Quien controle la cuenta de Firebase puede mostrar una
  notificación con cualquier texto, pero no crear una solicitud.

**Emparejamiento:** quien vea el QR durante los 5 minutos puede estorbar, pero no quedar emparejado: para eso el código que
muestra tu celular tendría que coincidir por azar (1 en un millón por intento). Terminado el emparejamiento, el QR no sirve.
El celular sabe que el PC confirmó porque lo dice el Worker. Si miente, la app muestra un PC emparejado que no funciona, pero
el Worker no obtiene ninguna llave.

**Alta abierta:** cualquiera puede crear un buzón, sin cuenta ni token. Un buzón ajeno no da acceso al tuyo: cada uno tiene
sus propios tokens, y los IDs son de 128 bits al azar. El riesgo es que abusen del servicio. El Worker no puede comprobar que
lo que guarda esté cifrado, y como el alta es abierta, cualquiera puede emparejarse consigo mismo y usar un buzón propio como
almacén o correo, dentro de los topes de abajo; el arreglo futuro es exigir Android Key Attestation al emparejar.

Los topes, para que un buzón propio cueste poco:

- **Por buzón:** 60 peticiones por minuto de cada lado, contadas en memoria, sin escribir; 10 solicitudes guardadas y 1,5 MiB
  entre solicitudes y respuestas; 40 cambios de la bóveda por sentido y 256 KiB entre los dos, que se borran a los 30 días si
  nadie los confirma; 30 minutos de espera larga y 300 avisos de FCM por día. El `pushToken` solo puede ser un token de FCM.
- **Globales:** 6 horas de espera larga por día entre todos los buzones, y 300 buzones nuevos por día (10 por minuto).
- **Por IP:** 30 buzones nuevos por día y 10 por minuto (en IPv6, por red /48). Solo cuenta un buzón que se crea.
- La API solo responde por https, y el buzón sin terminar de emparejar se borra solo.

Esos topes frenan a un curioso, **no un ataque dedicado**:

- Agotar el tope global de buzones nuevos deja a otros sin emparejar hasta el día siguiente.
- Agotar las 6 horas de espera del día hace que los PC consulten cada pocos segundos en vez de esperar: funciona, pero gasta
  más peticiones.
- Toda petición a la dirección cuenta para la cuota diaria de la cuenta de Cloudflare, aunque el Worker la rechace. Con
  suficientes peticiones, o muchos buzones propios esperando, alguien puede agotarla y dejar **sin servicio a todos, también a
  los ya emparejados**, hasta que se renueve. No expone secretos ni aprueba nada: las solicitudes fallan o vencen.

Quien opere un Worker público debería poner una alerta de uso y una regla de límite en el firewall (WAF) de su zona, que
corta antes de gastar la cuota. Por eso el Worker no publica la dirección `workers.dev`, que se saltaría esas reglas. Quien
no quiera depender del público puede usar el suyo: `csign emparejar --url`, o la variable `CSIGN_WORKER_URL` para el agente y
la app de escritorio.

**Instalar la app:** la página de descarga y el APK salen del mismo Worker. Quien controle el dominio o la cuenta de
Cloudflare puede ofrecer una app falsa a quien instale **por primera vez**; la huella del certificado que muestra la página
no protege de eso, porque cambiaría junto con ella. Compárala con la publicada en el repositorio. Las actualizaciones sí
están protegidas: Android rechaza un APK firmado con otra llave, y la app, antes de abrir el instalador, comprueba el tamaño y el
SHA-256 de la ficha, el paquete, la versión y que el certificado sea el de la ficha y el de la app instalada (ver
[`app/README.md`](../app/README.md#actualizar-la-app)). Quien controle el dominio solo podría dejar de publicar versiones nuevas.

**Instalar `csign`:** `install.sh` e `install.ps1` comprueban el SHA-256 del programa, pero esa huella sale del mismo Worker:
detecta una descarga dañada, no a quien controle el dominio o la cuenta de Cloudflare. A diferencia del APK, el programa no
lleva firma, así que esto vale también para las actualizaciones. Quien no quiera confiar en el dominio puede compilarlo desde
el repositorio.

**Scripts `.bat` y `.cmd` en Windows:** Windows los ejecuta con `cmd.exe`, que interpreta caracteres especiales incluso entre
comillas. `csign` rechaza esos argumentos antes de pedir nada, porque se ejecutaría algo distinto de lo que muestra el celular.

**Credenciales guardadas:** un agente engañado puede pedir una credencial válida para un comando dañino. Por eso cada
uso muestra el comando exacto, exige huella y advierte si el programa es nuevo para esa credencial. Perder el celular
significa perder las credenciales guardadas, no exponerlas.

**Entrega automática (v2):** quitas la huella para las credenciales con regla vigente, por decisión tuya. Mientras dure la
regla, un agente engañado obtiene esa credencial para **cualquier** comando sin que nadie lo vea antes; solo te enteras por
el aviso posterior, que queda 8 h en la bandeja del celular. `phAuto` no pide huella: cualquier código que corra como la app en el celular puede firmar con ella. El
PC limita el daño: no acepta `ES256A` sin campos ni con campos que no sean credenciales guardadas, así que nunca aprueba
"a secas" un comando. Quitar las reglas deja de responder de inmediato en el celular; el PC olvida `phAuto` en la siguiente
aprobación con huella.

**Recordar en el PC y bóveda del escritorio:** mientras un valor está recordado o la bóveda está abierta, cualquier proceso con
tu usuario puede pedirlos al agente (igual que ya puede leer el Secret Service). El agente escucha solo en un socket de tu
usuario (0600, se verifica el UID del otro lado) y guarda los valores en memoria, nunca en disco. La bóveda en disco solo es
tan fuerte como el PIN: con el archivo y un PIN corto, se puede adivinar sin límite fuera del PC.

La app de escritorio usa el mismo socket y el mismo control de UID. Las conexiones `watch` solo reciben metadatos
(nombres, motivo, comando y estado), nunca valores. Cualquier proceso con tu usuario puede abrir una conexión `watch` y
hacer de app de escritorio: mientras la bóveda está abierta, puede mandar `gui_decide` aprobando una solicitud pendiente
con valores escritos o de la bóveda sin que nadie haga clic, y `csign` ejecutaría el comando con esos valores. Por eso la
bóveda abierta equivale a confiar en los procesos de tu usuario, y aprobar con la bóveda cerrada siempre falla. Los
valores solo viajan en `gui_decide` y en la respuesta a `csign`; el agente no los incluye en eventos ni errores y los borra
de memoria cuando puede.

Emparejar desde la app de escritorio usa una conexión propia, la única que recibe el QR. Un proceso con tu usuario puede
iniciar un emparejamiento si el PC no tiene ninguno, igual que puede ejecutar `csign emparejar`; no puede reemplazar el que
ya existe sin desemparejar antes.

**Bóvedas sincronizadas:** los valores viajan cifrados a una clave que solo abre la bóveda del otro lado. El Worker y Google ven
cuándo hay cambios y su tamaño aproximado, no nombres ni valores; pueden demorarlos o descartarlos, pero no alterarlos,
inventarlos ni repetirlos. Además:

- Lo que marcas con «Tener también en este PC» queda protegido en el PC por el PIN de la bóveda, no por tu huella, y con la
  bóveda abierta cualquier proceso con tu usuario puede pedirlo.
- Un proceso con tu usuario puede agregar, cambiar o borrar entradas de la bóveda abierta, y eso llega al celular sin pedirte
  nada: se guarda sellado (el valor sigue cifrado a la clave del celular y solo se abre con tu huella) y reemplaza el nombre.
  El valor que tenías en el celular, si era distinto, y lo borrado quedan 30 días en «Quitadas por el PC» para recuperarlos.
  Lo cambiado se usaría la próxima vez que apruebes una solicitud que lo pida, así que revisa la solicitud como siempre.
- El celular confía en la primera bóveda que aceptas. Un proceso que lea el llavero del PC podría presentarse antes que la
  verdadera: recibiría lo que marques después, no lo que ya tenías. Cuando la verdadera se presente, el celular avisa que la
  bóveda cambió. Activa la sincronización solo si acabas de abrir la bóveda en el PC.
- El celular no sincroniza entre PC: cada emparejamiento tiene sus credenciales.
- El celular le dice al PC emparejado qué credenciales tiene (nombre y tipo, nunca el valor) y cuáles tienen una regla
  automática y hasta cuándo, para que `csign credenciales` se lo muestre a los agentes. Viaja cifrado como el resto, el
  Worker y Google no lo ven, y el PC lo guarda en la bóveda cifrada. Un proceso con tu usuario y la bóveda abierta puede
  leerlo; el resto de lo que ya podía hacer con la bóveda abierta no cambia. Saber que existe una regla automática no
  da el valor ni la aprueba por sí solo.

**Regla para `sudo` (`root-lease`):** la clave pública del celular vive en un archivo de root. El helper de root define el motivo
y el comando, y verifica él mismo la firma `ES256` sobre los bytes exactos de la solicitud, su contenido, su vigencia y que no se
repita. `csign aprobar --comprobante` solo transporta los mensajes, como el usuario: nunca se confía en un "aprobado" que informe un
proceso del usuario. No valen `ES256A` ni el escritorio. Un proceso con tu usuario sí puede pedir root y elegir el nombre del
solicitante que ves: si no esperabas la solicitud, recházala.
