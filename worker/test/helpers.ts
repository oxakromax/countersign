import { env, runInDurableObject, SELF } from "cloudflare:test";
import { expect } from "vitest";
import vectors from "../../protocolo/vectores.json";
import { b64urlEncode, b64urlDecodeStrict } from "../src/crypto";
import type { Mailbox } from "../src/mailbox";

export const BASE_URL = "https://worker.test";

export { vectors };

export function randomBytes(length: number): Uint8Array {
  const bytes = new Uint8Array(length);
  crypto.getRandomValues(bytes);
  return bytes;
}

export function newId(): string {
  return b64urlEncode(randomBytes(16));
}

export function newToken(): string {
  return b64urlEncode(randomBytes(32));
}

export async function hashTokenIndependent(token: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(token));
  return b64urlEncode(new Uint8Array(digest));
}

export function bearer(token: string): Record<string, string> {
  return { authorization: `Bearer ${token}` };
}

export function jsonHeaders(token?: string): Record<string, string> {
  const headers: Record<string, string> = { "content-type": "application/json" };
  if (token !== undefined) headers.authorization = `Bearer ${token}`;
  return headers;
}

/** Cabeceras para crear un buzón, desde una IP nueva para no gastar el cupo de otra prueba. */
export function enrollHeaders(ip = randomIp()): Record<string, string> {
  return { ...jsonHeaders(), "cf-connecting-ip": ip };
}

export function randomIp(): string {
  return `10.${Array.from(randomBytes(3)).join(".")}`;
}

export async function api(
  path: string,
  init: RequestInit = {},
): Promise<Response> {
  // Cada petición sale de otra IP, salvo que la prueba fije una: si no, se
  // sumarían todas en el cupo por IP.
  const headers = new Headers(init.headers);
  if (!headers.has("cf-connecting-ip")) headers.set("cf-connecting-ip", randomIp());
  return SELF.fetch(`${BASE_URL}${path}`, { ...init, headers });
}

export interface TestMailbox {
  mailbox: string;
  pcToken: string;
  pairToken: string;
  phoneToken: string;
  pcTokenHash: string;
  pairTokenHash: string;
  phoneTokenHash: string;
  pcHeaders: Record<string, string>;
  pairHeaders: Record<string, string>;
  phoneHeaders: Record<string, string>;
}

export async function createMailbox(options: {
  mailbox?: string;
  pcToken?: string;
  pairToken?: string;
  phoneToken?: string;
  pcTokenHash?: string;
  pairTokenHash?: string;
  phoneTokenHash?: string;
} = {}): Promise<TestMailbox> {
  const mailbox = options.mailbox ?? newId();
  const pcToken = options.pcToken ?? newToken();
  const pairToken = options.pairToken ?? newToken();
  const phoneToken = options.phoneToken ?? newToken();
  const pcTokenHash = options.pcTokenHash ?? (await hashTokenIndependent(pcToken));
  const pairTokenHash = options.pairTokenHash ?? (await hashTokenIndependent(pairToken));
  const phoneTokenHash = options.phoneTokenHash ?? (await hashTokenIndependent(phoneToken));
  const response = await api("/v1/mailboxes", {
    method: "POST",
    headers: enrollHeaders(),
    body: JSON.stringify({ mailbox, pcTokenHash, pairTokenHash }),
  });
  expect(response.status).toBe(201);
  const body = (await response.json()) as { pairingExpiresAt: number };
  expect(Number.isInteger(body.pairingExpiresAt)).toBe(true);
  return {
    mailbox,
    pcToken,
    pairToken,
    phoneToken,
    pcTokenHash,
    pairTokenHash,
    phoneTokenHash,
    pcHeaders: bearer(pcToken),
    pairHeaders: bearer(pairToken),
    phoneHeaders: bearer(phoneToken),
  };
}

export async function pairMailbox(
  mailbox: TestMailbox,
  options: {
    pushToken?: string;
    spki?: string;
    ephPub?: string;
    name?: string;
    mac?: string;
  } = {},
): Promise<void> {
  const response = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
    method: "PUT",
    headers: jsonHeaders(mailbox.pairToken),
    body: JSON.stringify({
      spki: options.spki ?? vectors.pairing.offer.spki,
      ephPub: options.ephPub ?? vectors.pairing.offer.ephPub,
      name: options.name ?? vectors.pairing.offer.name,
      mac: options.mac ?? vectors.pairing.offer.mac,
      pushToken: options.pushToken ?? "",
    }),
  });
  expect(response.status).toBe(204);
}

export async function revealMailbox(
  mailbox: TestMailbox,
  options: {
    sigPub?: string;
    ephPub?: string;
    nonce?: string;
    name?: string;
  } = {},
): Promise<void> {
  const response = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing/reveal`, {
    method: "PUT",
    headers: jsonHeaders(mailbox.pcToken),
    body: JSON.stringify({
      sigPub: options.sigPub ?? vectors.pairing.reveal.sigPub,
      ephPub: options.ephPub ?? vectors.pairing.reveal.ephPub,
      nonce: options.nonce ?? vectors.pairing.reveal.nonce,
      name: options.name ?? vectors.pairing.reveal.name,
    }),
  });
  expect(response.status).toBe(204);
}

export async function confirmMailbox(mailbox: TestMailbox): Promise<void> {
  const response = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing/confirm`, {
    method: "POST",
    headers: jsonHeaders(mailbox.pcToken),
    body: JSON.stringify({ phoneTokenHash: mailbox.phoneTokenHash }),
  });
  expect(response.status).toBe(204);
}

export async function createConfirmedMailbox(options: {
  mailbox?: string;
  pcToken?: string;
  pairToken?: string;
  phoneToken?: string;
  pushToken?: string;
} = {}): Promise<TestMailbox> {
  const mailbox = await createMailbox(options);
  await pairMailbox(mailbox, { pushToken: options.pushToken ?? "" });
  await revealMailbox(mailbox);
  await confirmMailbox(mailbox);
  return mailbox;
}

export function requestBody(
  overrides: Partial<{
    id: string;
    expiresAt: number;
    nonce: string;
    box: string;
  }> = {},
): { id: string; expiresAt: number; nonce: string; box: string } {
  const now = Math.floor(Date.now() / 1000);
  return {
    id: overrides.id ?? newId(),
    expiresAt: overrides.expiresAt ?? now + 300,
    nonce: overrides.nonce ?? vectors.envelope.nonce,
    box: overrides.box ?? vectors.envelope.box,
  };
}

export async function postRequest(
  mailbox: TestMailbox,
  overrides: Partial<{
    id: string;
    expiresAt: number;
    nonce: string;
    box: string;
  }> = {},
): Promise<{ response: Response; body: { id: string; expiresAt: number; nonce: string; box: string } }> {
  const body = requestBody(overrides);
  const response = await api(`/v1/mailboxes/${mailbox.mailbox}/requests`, {
    method: "POST",
    headers: { ...jsonHeaders(mailbox.pcToken), ...mailbox.pcHeaders },
    body: JSON.stringify(body),
  });
  return { response, body };
}

export async function putResponse(
  mailbox: TestMailbox,
  id: string,
  payload: { body: string; alg: string; sig: string } = vectors.approve,
): Promise<Response> {
  return api(`/v1/mailboxes/${mailbox.mailbox}/requests/${id}/response`, {
    method: "PUT",
    headers: { ...jsonHeaders(mailbox.phoneToken), ...mailbox.phoneHeaders },
    body: JSON.stringify(payload),
  });
}

export function expectSecurityHeaders(response: Response): void {
  expect(response.headers.get("cache-control")).toBe("no-store, no-transform");
  expect(response.headers.get("x-content-type-options")).toBe("nosniff");
  expect(response.headers.get("access-control-allow-origin")).toBeNull();
  expect(response.headers.get("access-control-allow-credentials")).toBeNull();
  expect(response.headers.get("access-control-allow-methods")).toBeNull();
  expect(response.headers.get("access-control-allow-headers")).toBeNull();
}

export async function expectJsonError(
  response: Response,
  status: number,
  code?: string,
): Promise<void> {
  expect(response.status).toBe(status);
  expectSecurityHeaders(response);
  const body = (await response.json()) as { error?: unknown };
  expect(typeof body.error).toBe("string");
  if (code !== undefined) expect(body.error).toBe(code);
}

export async function withMailboxDo<T>(
  mailbox: string,
  callback: (instance: Mailbox, state: DurableObjectState) => T | Promise<T>,
): Promise<T> {
  const stub = env.MAILBOX.get(env.MAILBOX.idFromName(mailbox));
  return runInDurableObject(stub, callback);
}

export async function tableNames(mailbox: string): Promise<string[]> {
  return withMailboxDo(mailbox, (_instance, state) => {
    return state.storage.sql
      .exec<{ name: string }>("SELECT name FROM sqlite_master WHERE type = 'table'")
      .toArray()
      .map((row) => row.name)
      .filter((name) => !name.startsWith("_cf_") && !name.startsWith("sqlite_"));
  });
}

export async function setRequestExpiresAt(
  mailbox: string,
  id: string,
  expiresAt: number,
): Promise<void> {
  await withMailboxDo(mailbox, (_instance, state) => {
    state.storage.sql.exec("UPDATE requests SET expires_at = ? WHERE id = ?", expiresAt, id);
  });
}

export async function setPairingExpiresAt(mailbox: string, expiresAt: number): Promise<void> {
  await withMailboxDo(mailbox, (_instance, state) => {
    state.storage.sql.exec("UPDATE meta SET pairing_expires_at = ? WHERE id = 1", expiresAt);
  });
}

export async function setLastUsedAt(mailbox: string, lastUsedAt: number): Promise<void> {
  await withMailboxDo(mailbox, (_instance, state) => {
    state.storage.sql.exec("UPDATE meta SET last_used_at = ? WHERE id = 1", lastUsedAt);
  });
}

export async function readLastUsedAt(mailbox: string): Promise<number | null> {
  return withMailboxDo(mailbox, (_instance, state) => {
    const rows = state.storage.sql
      .exec<{ last_used_at: number }>("SELECT last_used_at FROM meta WHERE id = 1")
      .toArray();
    return rows[0]?.last_used_at ?? null;
  });
}

export async function storedPushToken(mailbox: string): Promise<string | null> {
  return withMailboxDo(mailbox, (_instance, state) => {
    const rows = state.storage.sql
      .exec<{ push_token: string }>("SELECT push_token FROM meta WHERE id = 1")
      .toArray();
    return rows[0]?.push_token ?? null;
  });
}

export function decodeJsonB64(value: string): unknown {
  const bytes = b64urlDecodeStrict(value);
  if (bytes === null) throw new Error("base64 inválido");
  return JSON.parse(new TextDecoder().decode(bytes));
}
