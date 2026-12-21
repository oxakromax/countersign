import {
  ID_BYTES,
  MAC_BYTES,
  MAX_BODY_BYTES,
  MAX_BOX_BYTES,
  MAX_DEVICE_NAME_CHARS,
  MAX_PUSH_TOKEN_LENGTH,
  MAX_RESPONSE_BODY_BYTES,
  MAX_SIGNATURE_BYTES,
  MAX_SPKI_BYTES,
  MAX_SYNC_BOX_BYTES,
  NONCE_BYTES,
  PAIRING_KEY_BYTES,
  PAIRING_NONCE_BYTES,
  TOKEN_HASH_BYTES,
} from "./limits";
import { b64urlDecodeStrict } from "./crypto";
import type { SyncMessage } from "./types";

export interface CreateMailboxInput {
  mailbox: string;
  pcTokenHash: string;
  pairTokenHash: string;
}

export interface PairingInput {
  spki: string;
  ephPub: string;
  name: string;
  mac: string;
  pushToken: string;
}

export interface RevealInput {
  sigPub: string;
  ephPub: string;
  nonce: string;
  name: string;
}

export interface ConfirmInput {
  phoneTokenHash: string;
}

export interface PushInput {
  pushToken: string;
}

export interface CreateRequestInput {
  id: string;
  expiresAt: number;
  nonce: string;
  box: string;
}

export interface ResponseInput {
  body: string;
  alg: string;
  sig: string;
}

export interface SyncInput {
  ack: number;
  message: SyncMessage | null;
}

export type BodyReadResult =
  | { ok: true; value: Record<string, unknown> }
  | { ok: false; status: 400 | 413; error: string };

const PRINTABLE_CHAR = /^[\p{L}\p{M}\p{N}\p{P}\p{S} ]$/u;

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

export function isB64Bytes(value: unknown, length: number): value is string {
  if (typeof value !== "string") return false;
  const decoded = b64urlDecodeStrict(value);
  return decoded !== null && decoded.length === length;
}

export function isB64InRange(value: unknown, min: number, max: number): value is string {
  if (typeof value !== "string") return false;
  const decoded = b64urlDecodeStrict(value);
  return decoded !== null && decoded.length >= min && decoded.length <= max;
}

export function isValidId(value: unknown): value is string {
  return isB64Bytes(value, ID_BYTES);
}

export function isValidTokenHash(value: unknown): value is string {
  return isB64Bytes(value, TOKEN_HASH_BYTES);
}

export function isValidMailbox(value: unknown): value is string {
  return isB64Bytes(value, ID_BYTES);
}

export function isValidDeviceName(value: unknown): value is string {
  if (typeof value !== "string") return false;
  const chars = Array.from(value);
  if (chars.length < 1 || chars.length > MAX_DEVICE_NAME_CHARS) return false;
  for (const char of chars) {
    if (!PRINTABLE_CHAR.test(char)) return false;
  }
  return true;
}

/** Vacío (sin avisos) o un token de FCM. Otra cosa no se guarda. */
export function isValidPushToken(value: unknown): value is string {
  if (typeof value !== "string") return false;
  if (value.length > MAX_PUSH_TOKEN_LENGTH) return false;
  return /^[A-Za-z0-9_:-]*$/.test(value);
}

export async function isValidSpki(value: string): Promise<boolean> {
  const decoded = b64urlDecodeStrict(value);
  if (decoded === null || decoded.length < 1 || decoded.length > MAX_SPKI_BYTES) return false;
  try {
    await crypto.subtle.importKey("spki", decoded, { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
    return true;
  } catch {
    return false;
  }
}

export async function readJsonBody(request: Request): Promise<BodyReadResult> {
  const declared = request.headers.get("content-length");
  if (declared !== null && /^\d+$/.test(declared) && Number(declared) > MAX_BODY_BYTES) {
    return { ok: false, status: 413, error: "payload_too_large" };
  }
  const bytes = await readLimitedBytes(request, MAX_BODY_BYTES);
  if (bytes === null) {
    return { ok: false, status: 413, error: "payload_too_large" };
  }
  if (bytes === "read_error") {
    return { ok: false, status: 400, error: "bad_request" };
  }
  let text: string;
  try {
    text = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  } catch {
    return { ok: false, status: 400, error: "bad_request" };
  }
  if (text.trim().length === 0) {
    return { ok: false, status: 400, error: "bad_request" };
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(text);
  } catch {
    return { ok: false, status: 400, error: "bad_request" };
  }
  if (!isPlainObject(parsed)) {
    return { ok: false, status: 400, error: "bad_request" };
  }
  return { ok: true, value: parsed };
}

async function readLimitedBytes(
  request: Request,
  limit: number,
): Promise<Uint8Array | "read_error" | null> {
  if (request.body === null) return new Uint8Array(0);
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value !== undefined) {
        total += value.byteLength;
        if (total > limit) {
          try {
            await reader.cancel();
          } catch {
            // The request is already rejected.
          }
          return null;
        }
        chunks.push(value);
      }
    }
  } catch {
    return "read_error";
  }
  const result = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    result.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return result;
}

/**
 * Las rutas GET, HEAD y DELETE no llevan cuerpo. Un cuerpo vacío vale; uno con
 * bytes, o que no se pueda leer, se rechaza.
 */
export async function bodyIsEmpty(request: Request): Promise<boolean> {
  if (request.body === null) return true;
  const reader = request.body.getReader();
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) return true;
      if (value !== undefined && value.byteLength > 0) {
        try {
          await reader.cancel();
        } catch {
          // La petición ya se rechaza.
        }
        return false;
      }
    }
  } catch {
    return false;
  }
}

export function validateCreateMailboxBody(body: Record<string, unknown>): CreateMailboxInput | null {
  if (!isValidMailbox(body.mailbox)) return null;
  if (!isValidTokenHash(body.pcTokenHash)) return null;
  if (!isValidTokenHash(body.pairTokenHash)) return null;
  return {
    mailbox: body.mailbox,
    pcTokenHash: body.pcTokenHash,
    pairTokenHash: body.pairTokenHash,
  };
}

export async function validatePairingBody(body: Record<string, unknown>): Promise<PairingInput | null> {
  if (typeof body.spki !== "string" || !(await isValidSpki(body.spki))) return null;
  if (!isB64Bytes(body.ephPub, PAIRING_KEY_BYTES)) return null;
  if (!isValidDeviceName(body.name)) return null;
  if (!isB64Bytes(body.mac, MAC_BYTES)) return null;
  if (!isValidPushToken(body.pushToken)) return null;
  return {
    spki: body.spki,
    ephPub: body.ephPub,
    name: body.name,
    mac: body.mac,
    pushToken: body.pushToken,
  };
}

export function validateRevealBody(body: Record<string, unknown>): RevealInput | null {
  if (!isB64Bytes(body.sigPub, PAIRING_KEY_BYTES)) return null;
  if (!isB64Bytes(body.ephPub, PAIRING_KEY_BYTES)) return null;
  if (!isB64Bytes(body.nonce, PAIRING_NONCE_BYTES)) return null;
  if (!isValidDeviceName(body.name)) return null;
  return {
    sigPub: body.sigPub,
    ephPub: body.ephPub,
    nonce: body.nonce,
    name: body.name,
  };
}

export function validateConfirmBody(body: Record<string, unknown>): ConfirmInput | null {
  if (!isValidTokenHash(body.phoneTokenHash)) return null;
  return { phoneTokenHash: body.phoneTokenHash };
}

export function validatePushBody(body: Record<string, unknown>): PushInput | null {
  if (!isValidPushToken(body.pushToken)) return null;
  return { pushToken: body.pushToken };
}

export function validateCreateRequestBody(body: Record<string, unknown>): CreateRequestInput | null {
  if (!isValidId(body.id)) return null;
  if (typeof body.expiresAt !== "number" || !Number.isSafeInteger(body.expiresAt) || body.expiresAt <= 0) {
    return null;
  }
  if (!isB64Bytes(body.nonce, NONCE_BYTES)) return null;
  if (!isB64InRange(body.box, 16, MAX_BOX_BYTES)) return null;
  return {
    id: body.id,
    expiresAt: body.expiresAt,
    nonce: body.nonce,
    box: body.box,
  };
}

export function validateResponseBody(body: Record<string, unknown>): ResponseInput | null {
  if (!isB64InRange(body.body, 1, MAX_RESPONSE_BODY_BYTES)) return null;
  // ES256A es la entrega automática de la v2 (firmada con la llave sin huella).
  if (body.alg !== "ES256" && body.alg !== "ES256A" && body.alg !== "HS256") return null;
  if (!isB64InRange(body.sig, 1, MAX_SIGNATURE_BYTES)) return null;
  return { body: body.body, alg: body.alg, sig: body.sig };
}

export function validateSyncBody(body: Record<string, unknown>): SyncInput | null {
  if (!isSeq(body.ack, 0)) return null;
  if (body.message === null) return { ack: body.ack, message: null };
  if (!isPlainObject(body.message)) return null;
  const { seq, nonce, box } = body.message;
  if (!isSeq(seq, 1)) return null;
  if (!isB64Bytes(nonce, NONCE_BYTES)) return null;
  if (!isB64InRange(box, 16, MAX_SYNC_BOX_BYTES)) return null;
  return { ack: body.ack, message: { seq, nonce, box } };
}

function isSeq(value: unknown, min: number): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= min;
}
