export const MAX_BODY_BYTES = 64 * 1024;

export const PAIRING_TTL_SECONDS = 5 * 60;
export const REQUEST_MIN_TTL_SECONDS = 30;
export const REQUEST_MAX_TTL_SECONDS = 900;
/** Diferencia tolerada entre el reloj del PC y el del Worker. */
export const CLOCK_SKEW_SECONDS = 5;
export const MAX_PENDING_REQUESTS = 10;
export const MAX_WAIT_SECONDS = 25;
/**
 * Una espera larga mantiene el buzón en memoria y gasta la cuota de duración de
 * la cuenta. Al pasarse de estos topes, la consulta responde sin esperar.
 */
export const MAX_CONCURRENT_WAITS = 4;
export const WAIT_BUDGET_MS_PER_DAY = 2 * 60 * 60 * 1000;

export const RATE_LIMIT_MAX = 60;
export const RATE_WINDOW_MS = 60_000;
/**
 * Crear buzones no pide credencial. El tope diario por IP impide que una sola
 * gaste el cupo de todo el Worker; los otros dos son de todo el Worker.
 */
export const CREATE_MAX_PER_DAY_PER_IP = 30;
export const CREATE_MAX_PER_MINUTE = 30;
export const CREATE_MAX_PER_DAY = 2000;
export const IP_RATE_LIMIT_PERIOD_SECONDS = 60;

export const ABANDONED_AFTER_SECONDS = 180 * 24 * 60 * 60;
export const ACTIVITY_TOUCH_INTERVAL_SECONDS = 24 * 60 * 60;

export const ID_BYTES = 16;
export const TOKEN_HASH_BYTES = 32;
export const NONCE_BYTES = 12;
export const MAC_BYTES = 32;
export const PAIRING_KEY_BYTES = 32;
export const PAIRING_NONCE_BYTES = 32;
export const MAX_DEVICE_NAME_CHARS = 64;
export const MAX_PUSH_TOKEN_LENGTH = 4096;
export const MAX_SPKI_BYTES = 512;
export const MAX_BOX_BYTES = 64 * 1024;
/** Cambios de la bóveda que esperan al otro lado, por sentido. */
export const MAX_SYNC_PENDING = 40;
/** El mensaje más grande que arma el protocolo cabe, y una página también cabe en los 64 KiB de los clientes. */
export const MAX_SYNC_BOX_BYTES = 36 * 1024;
export const SYNC_PAGE_CHARS = 48 * 1024;
/** FCM acepta 4096 bytes de datos: con más, el aviso va sin contenido y el celular lo pide. */
export const MAX_SYNC_PUSH_CHARS = 3600;
export const SYNC_PUSH_TTL_SECONDS = 7 * 24 * 60 * 60;
export const MAX_RESPONSE_BODY_BYTES = 64 * 1024;
export const MAX_SIGNATURE_BYTES = 512;
