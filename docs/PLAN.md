# Plan

Pedir secretos y aprobaciones desde el PC y responderlos en el celular con huella.

## Piezas
- `worker/`: TypeScript, Cloudflare Workers, un Durable Object con SQLite por buzón.
- `cli/`: Go, binario `vb`.
- `app/`: Flutter para Android, con un canal Kotlin para Keystore y biometría.
- `protocolo/vectores.json`: vectores que las tres piezas respetan.

## Etapas
0. **Base.** Protocolo, criptografía de referencia en Go y vectores.
1. **Construcción en paralelo.** Worker, CLI y app, cada una en su rama y con sus pruebas.
2. **Integración.** Prueba de punta a punta en local con un celular simulado; CI.
3. **Revisión de seguridad** independiente y correcciones.
4. **Prueba en el celular** con valores falsos contra el Worker local.
5. **Publicación** del Worker y activación de FCM. Requiere confirmación de la persona dueña.
6. **`sudo`:** aprobación firmada en `root-lease`, verificada como root. Requiere confirmación.

## Listo cuando
- El secreto nunca aparece en la salida de `vb`, en sus registros, en argumentos ni en el Worker.
- Alterar, repetir o vencer un mensaje hace fallar la solicitud sin ejecutar el comando.
- Sin huella no hay aprobación posible.

## Pendientes
- **Menos consultas al Worker con la app abierta.** La pantalla principal consulta el buzón cada 4 s mientras está a la vista (`pollInterval` en `app_controller.dart`): unas 900 por hora. Como el aviso FCM ya despierta la app, basta con consultar al abrirla, al volver a ella y al llegar un aviso, más un respaldo lento (30–60 s, o espera larga con `wait` si el Worker la agrega a la lista de solicitudes). El PC ya usa espera larga de hasta 25 s.
- Aviso de entrega automática: hoy dura 72 h en la bandeja; acortarlo.
- iOS: pospuesto (sin cuenta de desarrollador de Apple).
- Compilación del CLI para Windows.
- Probar el Secret Service real en Linux.
- Limpiar los worktrees y ramas `oxakromax/vb2-*` de Orca.
