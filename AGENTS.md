# Reglas del repo

- Lee `docs/PROTOCOLO.md` y `docs/AMENAZAS.md` antes de tocar código. No cambies el protocolo, los vectores ni
  `cli/internal/protocol` por tu cuenta: si algo no calza, detente y pregunta.
- Trabaja solo en la carpeta de tu tarea.
- Nunca registres, imprimas ni incluyas en errores un secreto, token, clave o cuerpo descifrado.
- Ante cualquier fallo de verificación, falla cerrado. Compara MAC y tokens en tiempo constante.
- No uses criptografía propia ni bibliotecas sin mantenimiento. Agrega las dependencias mínimas.
- No publiques, despliegues ni crees recursos en la nube. No subas credenciales.
- Textos para personas: español claro. Identificadores de código: inglés.
- Las pruebas deben poder fallar: cubre los casos de rechazo, no solo el camino feliz.
