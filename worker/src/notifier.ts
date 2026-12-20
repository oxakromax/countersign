import { b64urlEncode } from "./crypto";

/**
 * `id` avisa de una solicitud. `sync` lleva un cambio cifrado de la bóveda, o va
 * vacío si no cabe y el celular debe pedirlo.
 */
export type PushContent = { id: string } | { sync: string };

export type PushMessage = {
  token: string;
  mailbox: string;
  expiresAt: number;
} & PushContent;

export interface PushResult {
  pushed: boolean;
  unregistered: boolean;
}

export interface Notifier {
  send(message: PushMessage): Promise<PushResult>;
}

const FCM_SCOPE = "https://www.googleapis.com/auth/firebase.messaging";
const DEFAULT_TOKEN_URI = "https://oauth2.googleapis.com/token";
const TOKEN_BUFFER_MAX_MS = 5 * 60 * 1000;
const SEND_TIMEOUT_MS = 4000;

export class NoopNotifier implements Notifier {
  async send(_message: PushMessage): Promise<PushResult> {
    return { pushed: false, unregistered: false };
  }
}

interface ServiceAccount {
  projectId: string;
  clientEmail: string;
  privateKey: string;
  tokenUri: string;
}

interface CachedAccessToken {
  accessToken: string;
  refreshAtMs: number;
}

export interface FcmNotifierOptions {
  serviceAccount: string;
  fetchFn?: typeof fetch;
  now?: () => number;
  timeoutMs?: number;
}

function base64ToBytes(value: string): Uint8Array | null {
  try {
    const binary = atob(value);
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) {
      bytes[i] = binary.charCodeAt(i);
    }
    return bytes;
  } catch {
    return null;
  }
}

function pemToPkcs8(pem: string): Uint8Array | null {
  const match = /-----BEGIN PRIVATE KEY-----([\s\S]*?)-----END PRIVATE KEY-----/.exec(pem);
  if (!match) return null;
  const body = (match[1] ?? "").replace(/\s+/g, "");
  if (body.length === 0) return null;
  return base64ToBytes(body);
}

function parseServiceAccount(raw: string): ServiceAccount | null {
  let value: unknown;
  try {
    value = JSON.parse(raw);
  } catch {
    return null;
  }
  if (typeof value !== "object" || value === null) return null;
  const record = value as Record<string, unknown>;
  const projectId = record.project_id;
  const clientEmail = record.client_email;
  const privateKey = record.private_key;
  const tokenUri = record.token_uri;
  if (typeof projectId !== "string" || projectId.length === 0 || projectId.length > 256) return null;
  if (typeof clientEmail !== "string" || clientEmail.length === 0 || clientEmail.length > 512) return null;
  if (typeof privateKey !== "string" || privateKey.length === 0 || privateKey.length > 16384) return null;
  if (tokenUri !== undefined && (typeof tokenUri !== "string" || tokenUri.length === 0 || tokenUri.length > 512)) {
    return null;
  }
  return {
    projectId,
    clientEmail,
    privateKey,
    tokenUri: tokenUri ?? DEFAULT_TOKEN_URI,
  };
}

function hasUnregistered(errorBody: unknown): boolean {
  if (typeof errorBody !== "object" || errorBody === null) return false;
  const root = errorBody as Record<string, unknown>;
  const error = root.error;
  if (typeof error !== "object" || error === null) return false;
  const record = error as Record<string, unknown>;
  if (record.status === "UNREGISTERED") return true;
  const details = record.details;
  if (!Array.isArray(details)) return false;
  for (const detail of details) {
    if (typeof detail !== "object" || detail === null) continue;
    const entry = detail as Record<string, unknown>;
    if (entry.errorCode === "UNREGISTERED") return true;
  }
  return false;
}


function waitWithSignal<T>(
  promise: Promise<T | null>,
  signal: AbortSignal,
): Promise<T | null> {
  if (signal.aborted) return Promise.resolve(null);
  return new Promise((resolve) => {
    let settled = false;
    const finish = (value: T | null): void => {
      if (settled) return;
      settled = true;
      signal.removeEventListener("abort", onAbort);
      resolve(value);
    };
    const onAbort = (): void => finish(null);
    signal.addEventListener("abort", onAbort, { once: true });
    promise.then(
      (value) => finish(value),
      () => finish(null),
    );
  });
}

export class FcmNotifier implements Notifier {
  private readonly serviceAccountRaw: string;
  private readonly fetchFn: typeof fetch;
  private readonly now: () => number;
  private readonly timeoutMs: number;
  private cachedToken: CachedAccessToken | null = null;
  private pendingToken: Promise<CachedAccessToken | null> | null = null;

  constructor(options: FcmNotifierOptions) {
    this.serviceAccountRaw = options.serviceAccount;
    this.fetchFn = options.fetchFn ?? ((input, init) => fetch(input, init));
    this.now = options.now ?? (() => Date.now());
    const timeoutMs = options.timeoutMs ?? SEND_TIMEOUT_MS;
    this.timeoutMs = Number.isFinite(timeoutMs) && timeoutMs > 0 ? timeoutMs : SEND_TIMEOUT_MS;
  }

  async send(message: PushMessage): Promise<PushResult> {
    const controller = new AbortController();
    let timer: ReturnType<typeof setTimeout> | null = null;
    const timeoutResult = new Promise<PushResult>((resolve) => {
      timer = setTimeout(() => {
        controller.abort();
        resolve({ pushed: false, unregistered: false });
      }, this.timeoutMs);
    });
    const operation = this.sendWithinDeadline(message, controller.signal).catch(() => ({
      pushed: false,
      unregistered: false,
    }));
    try {
      return await Promise.race([operation, timeoutResult]);
    } finally {
      if (timer !== null) clearTimeout(timer);
    }
  }

  private async sendWithinDeadline(
    message: PushMessage,
    signal: AbortSignal,
  ): Promise<PushResult> {
    const account = parseServiceAccount(this.serviceAccountRaw);
    if (!account) return { pushed: false, unregistered: false };
    let accessToken = await this.getAccessToken(account, signal);
    if (accessToken === null || signal.aborted) return { pushed: false, unregistered: false };

    let response = await this.sendFcmRequest(account, accessToken, message, signal);
    if (response === null) return { pushed: false, unregistered: false };
    if (response.status === 401) {
      if (this.cachedToken !== null && this.cachedToken.accessToken === accessToken) {
        this.cachedToken = null;
      }
      if (signal.aborted) return { pushed: false, unregistered: false };
      accessToken = await this.getAccessToken(account, signal);
      if (accessToken === null || signal.aborted) return { pushed: false, unregistered: false };
      response = await this.sendFcmRequest(account, accessToken, message, signal);
      if (response === null) return { pushed: false, unregistered: false };
    }
    if (response.ok) return { pushed: true, unregistered: false };
    let unregistered = false;
    try {
      const json: unknown = await response.json();
      if (signal.aborted) return { pushed: false, unregistered: false };
      unregistered = hasUnregistered(json);
    } catch {
      unregistered = false;
    }
    return { pushed: false, unregistered };
  }

  private async sendFcmRequest(
    account: ServiceAccount,
    accessToken: string,
    message: PushMessage,
    signal: AbortSignal,
  ): Promise<Response | null> {
    if (signal.aborted) return null;
    const nowSeconds = Math.floor(this.now() / 1000);
    const ttlSeconds = Math.max(1, message.expiresAt - nowSeconds);
    const payload = {
      message: {
        token: message.token,
        data: {
          m: message.mailbox,
          ...("id" in message ? { id: message.id } : { sync: message.sync }),
        },
        android: { priority: "high", ttl: `${ttlSeconds}s` },
      },
    };
    try {
      return await this.fetchFn(
        `https://fcm.googleapis.com/v1/projects/${encodeURIComponent(account.projectId)}/messages:send`,
        {
          method: "POST",
          headers: {
            authorization: `Bearer ${accessToken}`,
            "content-type": "application/json",
          },
          body: JSON.stringify(payload),
          signal,
        },
      );
    } catch {
      return null;
    }
  }

  private async getAccessToken(
    account: ServiceAccount,
    signal: AbortSignal,
  ): Promise<string | null> {
    if (signal.aborted) return null;
    const nowMs = this.now();
    if (this.cachedToken !== null && nowMs < this.cachedToken.refreshAtMs) {
      return this.cachedToken.accessToken;
    }
    if (this.pendingToken !== null) {
      const pending = await waitWithSignal(this.pendingToken, signal);
      if (signal.aborted) return null;
      if (pending !== null && this.now() < pending.refreshAtMs) return pending.accessToken;
    }
    const exchange = this.exchangeToken(account, signal).catch(() => null);
    this.pendingToken = exchange;
    try {
      const token = await waitWithSignal(exchange, signal);
      if (signal.aborted) return null;
      if (token !== null) this.cachedToken = token;
      return token === null ? null : token.accessToken;
    } finally {
      if (this.pendingToken === exchange) this.pendingToken = null;
    }
  }

  private async exchangeToken(
    account: ServiceAccount,
    signal: AbortSignal,
  ): Promise<CachedAccessToken | null> {
    if (signal.aborted) return null;
    const pkcs8 = pemToPkcs8(account.privateKey);
    if (!pkcs8) return null;
    let key: CryptoKey;
    try {
      key = await crypto.subtle.importKey(
        "pkcs8",
        pkcs8,
        { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
        false,
        ["sign"],
      );
    } catch {
      return null;
    }
    if (signal.aborted) return null;
    const iat = Math.floor(this.now() / 1000);
    const header = b64urlEncode(new TextEncoder().encode(JSON.stringify({ alg: "RS256", typ: "JWT" })));
    const claims = b64urlEncode(
      new TextEncoder().encode(
        JSON.stringify({
          iss: account.clientEmail,
          scope: FCM_SCOPE,
          aud: account.tokenUri,
          iat,
          exp: iat + 3600,
        }),
      ),
    );
    const signingInput = `${header}.${claims}`;
    let signature: ArrayBuffer;
    try {
      signature = await crypto.subtle.sign(
        "RSASSA-PKCS1-v1_5",
        key,
        new TextEncoder().encode(signingInput),
      );
    } catch {
      return null;
    }
    if (signal.aborted) return null;
    const assertion = `${signingInput}.${b64urlEncode(new Uint8Array(signature))}`;
    const form = new URLSearchParams({
      grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
      assertion,
    });
    let response: Response;
    try {
      response = await this.fetchFn(account.tokenUri, {
        method: "POST",
        headers: { "content-type": "application/x-www-form-urlencoded" },
        body: form.toString(),
        signal,
      });
    } catch {
      return null;
    }
    if (signal.aborted) return null;
    if (!response.ok) return null;
    let payload: unknown;
    try {
      payload = await response.json();
    } catch {
      return null;
    }
    if (signal.aborted) return null;
    if (typeof payload !== "object" || payload === null) return null;
    const record = payload as Record<string, unknown>;
    const accessToken = record.access_token;
    const expiresIn = record.expires_in;
    if (typeof accessToken !== "string" || accessToken.length === 0 || accessToken.length > 4096) return null;
    if (typeof expiresIn !== "number" || !Number.isFinite(expiresIn) || expiresIn <= 0) return null;
    const expiresInMs = Math.floor(expiresIn * 1000);
    const buffer = Math.min(TOKEN_BUFFER_MAX_MS, Math.floor(expiresInMs / 10));
    return {
      accessToken,
      refreshAtMs: this.now() + expiresInMs - buffer,
    };
  }
}

const noopNotifier = new NoopNotifier();
let shared: { secret: string; notifier: FcmNotifier } | null = null;

export function getSharedNotifier(secret: string | undefined): Notifier {
  if (secret === undefined || secret.length === 0) return noopNotifier;
  if (shared === null || shared.secret !== secret) {
    shared = { secret, notifier: new FcmNotifier({ serviceAccount: secret }) };
  }
  return shared.notifier;
}

export function resetSharedNotifier(): void {
  shared = null;
}
