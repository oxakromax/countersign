import { b64urlEncode } from "./crypto";

export interface PushMessage {
  token: string;
  mailbox: string;
  id: string;
  expiresAt: number;
}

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

export class FcmNotifier implements Notifier {
  private readonly serviceAccountRaw: string;
  private readonly fetchFn: typeof fetch;
  private readonly now: () => number;
  private cachedToken: CachedAccessToken | null = null;
  private pendingToken: Promise<CachedAccessToken | null> | null = null;

  constructor(options: FcmNotifierOptions) {
    this.serviceAccountRaw = options.serviceAccount;
    this.fetchFn = options.fetchFn ?? ((input, init) => fetch(input, init));
    this.now = options.now ?? (() => Date.now());
  }

  async send(message: PushMessage): Promise<PushResult> {
    try {
      const account = parseServiceAccount(this.serviceAccountRaw);
      if (!account) return { pushed: false, unregistered: false };
      const accessToken = await this.getAccessToken(account);
      if (!accessToken) return { pushed: false, unregistered: false };

      const nowSeconds = Math.floor(this.now() / 1000);
      const ttlSeconds = Math.max(1, message.expiresAt - nowSeconds);
      const payload = {
        message: {
          token: message.token,
          data: { m: message.mailbox, id: message.id },
          android: { priority: "high", ttl: `${ttlSeconds}s` },
        },
      };
      const response = await this.fetchFn(
        `https://fcm.googleapis.com/v1/projects/${encodeURIComponent(account.projectId)}/messages:send`,
        {
          method: "POST",
          headers: {
            authorization: `Bearer ${accessToken}`,
            "content-type": "application/json",
          },
          body: JSON.stringify(payload),
        },
      );
      if (response.ok) return { pushed: true, unregistered: false };
      let unregistered = false;
      try {
        const json: unknown = await response.json();
        unregistered = hasUnregistered(json);
      } catch {
        unregistered = false;
      }
      return { pushed: false, unregistered };
    } catch {
      return { pushed: false, unregistered: false };
    }
  }

  private async getAccessToken(account: ServiceAccount): Promise<string | null> {
    const nowMs = this.now();
    if (this.cachedToken !== null && nowMs < this.cachedToken.refreshAtMs) {
      return this.cachedToken.accessToken;
    }
    if (this.pendingToken !== null) {
      const pending = await this.pendingToken;
      if (pending !== null && nowMs < pending.refreshAtMs) return pending.accessToken;
    }
    const exchange = this.exchangeToken(account).catch(() => null);
    this.pendingToken = exchange;
    const token = await exchange;
    this.pendingToken = null;
    if (token !== null) this.cachedToken = token;
    return token === null ? null : token.accessToken;
  }

  private async exchangeToken(account: ServiceAccount): Promise<CachedAccessToken | null> {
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
      });
    } catch {
      return null;
    }
    if (!response.ok) return null;
    let payload: unknown;
    try {
      payload = await response.json();
    } catch {
      return null;
    }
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
