# Plan

Pedir secretos y aprobaciones desde el PC y responderlos en el celular con huella.

## Piezas
- `worker/`: TypeScript, Cloudflare Workers, un Durable Object con SQLite por buzón.
- `cli/`: Go, binario `csign`.
- `app/`: Flutter para Android, con un canal Kotlin para Keystore y biometría.
- `protocolo/vectores.json`: vectores que las tres piezas respetan.

## Etapas
0. **Base.** Protocolo, criptografía de referencia en Go y vectores.
1. **Construcción en paralelo.** Worker, CLI y app, cada una en su rama y con sus pruebas.
2. **Integración.** Prueba de punta a punta en local con un celular simulado; CI.
3. **Revisión de seguridad** independiente y correcciones.
4. **Prueba en el celular** con valores falsos contra el Worker local.
5. **Publicación** del Worker y activación de FCM. Requiere confirmación de la persona dueña.
6. **`sudo`:** aprobación firmada en `root-lease`, verificada como root. Hecho: `csign aprobar --comprobante` + `root-lease link-phone`.
7. **Sincronización** de la bóveda del PC con el celular, en los dos sentidos. Ver [protocolo](PROTOCOLO.md#sincronización-de-las-bóvedas).

## Listo cuando
- El secreto nunca aparece en la salida de `csign`, en sus registros, en argumentos ni en el Worker.
- Alterar, repetir o vencer un mensaje hace fallar la solicitud sin ejecutar el comando.
- Sin huella no hay aprobación posible.

## Pendientes
- iOS: pospuesto (sin cuenta de desarrollador de Apple).
- CLI en Windows: probado solo con Wine, e `install.ps1` con un registro simulado; falta un Windows real. El ejecutable no tiene firma de editor. El agente del PC (`csign agente`) es solo para Linux.
- Publicar `csign`: `scripts/publicar-csign.sh VERSIÓN`, después de desplegar el Worker si cambiaron los instaladores.
