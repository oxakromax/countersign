export const MAX_BODY_BYTES = 64 * 1024;

export const PAIRING_TTL_SECONDS = 5 * 60;
export const REQUEST_MIN_TTL_SECONDS = 30;
export const REQUEST_MAX_TTL_SECONDS = 900;
/** Diferencia tolerada entre el reloj del PC y el del Worker. */
export const CLOCK_SKEW_SECONDS = 5;
export const MAX_PENDING_REQUESTS = 10;
export const MAX_WAIT_SECONDS = 25;

export const RATE_LIMIT_MAX = 60;
export const RATE_WINDOW_MS = 60_000;
/**
 * Crear buzones no pide credencial. Estos topes son de todo el Worker y van
 * después del tope por IP: el diario evita que alguien con muchas IP gaste la
 * cuota de la cuenta, que comparten los buzones ya emparejados.
 */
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
export const MAX_RESPONSE_BODY_BYTES = 64 * 1024;
export const MAX_SIGNATURE_BYTES = 512;
