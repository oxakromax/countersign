# Modelo de amenazas

**Protege de:** secretos que terminan en chats, historiales o repos; un Worker, una cuenta de Cloudflare o un
servicio de push que lean, alteren o reenvíen datos; reutilizar aprobaciones viejas; aprobar sin biometría.

**No protege de:**
- Un proceso malicioso con tu mismo usuario en el PC: puede leer el entorno del comando o usar el Secret Service.
- El comando que recibe el secreto. La CLI tapa el valor exacto en su salida, pero un comando puede codificarlo.
- Un celular comprometido con root.
- El Worker puede negar el servicio u observar horarios y tamaños.

**Credenciales guardadas:** un agente engañado puede pedir una credencial válida para un comando dañino. Por eso cada
uso muestra el comando exacto, exige huella y advierte si el programa es nuevo para esa credencial. Perder el celular
significa perder las credenciales guardadas, no exponerlas.

**Regla para `sudo` (etapa 2):** la clave pública del celular vive en un archivo de root, y la solicitud y la
verificación ocurren en el helper de root. Nunca se confía en un "aprobado" que informe un proceso del usuario.
