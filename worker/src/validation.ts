import {
  ID_BYTES,
  MAC_BYTES,
  MAX_BODY_BYTES,
  MAX_BOX_BYTES,
  MAX_NAME_BYTES,
  MAX_PUSH_TOKEN_LENGTH,
  MAX_RESPONSE_BODY_BYTES,
  MAX_SIGNATURE_BYTES,
  MAX_SPKI_BYTES,
  NONCE_BYTES,
  TOKEN_HASH_BYTES,
} from "./limits";
import { b64urlDecodeStrict } from "./crypto";

export interface CreateMailboxInput {
  mailbox: string;
  pcTokenHash: string;
  phoneTokenHash: string;
}

export interface PairingInput {
  spki: string;
  name: string;
  mac: string;
  pushToken: string;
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

export type BodyReadResult =
  | { ok: true; value: Record<string, unknown> }
  | { ok: false; status: 400 | 413; error: string };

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

export function isValidName(value: unknown): value is string {
  if (typeof value !== "string") return false;
  if (/[\u0000-\u001f\u007f]/.test(value)) return false;
  const bytes = new TextEncoder().encode(value).length;
  return bytes >= 1 && bytes <= MAX_NAME_BYTES;
}

export function isValidPushToken(value: unknown): value is string {
  if (typeof value !== "string") return false;
  if (value.length > MAX_PUSH_TOKEN_LENGTH) return false;
  return /^[\x21-\x7e]*$/.test(value);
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


export async function bodyWithinLimit(request: Request): Promise<boolean> {
  if (request.body === null) return true;
  const reader = request.body.getReader();
  let total = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value !== undefined) {
        total += value.byteLength;
        if (total > MAX_BODY_BYTES) {
          try {
            await reader.cancel();
          } catch {
            // La petición ya se rechaza.
          }
          return false;
        }
      }
    }
  } catch {
    return true;
  }
  return true;
}

export function validateCreateMailboxBody(body: Record<string, unknown>): CreateMailboxInput | null {
  if (!isValidMailbox(body.mailbox)) return null;
  if (!isValidTokenHash(body.pcTokenHash)) return null;
  if (!isValidTokenHash(body.phoneTokenHash)) return null;
  return {
    mailbox: body.mailbox,
    pcTokenHash: body.pcTokenHash,
    phoneTokenHash: body.phoneTokenHash,
  };
}

export async function validatePairingBody(body: Record<string, unknown>): Promise<PairingInput | null> {
  if (typeof body.spki !== "string" || !(await isValidSpki(body.spki))) return null;
  if (!isValidName(body.name)) return null;
  if (!isB64Bytes(body.mac, MAC_BYTES)) return null;
  if (!isValidPushToken(body.pushToken)) return null;
  return {
    spki: body.spki,
    name: body.name,
    mac: body.mac,
    pushToken: body.pushToken,
  };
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
  if (body.alg !== "ES256" && body.alg !== "HS256") return null;
  if (!isB64InRange(body.sig, 1, MAX_SIGNATURE_BYTES)) return null;
  return { body: body.body, alg: body.alg, sig: body.sig };
}
