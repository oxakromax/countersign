import { describe, expect, it } from "vitest";
import { b64urlDecodeStrict } from "../src/crypto";
import {
  FcmNotifier,
  NoopNotifier,
  getSharedNotifier,
  resetSharedNotifier,
} from "../src/notifier";
import { vectors } from "./helpers";
import {
  FAKE_CLIENT_EMAIL,
  FAKE_PRIVATE_KEY,
  FAKE_PROJECT_ID,
  FAKE_PUBLIC_KEY,
  FAKE_TOKEN_URI,
  fakeServiceAccount,
} from "./fake-service-account";

const FCM_URL = `https://fcm.googleapis.com/v1/projects/${FAKE_PROJECT_ID}/messages:send`;

function decodePart(part: string): unknown {
  const bytes = b64urlDecodeStrict(part);
  if (bytes === null) throw new Error("base64url inválido");
  return JSON.parse(new TextDecoder().decode(bytes));
}

async function extractJwtAssertion(init: RequestInit | undefined): Promise<string> {
  const form = new URLSearchParams(String(init?.body));
  expect(form.get("grant_type")).toBe("urn:ietf:params:oauth:grant-type:jwt-bearer");
  const assertion = form.get("assertion");
  expect(assertion).toBeTruthy();
  return assertion ?? "";
}

async function verifyJwt(assertion: string): Promise<{ header: unknown; claims: Record<string, unknown> }> {
  const parts = assertion.split(".");
  expect(parts).toHaveLength(3);
  const [headerPart, claimsPart, signaturePart] = parts;
  expect(headerPart).toBeTruthy();
  expect(claimsPart).toBeTruthy();
  expect(signaturePart).toBeTruthy();
  const signingInput = new TextEncoder().encode(`${headerPart}.${claimsPart}`);
  const signature = b64urlDecodeStrict(signaturePart ?? "");
  if (signature === null) throw new Error("firma inválida");
  const pemBody = FAKE_PUBLIC_KEY.replace(/-----BEGIN PUBLIC KEY-----/, "")
    .replace(/-----END PUBLIC KEY-----/, "")
    .replace(/\s+/g, "");
  const publicDer = Uint8Array.from(atob(pemBody), (char) => char.charCodeAt(0));
  const publicKey = await crypto.subtle.importKey(
    "spki",
    publicDer,
    { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
    false,
    ["verify"],
  );
  const valid = await crypto.subtle.verify(
    "RSASSA-PKCS1-v1_5",
    publicKey,
    signature,
    signingInput,
  );
  expect(valid).toBe(true);
  const header = decodePart(headerPart ?? "");
  const claims = decodePart(claimsPart ?? "") as Record<string, unknown>;
  return { header, claims };
}

describe("FcmNotifier", () => {
  it("firma el JWT RS256 y envía el mensaje de datos con prioridad alta y TTL", async () => {
    const calls: { url: string; init: RequestInit | undefined }[] = [];
    const nowMs = 1_800_000_000_000;
    const fetchFn: typeof fetch = async (input, init) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      calls.push({ url, init });
      if (url === FAKE_TOKEN_URI) {
        return new Response(JSON.stringify({ access_token: "token-oauth-falso", expires_in: 3600 }), {
          status: 200,
          headers: { "content-type": "application/json" },
        });
      }
      if (url === FCM_URL) {
        return new Response(JSON.stringify({ name: "projects/x/messages/1" }), {
          status: 200,
          headers: { "content-type": "application/json" },
        });
      }
      throw new Error("URL inesperada");
    };
    const notifier = new FcmNotifier({
      serviceAccount: fakeServiceAccount(),
      fetchFn,
      now: () => nowMs,
    });
    const message = {
      token: "token-fcm-falso",
      mailbox: vectors.mailbox,
      id: vectors.envelope.id,
      expiresAt: Math.floor(nowMs / 1000) + 300,
    };
    const result = await notifier.send(message);
    expect(result).toEqual({ pushed: true, unregistered: false });
    expect(calls).toHaveLength(2);

    const tokenCall = calls[0]!;
    expect(tokenCall.url).toBe(FAKE_TOKEN_URI);
    expect(tokenCall.init?.method).toBe("POST");
    const tokenHeaders = new Headers(tokenCall.init?.headers);
    expect(tokenHeaders.get("content-type")).toBe("application/x-www-form-urlencoded");
    const assertion = await extractJwtAssertion(tokenCall.init);
    const { header, claims } = await verifyJwt(assertion);
    expect(header).toEqual({ alg: "RS256", typ: "JWT" });
    expect(claims.iss).toBe(FAKE_CLIENT_EMAIL);
    expect(claims.scope).toBe("https://www.googleapis.com/auth/firebase.messaging");
    expect(claims.aud).toBe(FAKE_TOKEN_URI);
    expect(claims.iat).toBe(Math.floor(nowMs / 1000));
    expect(claims.exp).toBe(Math.floor(nowMs / 1000) + 3600);

    const fcmCall = calls[1]!;
    expect(fcmCall.url).toBe(FCM_URL);
    expect(fcmCall.init?.method).toBe("POST");
    const fcmHeaders = new Headers(fcmCall.init?.headers);
    expect(fcmHeaders.get("authorization")).toBe("Bearer token-oauth-falso");
    expect(fcmHeaders.get("content-type")).toBe("application/json");
    const payload = JSON.parse(String(fcmCall.init?.body)) as {
      message: {
        token: string;
        data: Record<string, string>;
        android: { priority: string; ttl: string };
      };
    };
    expect(payload).toEqual({
      message: {
        token: "token-fcm-falso",
        data: { m: vectors.mailbox, id: vectors.envelope.id },
        android: { priority: "high", ttl: "300s" },
      },
    });
  });

  it("guarda el token OAuth en memoria hasta poco antes de vencer", async () => {
    let nowMs = 1_800_000_000_000;
    let tokenExchanges = 0;
    const calls: string[] = [];
    const fetchFn: typeof fetch = async (input) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      calls.push(url);
      if (url === FAKE_TOKEN_URI) {
        tokenExchanges += 1;
        return new Response(
          JSON.stringify({ access_token: `access-${tokenExchanges}`, expires_in: 3600 }),
          { status: 200, headers: { "content-type": "application/json" } },
        );
      }
      return new Response(JSON.stringify({ name: "ok" }), {
        status: 200,
        headers: { "content-type": "application/json" },
      });
    };
    const notifier = new FcmNotifier({
      serviceAccount: fakeServiceAccount(),
      fetchFn,
      now: () => nowMs,
    });
    const makeMessage = () => ({
      token: "tok",
      mailbox: vectors.mailbox,
      id: vectors.envelope.id,
      expiresAt: Math.floor(nowMs / 1000) + 300,
    });

    await notifier.send(makeMessage());
    expect(tokenExchanges).toBe(1);
    calls.length = 0;
    nowMs += 2_000_000;
    await notifier.send(makeMessage());
    expect(tokenExchanges).toBe(1);
    expect(calls).not.toContain(FAKE_TOKEN_URI);

    // A los 3300 s de un token de 3600 s entra el margen de renovación.
    nowMs = 1_800_000_000_000 + 3_300_000;
    await notifier.send(makeMessage());
    expect(tokenExchanges).toBe(2);
  });

  it("maneja error HTTP, error de red y errores del endpoint OAuth sin lanzar", async () => {
    const message = {
      token: "tok",
      mailbox: vectors.mailbox,
      id: vectors.envelope.id,
      expiresAt: 1_800_000_300,
    };
    const errorFetch: typeof fetch = async (input) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (url === FAKE_TOKEN_URI) {
        return new Response(JSON.stringify({ access_token: "access", expires_in: 3600 }), {
          status: 200,
          headers: { "content-type": "application/json" },
        });
      }
      return new Response("fallo interno", { status: 500 });
    };
    const errorNotifier = new FcmNotifier({
      serviceAccount: fakeServiceAccount(),
      fetchFn: errorFetch,
      now: () => 1_800_000_000_000,
    });
    expect(await errorNotifier.send(message)).toEqual({ pushed: false, unregistered: false });

    const throwingFetch: typeof fetch = async () => {
      throw new Error("fallo de red");
    };
    const throwingNotifier = new FcmNotifier({
      serviceAccount: fakeServiceAccount(),
      fetchFn: throwingFetch,
      now: () => 1_800_000_000_000,
    });
    expect(await throwingNotifier.send(message)).toEqual({ pushed: false, unregistered: false });

    let fcmCalled = false;
    const tokenErrorFetch: typeof fetch = async (input) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (url === FAKE_TOKEN_URI) return new Response("no", { status: 500 });
      fcmCalled = true;
      return new Response("{}", { status: 200 });
    };
    const tokenErrorNotifier = new FcmNotifier({
      serviceAccount: fakeServiceAccount(),
      fetchFn: tokenErrorFetch,
      now: () => 1_800_000_000_000,
    });
    expect(await tokenErrorNotifier.send(message)).toEqual({ pushed: false, unregistered: false });
    expect(fcmCalled).toBe(false);
  });

  it("detecta UNREGISTERED en la respuesta de FCM", async () => {
    const message = {
      token: "tok",
      mailbox: vectors.mailbox,
      id: vectors.envelope.id,
      expiresAt: 1_800_000_300,
    };
    const unregisteredFetch: typeof fetch = async (input) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (url === FAKE_TOKEN_URI) {
        return new Response(JSON.stringify({ access_token: "access", expires_in: 3600 }), {
          status: 200,
          headers: { "content-type": "application/json" },
        });
      }
      return new Response(
        JSON.stringify({
          error: {
            code: 404,
            status: "NOT_FOUND",
            details: [{ errorCode: "UNREGISTERED" }],
          },
        }),
        { status: 404, headers: { "content-type": "application/json" } },
      );
    };
    const notifier = new FcmNotifier({
      serviceAccount: fakeServiceAccount(),
      fetchFn: unregisteredFetch,
      now: () => 1_800_000_000_000,
    });
    expect(await notifier.send(message)).toEqual({ pushed: false, unregistered: true });
  });

  it("devuelve pushed:false con secreto ausente o inválido sin llamar a fetch", async () => {
    let called = false;
    const fetchFn: typeof fetch = async () => {
      called = true;
      return new Response("{}", { status: 200 });
    };
    const message = {
      token: "tok",
      mailbox: vectors.mailbox,
      id: vectors.envelope.id,
      expiresAt: 1_800_000_300,
    };
    for (const serviceAccount of [
      "",
      "no es json",
      JSON.stringify({ project_id: FAKE_PROJECT_ID }),
      JSON.stringify({
        project_id: FAKE_PROJECT_ID,
        client_email: FAKE_CLIENT_EMAIL,
        private_key: "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----",
      }),
    ]) {
      const notifier = new FcmNotifier({
        serviceAccount,
        fetchFn,
        now: () => 1_800_000_000_000,
      });
      expect(await notifier.send(message)).toEqual({ pushed: false, unregistered: false });
    }
    expect(called).toBe(false);
    expect(await new NoopNotifier().send(message)).toEqual({ pushed: false, unregistered: false });
    expect(FAKE_PRIVATE_KEY).toContain("BEGIN PRIVATE KEY");
  });

  it("comparte el notificador en memoria solo por secreto", () => {
    resetSharedNotifier();
    const noSecret = getSharedNotifier(undefined);
    expect(noSecret).toBeInstanceOf(NoopNotifier);
    expect(getSharedNotifier("")).toBe(noSecret);
    const first = getSharedNotifier(fakeServiceAccount());
    expect(first).toBeInstanceOf(FcmNotifier);
    expect(getSharedNotifier(fakeServiceAccount())).toBe(first);
    expect(getSharedNotifier("otro")).not.toBe(first);
    resetSharedNotifier();
  });

  it("corta todo el envío a los 4 s por defecto y aborta ambos fetch", async () => {
    const calls: { url: string; init: RequestInit | undefined }[] = [];
    const fetchFn: typeof fetch = async (input, init) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      calls.push({ url, init });
      if (url === FAKE_TOKEN_URI) {
        return new Response(JSON.stringify({ access_token: "access", expires_in: 3600 }), {
          status: 200,
          headers: { "content-type": "application/json" },
        });
      }
      return new Promise<Response>(() => {});
    };
    const notifier = new FcmNotifier({
      serviceAccount: fakeServiceAccount(),
      fetchFn,
      now: () => 1_800_000_000_000,
      timeoutMs: 60,
    });
    const message = {
      token: "tok",
      mailbox: vectors.mailbox,
      id: vectors.envelope.id,
      expiresAt: 1_800_000_300,
    };
    const started = Date.now();
    const result = await notifier.send(message);
    expect(result).toEqual({ pushed: false, unregistered: false });
    expect(Date.now() - started).toBeLessThan(1000);
    expect(calls).toHaveLength(2);
    for (const call of calls) {
      expect(call.init?.signal).toBeInstanceOf(AbortSignal);
      expect(call.init?.signal?.aborted).toBe(true);
    }
  });

  it("acota la espera compartida de un token OAuth pendiente", async () => {
    let tokenCalls = 0;
    const fetchFn: typeof fetch = async () => {
      tokenCalls += 1;
      return new Promise<Response>(() => {});
    };
    const notifier = new FcmNotifier({
      serviceAccount: fakeServiceAccount(),
      fetchFn,
      now: () => 1_800_000_000_000,
      timeoutMs: 60,
    });
    const message = {
      token: "tok",
      mailbox: vectors.mailbox,
      id: vectors.envelope.id,
      expiresAt: 1_800_000_300,
    };
    const started = Date.now();
    const [first, second] = await Promise.all([notifier.send(message), notifier.send(message)]);
    expect(first).toEqual({ pushed: false, unregistered: false });
    expect(second).toEqual({ pushed: false, unregistered: false });
    expect(Date.now() - started).toBeLessThan(1000);
    expect(tokenCalls).toBe(1);
  });

  it("descarta el token OAuth y reintenta una vez cuando FCM responde 401", async () => {
    let tokenCalls = 0;
    const authorizations: string[] = [];
    const fetchFn: typeof fetch = async (input, init) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (url === FAKE_TOKEN_URI) {
        tokenCalls += 1;
        return new Response(
          JSON.stringify({ access_token: `access-${tokenCalls}`, expires_in: 3600 }),
          { status: 200, headers: { "content-type": "application/json" } },
        );
      }
      const auth = new Headers(init?.headers).get("authorization") ?? "";
      authorizations.push(auth);
      if (auth === "Bearer access-1") {
        return new Response(JSON.stringify({ error: { code: 401 } }), {
          status: 401,
          headers: { "content-type": "application/json" },
        });
      }
      return new Response(JSON.stringify({ name: "ok" }), {
        status: 200,
        headers: { "content-type": "application/json" },
      });
    };
    const notifier = new FcmNotifier({
      serviceAccount: fakeServiceAccount(),
      fetchFn,
      now: () => 1_800_000_000_000,
    });
    const result = await notifier.send({
      token: "tok",
      mailbox: vectors.mailbox,
      id: vectors.envelope.id,
      expiresAt: 1_800_000_300,
    });
    expect(result).toEqual({ pushed: true, unregistered: false });
    expect(tokenCalls).toBe(2);
    expect(authorizations).toEqual(["Bearer access-1", "Bearer access-2"]);
  });

  it("no reintenta más de una vez ante 401", async () => {
    let tokenCalls = 0;
    let fcmCalls = 0;
    const fetchFn: typeof fetch = async (input) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (url === FAKE_TOKEN_URI) {
        tokenCalls += 1;
        return new Response(
          JSON.stringify({ access_token: `access-${tokenCalls}`, expires_in: 3600 }),
          { status: 200, headers: { "content-type": "application/json" } },
        );
      }
      fcmCalls += 1;
      return new Response(JSON.stringify({ error: { code: 401 } }), {
        status: 401,
        headers: { "content-type": "application/json" },
      });
    };
    const notifier = new FcmNotifier({
      serviceAccount: fakeServiceAccount(),
      fetchFn,
      now: () => 1_800_000_000_000,
    });
    const result = await notifier.send({
      token: "tok",
      mailbox: vectors.mailbox,
      id: vectors.envelope.id,
      expiresAt: 1_800_000_300,
    });
    expect(result).toEqual({ pushed: false, unregistered: false });
    expect(tokenCalls).toBe(2);
    expect(fcmCalls).toBe(2);
  });
});
