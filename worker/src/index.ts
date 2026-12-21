import { hashToken, randomToken } from "./crypto";
import { handleInstall, isInstallPath } from "./install";
import { isLoopbackHost } from "./origin";
import { handleSkill, isSkillPath } from "./skill";
import {
  IP_RATE_LIMIT_PERIOD_SECONDS,
  IPV6_ENROLL_PREFIX_BITS,
  IPV6_RATE_PREFIX_BITS,
  MAX_BODY_BYTES,
  MAX_SYNC_PUSH_CHARS,
  MAX_WAIT_SECONDS,
  SYNC_PUSH_TTL_SECONDS,
} from "./limits";
import { EnrollLimiter, LIMITER_NAME, Mailbox, type Env } from "./mailbox";
import { getSharedNotifier, type PushContent } from "./notifier";
import type { DoResult, RequestEnvelope } from "./types";
import {
  bodyIsEmpty,
  isValidId,
  isValidMailbox,
  readJsonBody,
  validateConfirmBody,
  validateCreateMailboxBody,
  validateCreateRequestBody,
  validatePairingBody,
  validatePushBody,
  validateResponseBody,
  validateRevealBody,
  validateSyncBody,
} from "./validation";

export { EnrollLimiter, Mailbox };
export type { Env };

const BASE_HEADERS: Record<string, string> = {
  // no-transform: el proxy de Cloudflare no puede tocar el cuerpo (p. ej. inyectar el beacon de Web Analytics, que la CSP bloquearía).
  "cache-control": "no-store, no-transform",
  "x-content-type-options": "nosniff",
};

/** Las respuestas de la API no son páginas: nada las puede cargar, enmarcar ni seguir. */
const API_HEADERS: Record<string, string> = {
  "content-security-policy": "default-src 'none'; frame-ancestors 'none'",
  "cross-origin-resource-policy": "same-origin",
  "referrer-policy": "no-referrer",
};

function buildHeaders(extra?: Record<string, string>): Headers {
  const headers = new Headers();
  for (const [key, value] of Object.entries(BASE_HEADERS)) headers.set(key, value);
  if (extra !== undefined) {
    for (const [key, value] of Object.entries(extra)) headers.set(key, value);
  }
  return headers;
}

function apiHeaders(extra?: Record<string, string>): Headers {
  const headers = buildHeaders(API_HEADERS);
  if (extra !== undefined) {
    for (const [key, value] of Object.entries(extra)) headers.set(key, value);
  }
  return headers;
}

function jsonResponse(status: number, body: unknown, extra?: Record<string, string>): Response {
  const headers = apiHeaders(extra);
  headers.set("content-type", "application/json; charset=utf-8");
  return new Response(JSON.stringify(body), { status, headers });
}

function emptyResponse(status: number, extra?: Record<string, string>): Response {
  return new Response(null, { status, headers: apiHeaders(extra) });
}

function errorResponse(status: number, error: string, extra?: Record<string, string>): Response {
  return jsonResponse(status, { error }, extra);
}

function unauthorizedResponse(): Response {
  return errorResponse(401, "unauthorized");
}

function badRequestResponse(): Response {
  return errorResponse(400, "bad_request");
}

function extractBearer(request: Request): string | null {
  const raw = request.headers.get("authorization");
  if (raw === null) return null;
  const match = /^Bearer[ \t]+(\S+)$/i.exec(raw.trim());
  if (match === null) return null;
  const token = match[1] ?? "";
  if (token.length === 0 || token.length > 4096) return null;
  return token;
}

type Route =
  | { name: "createMailbox" }
  | { name: "getPairing"; mailbox: string }
  | { name: "putPairing"; mailbox: string }
  | { name: "putReveal"; mailbox: string }
  | { name: "getReveal"; mailbox: string }
  | { name: "confirmPairing"; mailbox: string }
  | { name: "putPush"; mailbox: string }
  | { name: "deleteMailbox"; mailbox: string }
  | { name: "createRequest"; mailbox: string }
  | { name: "listRequests"; mailbox: string }
  | { name: "sync"; mailbox: string }
  | { name: "putResponse"; mailbox: string; id: string }
  | { name: "getResponse"; mailbox: string; id: string }
  | { name: "deleteRequest"; mailbox: string; id: string };

type RouteMatch =
  | { ok: true; route: Route }
  | { ok: false; status: 400 | 404 | 405; allow?: string };

function decodeSegment(segment: string): string | null {
  try {
    return decodeURIComponent(segment);
  } catch {
    return null;
  }
}

function methodNotAllowed(allow: string): RouteMatch {
  return { ok: false, status: 405, allow };
}

function matchRoute(method: string, pathname: string): RouteMatch {
  if (!pathname.startsWith("/")) return { ok: false, status: 404 };
  const rawSegments = pathname.slice(1).split("/");
  const segments: string[] = [];
  for (const raw of rawSegments) {
    const decoded = decodeSegment(raw);
    if (decoded === null) return { ok: false, status: 400 };
    segments.push(decoded);
  }
  if (segments.length < 2 || segments[0] !== "v1" || segments[1] !== "mailboxes") {
    return { ok: false, status: 404 };
  }
  if (segments.length === 2) {
    if (method !== "POST") return methodNotAllowed("POST");
    return { ok: true, route: { name: "createMailbox" } };
  }
  const mailbox: string = segments[2] ?? "";
  if (!isValidMailbox(mailbox)) return { ok: false, status: 400 };

  if (segments.length === 3) {
    if (method !== "DELETE") return methodNotAllowed("DELETE");
    return { ok: true, route: { name: "deleteMailbox", mailbox } };
  }

  if (segments.length === 4) {
    const resource = segments[3];
    if (resource === "pairing") {
      if (method === "GET") return { ok: true, route: { name: "getPairing", mailbox } };
      if (method === "PUT") return { ok: true, route: { name: "putPairing", mailbox } };
      return methodNotAllowed("GET, PUT");
    }
    if (resource === "push") {
      if (method !== "PUT") return methodNotAllowed("PUT");
      return { ok: true, route: { name: "putPush", mailbox } };
    }
    if (resource === "sync") {
      if (method !== "POST") return methodNotAllowed("POST");
      return { ok: true, route: { name: "sync", mailbox } };
    }
    if (resource === "requests") {
      if (method === "POST") return { ok: true, route: { name: "createRequest", mailbox } };
      if (method === "GET") return { ok: true, route: { name: "listRequests", mailbox } };
      return methodNotAllowed("GET, POST");
    }
    return { ok: false, status: 404 };
  }

  if (segments.length === 5) {
    const resource = segments[3];
    const fourth = segments[4];
    if (resource === "pairing" && fourth === "confirm") {
      if (method !== "POST") return methodNotAllowed("POST");
      return { ok: true, route: { name: "confirmPairing", mailbox } };
    }
    if (resource === "pairing" && fourth === "reveal") {
      if (method === "PUT") return { ok: true, route: { name: "putReveal", mailbox } };
      if (method === "GET") return { ok: true, route: { name: "getReveal", mailbox } };
      return methodNotAllowed("GET, PUT");
    }
    if (resource === "requests") {
      if (!isValidId(fourth)) return { ok: false, status: 400 };
      if (method !== "DELETE") return methodNotAllowed("DELETE");
      return { ok: true, route: { name: "deleteRequest", mailbox, id: fourth } };
    }
    return { ok: false, status: 404 };
  }

  if (segments.length === 6) {
    if (segments[3] === "requests" && segments[5] === "response") {
      const id = segments[4];
      if (!isValidId(id)) return { ok: false, status: 400 };
      if (method === "GET") return { ok: true, route: { name: "getResponse", mailbox, id } };
      if (method === "PUT") return { ok: true, route: { name: "putResponse", mailbox, id } };
      return methodNotAllowed("GET, PUT");
    }
    return { ok: false, status: 404 };
  }

  return { ok: false, status: 404 };
}

function mailboxStub(env: Env, mailbox: string) {
  const id = env.MAILBOX.idFromName(mailbox);
  return env.MAILBOX.get(id);
}

function mapDoResult(result: DoResult<unknown>): Response {
  if (result.status === 204) return emptyResponse(204);
  if (result.error !== undefined) {
    const extra: Record<string, string> = {};
    if (result.retryAfter !== undefined) extra["retry-after"] = String(result.retryAfter);
    return errorResponse(result.status, result.error, extra);
  }
  if (result.data === undefined) return emptyResponse(result.status);
  return jsonResponse(result.status, result.data);
}

function parseWait(url: URL): { ok: true; wait: number } | { ok: false } {
  const values = url.searchParams.getAll("wait");
  if (values.length === 0) return { ok: true, wait: 0 };
  if (values.length > 1) return { ok: false };
  const raw = values[0];
  if (raw === undefined || !/^(0|[1-9][0-9]*)$/.test(raw)) return { ok: false };
  const wait = Number(raw);
  if (!Number.isSafeInteger(wait) || wait < 0 || wait > MAX_WAIT_SECONDS) return { ok: false };
  return { ok: true, wait };
}

/** `sync` es el último cambio de la bóveda que el celular ya guardó. Las versiones viejas no lo mandan. */
function parseSyncAck(url: URL): { ok: true; ack: number | null } | { ok: false } {
  const values = url.searchParams.getAll("sync");
  if (values.length === 0) return { ok: true, ack: null };
  const raw = values[0] ?? "";
  const ack = Number(raw);
  if (values.length > 1 || !/^(0|[1-9][0-9]*)$/.test(raw) || !Number.isSafeInteger(ack)) {
    return { ok: false };
  }
  return { ok: true, ack };
}

/**
 * Abierto a cualquiera: el ID son 16 bytes aleatorios del PC, así que no choca
 * con otro, y el buzón solo sirve a quien tenga sus tokens. Lo que se cuida es
 * el gasto, con topes por IP y globales.
 */
async function handleCreateMailbox(request: Request, env: Env): Promise<Response> {
  const ip = ipKey(request, IPV6_ENROLL_PREFIX_BITS);
  if (!(await allowByIp(ip, env.ENROLL_RATE_LIMITER))) {
    return errorResponse(429, "rate_limited", {
      "retry-after": String(IP_RATE_LIMIT_PERIOD_SECONDS),
    });
  }
  // Una página web ajena solo puede mandar este tipo con permiso de CORS, que no
  // se da: así no usa el navegador de sus visitas para crear buzones.
  const contentType = request.headers.get("content-type")?.split(";")[0]?.trim().toLowerCase();
  if (contentType !== "application/json") return errorResponse(415, "unsupported_media_type");
  const bodyResult = await readJsonBody(request);
  if (!bodyResult.ok) return errorResponse(bodyResult.status, bodyResult.error);
  const input = validateCreateMailboxBody(bodyResult.value);
  if (input === null) return badRequestResponse();

  const limiter = env.ENROLL_LIMITER.get(env.ENROLL_LIMITER.idFromName(LIMITER_NAME));
  const { retryAfter, reservation } = await limiter.consume(ip);
  if (retryAfter > 0 || reservation === undefined) {
    return errorResponse(429, "rate_limited", { "retry-after": String(Math.max(1, retryAfter)) });
  }

  // Solo cuenta lo que se creó: un 409 o un error devuelve el cupo reservado.
  let created = false;
  try {
    const stub = mailboxStub(env, input.mailbox);
    const result = await stub.create({
      pcTokenHash: input.pcTokenHash,
      pairTokenHash: input.pairTokenHash,
    });
    created = result.status === 201;
    return mapDoResult(result);
  } finally {
    if (!created) {
      try {
        await limiter.release(reservation);
      } catch {
        // Si no se puede devolver, el cupo queda gastado: falla del lado seguro.
      }
    }
  }
}

async function sendPush(
  env: Env,
  stub: ReturnType<typeof mailboxStub>,
  mailbox: string,
  content: PushContent,
  expiresAt: number,
  pushToken: string,
): Promise<boolean> {
  if (pushToken.length === 0) return false;
  if (env.FCM_SERVICE_ACCOUNT === undefined || env.FCM_SERVICE_ACCOUNT.length === 0) return false;
  try {
    const notifier = getSharedNotifier(env.FCM_SERVICE_ACCOUNT);
    const result = await notifier.send({ token: pushToken, mailbox, expiresAt, ...content });
    if (result.unregistered) {
      try {
        await stub.clearPushToken({ token: pushToken });
      } catch {
        // Removing a dead token is best effort; the request is already stored.
      }
    }
    return result.pushed;
  } catch {
    return false;
  }
}

/**
 * Una red IPv6 doméstica es un /64, y quien tiene una suele tener un /48:
 * cambiar el resto no da un cupo nuevo. Crear buzones agrupa por /48.
 */
export function ipKey(request: Request, prefixBits: 48 | 64 = IPV6_RATE_PREFIX_BITS): string {
  const ip = request.headers.get("cf-connecting-ip")?.trim().toLowerCase() || "unknown";
  if (!ip.includes(":") || ip.includes(".")) return ip;
  const [head = "", tail = ""] = ip.split("::");
  const left = head === "" ? [] : head.split(":");
  const right = tail === "" ? [] : tail.split(":");
  const zeros = ip.includes("::") ? Math.max(0, 8 - left.length - right.length) : 0;
  return `${[...left, ...Array<string>(zeros).fill("0"), ...right]
    .slice(0, prefixBits / 16)
    .map((part) => part.replace(/^0+(?=.)/, ""))
    .join(":")}::/${prefixBits}`;
}

async function allowByIp(key: string, limiter: RateLimit | undefined): Promise<boolean> {
  if (limiter === undefined) return true;
  try {
    const outcome = await limiter.limit({ key });
    return outcome.success !== false;
  } catch {
    return true;
  }
}

async function handleRoute(request: Request, env: Env, route: Route): Promise<Response> {
  if (route.name === "createMailbox") {
    return handleCreateMailbox(request, env);
  }

  const token = extractBearer(request);
  if (token === null) return unauthorizedResponse();
  const tokenHash = await hashToken(token);

  switch (route.name) {
    case "getPairing": {
      const stub = mailboxStub(env, route.mailbox);
      const result = await stub.getPairing({ tokenHash, role: "pc" });
      return mapDoResult(result);
    }
    case "putPairing": {
      const bodyResult = await readJsonBody(request);
      if (!bodyResult.ok) return errorResponse(bodyResult.status, bodyResult.error);
      const input = await validatePairingBody(bodyResult.value);
      if (input === null) return badRequestResponse();
      const stub = mailboxStub(env, route.mailbox);
      const result = await stub.putPairing({ tokenHash, role: "pair", ...input });
      return mapDoResult(result);
    }
    case "putReveal": {
      const bodyResult = await readJsonBody(request);
      if (!bodyResult.ok) return errorResponse(bodyResult.status, bodyResult.error);
      const input = validateRevealBody(bodyResult.value);
      if (input === null) return badRequestResponse();
      const stub = mailboxStub(env, route.mailbox);
      const result = await stub.putReveal({ tokenHash, role: "pc", ...input });
      return mapDoResult(result);
    }
    case "getReveal": {
      const stub = mailboxStub(env, route.mailbox);
      const result = await stub.getReveal({ tokenHash, role: "pair" });
      return mapDoResult(result);
    }
    case "confirmPairing": {
      const bodyResult = await readJsonBody(request);
      if (!bodyResult.ok) return errorResponse(bodyResult.status, bodyResult.error);
      const input = validateConfirmBody(bodyResult.value);
      if (input === null) return badRequestResponse();
      const stub = mailboxStub(env, route.mailbox);
      const result = await stub.confirmPairing({
        tokenHash,
        role: "pc",
        phoneTokenHash: input.phoneTokenHash,
      });
      return mapDoResult(result);
    }
    case "putPush": {
      const bodyResult = await readJsonBody(request);
      if (!bodyResult.ok) return errorResponse(bodyResult.status, bodyResult.error);
      const input = validatePushBody(bodyResult.value);
      if (input === null) return badRequestResponse();
      const stub = mailboxStub(env, route.mailbox);
      const result = await stub.putPush({ tokenHash, role: "phone", pushToken: input.pushToken });
      return mapDoResult(result);
    }
    case "deleteMailbox": {
      const stub = mailboxStub(env, route.mailbox);
      const result = await stub.deleteMailbox({ tokenHash, role: "delete" });
      return mapDoResult(result);
    }
    case "createRequest": {
      const bodyResult = await readJsonBody(request);
      if (!bodyResult.ok) return errorResponse(bodyResult.status, bodyResult.error);
      const input = validateCreateRequestBody(bodyResult.value);
      if (input === null) return badRequestResponse();
      const stub = mailboxStub(env, route.mailbox);
      const payload: RequestEnvelope & { tokenHash: string; role: "pc" } = {
        tokenHash,
        role: "pc",
        id: input.id,
        expiresAt: input.expiresAt,
        nonce: input.nonce,
        box: input.box,
      };
      const result = await stub.createRequest(payload);
      if (result.status !== 201 || result.data === undefined) {
        return mapDoResult(result);
      }
      const pushed = await sendPush(
        env,
        stub,
        route.mailbox,
        { id: input.id },
        result.data.expiresAt,
        result.data.pushToken,
      );
      return jsonResponse(201, { pushed });
    }
    case "listRequests": {
      const syncAck = parseSyncAck(new URL(request.url));
      if (!syncAck.ok) return badRequestResponse();
      const stub = mailboxStub(env, route.mailbox);
      const result = await stub.listRequests({ tokenHash, role: "phone", syncAck: syncAck.ack });
      return mapDoResult(result);
    }
    case "sync": {
      const bodyResult = await readJsonBody(request);
      if (!bodyResult.ok) return errorResponse(bodyResult.status, bodyResult.error);
      const input = validateSyncBody(bodyResult.value);
      if (input === null) return badRequestResponse();
      const stub = mailboxStub(env, route.mailbox);
      const result = await stub.sync({ tokenHash, ...input });
      if (result.status !== 200 || result.data === undefined) return mapDoResult(result);
      let pushed = false;
      if (input.message !== null) {
        // El cambio ya cifrado viaja en el propio aviso: el celular no necesita
        // volver a llamar al Worker para recibirlo. Si ya esperaba otro, el aviso
        // va vacío para que los pida todos: FCM no garantiza que llegaran antes.
        const content = JSON.stringify(input.message);
        pushed = await sendPush(
          env,
          stub,
          route.mailbox,
          { sync: result.data.onlyPending && content.length <= MAX_SYNC_PUSH_CHARS ? content : "" },
          Math.floor(Date.now() / 1000) + SYNC_PUSH_TTL_SECONDS,
          result.data.pushToken,
        );
      }
      return jsonResponse(200, { messages: result.data.messages, pushed });
    }
    case "putResponse": {
      const bodyResult = await readJsonBody(request);
      if (!bodyResult.ok) return errorResponse(bodyResult.status, bodyResult.error);
      const input = validateResponseBody(bodyResult.value);
      if (input === null) return badRequestResponse();
      const stub = mailboxStub(env, route.mailbox);
      const result = await stub.putResponse({
        tokenHash,
        role: "phone",
        id: route.id,
        body: input.body,
        alg: input.alg,
        sig: input.sig,
      });
      return mapDoResult(result);
    }
    case "getResponse": {
      const waitResult = parseWait(new URL(request.url));
      if (!waitResult.ok) return badRequestResponse();
      const stub = mailboxStub(env, route.mailbox);
      const waitId = randomToken(16);
      if (request.signal.aborted) return emptyResponse(204);
      const onAbort = (): void => {
        void stub.cancelWait({ waitId }).catch(() => {});
      };
      request.signal.addEventListener("abort", onAbort);
      try {
        const result = await stub.getResponse({
          tokenHash,
          role: "pc",
          id: route.id,
          wait: waitResult.wait,
          waitId,
        });
        return mapDoResult(result);
      } finally {
        request.signal.removeEventListener("abort", onAbort);
      }
    }
    case "deleteRequest": {
      const stub = mailboxStub(env, route.mailbox);
      const result = await stub.deleteRequest({ tokenHash, role: "pc", id: route.id });
      return mapDoResult(result);
    }
  }
}

const BODY_ROUTES = new Set<Route["name"]>([
  "createMailbox",
  "putPairing",
  "putReveal",
  "confirmPairing",
  "putPush",
  "createRequest",
  "putResponse",
  "sync",
]);

function errorClassName(error: unknown): string {
  if (error instanceof Error) {
    const ctorName = error.constructor.name;
    if (typeof ctorName === "string" && ctorName.length > 0) return ctorName;
    if (typeof error.name === "string" && error.name.length > 0) return error.name;
  }
  return typeof error;
}

export async function handleFetch(request: Request, env: Env): Promise<Response> {
  let routeName = "unknown";
  try {
    const declaredLength = request.headers.get("content-length");
    if (
      declaredLength !== null &&
      /^\d+$/.test(declaredLength) &&
      Number(declaredLength) > MAX_BODY_BYTES
    ) {
      return errorResponse(413, "payload_too_large");
    }
    const url = new URL(request.url);
    const skill = isSkillPath(url.pathname);
    if (skill || isInstallPath(url.pathname)) {
      routeName = skill ? "skill" : "install";
      if (request.method !== "GET" && request.method !== "HEAD") {
        return errorResponse(405, "method_not_allowed", { allow: "GET, HEAD" });
      }
      if (!(await allowByIp(ipKey(request), env.IP_RATE_LIMITER))) {
        return errorResponse(429, "rate_limited", {
          "retry-after": String(IP_RATE_LIMIT_PERIOD_SECONDS),
        });
      }
      if (!(await bodyIsEmpty(request))) return badRequestResponse();
      return skill
        ? await handleSkill(request, buildHeaders())
        : await handleInstall(request, env, buildHeaders());
    }
    // Los tokens no viajan sin cifrar: la API solo responde por https.
    if (
      (url.pathname === "/v1" || url.pathname.startsWith("/v1/")) &&
      url.protocol !== "https:" &&
      !(url.protocol === "http:" && isLoopbackHost(url.hostname))
    ) {
      return errorResponse(400, "https_required");
    }
    const match = matchRoute(request.method, url.pathname);
    if (!match.ok) {
      if (match.status === 405) {
        return errorResponse(405, "method_not_allowed", { allow: match.allow ?? "" });
      }
      if (match.status === 400) return badRequestResponse();
      return errorResponse(404, "not_found");
    }
    routeName = match.route.name;
    if (!(await allowByIp(ipKey(request), env.IP_RATE_LIMITER))) {
      return errorResponse(429, "rate_limited", {
        "retry-after": String(IP_RATE_LIMIT_PERIOD_SECONDS),
      });
    }
    // GET y DELETE no llevan cuerpo: uno con bytes, o ilegible, se rechaza.
    if (!BODY_ROUTES.has(match.route.name) && !(await bodyIsEmpty(request))) {
      return badRequestResponse();
    }
    return await handleRoute(request, env, match.route);
  } catch (error) {
    console.error(routeName, errorClassName(error));
    return errorResponse(500, "internal_error");
  }
}

export default {
  async fetch(request: Request, env: Env, _ctx: ExecutionContext): Promise<Response> {
    return handleFetch(request, env);
  },
};
