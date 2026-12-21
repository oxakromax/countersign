import { env, reset, runDurableObjectAlarm, runInDurableObject } from "cloudflare:test";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import wranglerConfig from "../wrangler.jsonc?raw";
import { b64urlEncode } from "../src/crypto";
import { handleFetch, ipKey } from "../src/index";
import {
  CREATE_MAX_PER_DAY,
  CREATE_MAX_PER_DAY_PER_IP,
  CREATE_MAX_PER_MINUTE,
  GLOBAL_WAIT_BUDGET_MS_PER_DAY,
  MAX_PENDING_REQUESTS,
  MAX_PUSHES_PER_DAY,
  MAX_REQUEST_STORAGE_CHARS,
  MAX_SYNC_BOX_BYTES,
  MAX_SYNC_STORAGE_CHARS,
  SYNC_TTL_SECONDS,
  WAIT_BUDGET_MS_PER_DAY,
} from "../src/limits";
import type { Env } from "../src/mailbox";
import { FcmNotifier, resetSharedNotifier } from "../src/notifier";
import {
  BASE_URL,
  api,
  createConfirmedMailbox,
  createMailbox,
  enrollHeaders,
  expectJsonError,
  hashTokenIndependent,
  jsonHeaders,
  newId,
  newToken,
  postRequest,
  putResponse,
  randomBytes,
  randomIp,
  tableNames,
  vectors,
  withMailboxDo,
  type TestMailbox,
} from "./helpers";

const DAY_MS = 86_400_000;

function enrollLimiter() {
  return env.ENROLL_LIMITER.get(env.ENROLL_LIMITER.idFromName("enroll"));
}

async function newMailboxBody(mailbox = newId()): Promise<string> {
  return JSON.stringify({
    mailbox,
    pcTokenHash: await hashTokenIndependent(newToken()),
    pairTokenHash: await hashTokenIndependent(newToken()),
  });
}

function syncMessage(seq: number, boxBytes = 200): { seq: number; nonce: string; box: string } {
  return { seq, nonce: b64urlEncode(randomBytes(12)), box: b64urlEncode(randomBytes(boxBytes)) };
}

function postSync(mailbox: TestMailbox, token: string, body: unknown): Promise<Response> {
  return api(`/v1/mailboxes/${mailbox.mailbox}/sync`, {
    method: "POST",
    headers: jsonHeaders(token),
    body: JSON.stringify(body),
  });
}

describe("endurecimiento del Worker", () => {
  beforeEach(async () => {
    await reset();
    resetSharedNotifier();
  });

  afterEach(async () => {
    vi.restoreAllMocks();
    resetSharedNotifier();
    await reset();
  });

  it("cuenta la frecuencia de cada buzón en memoria, sin escribir filas", async () => {
    const mailbox = await createConfirmedMailbox();
    for (let i = 0; i < 5; i++) {
      const list = await api(`/v1/mailboxes/${mailbox.mailbox}/requests`, {
        headers: mailbox.phoneHeaders,
      });
      expect(list.status).toBe(200);
    }
    expect(await tableNames(mailbox.mailbox)).not.toContain("rate_events");
  });

  it("borra la tabla de frecuencia de los buzones viejos al primer uso", async () => {
    const mailbox = await createConfirmedMailbox();
    const legacy = (): Promise<string[]> =>
      withMailboxDo(mailbox.mailbox, (_instance, state) =>
        state.storage.sql
          .exec<{ name: string }>("SELECT name FROM sqlite_master WHERE name LIKE '%rate_events%'")
          .toArray()
          .map((row) => row.name),
      );
    await withMailboxDo(mailbox.mailbox, (instance, state) => {
      state.storage.sql.exec("CREATE TABLE IF NOT EXISTS rate_events (role TEXT NOT NULL, ts INTEGER NOT NULL)");
      state.storage.sql.exec("CREATE INDEX IF NOT EXISTS idx_rate_events_role_ts ON rate_events(role, ts)");
      state.storage.sql.exec("INSERT INTO rate_events VALUES ('pc', ?)", Date.now());
      // Como si el buzón recién volviera a memoria.
      (instance as unknown as { legacyChecked: boolean }).legacyChecked = false;
    });
    expect(await legacy()).toHaveLength(2);
    const response = await api(`/v1/mailboxes/${mailbox.mailbox}/requests`, {
      headers: mailbox.phoneHeaders,
    });
    expect(response.status).toBe(200);
    expect(await legacy()).toEqual([]);
  });

  it("acota la espera larga de todo el Worker y la pide solo al esperar", async () => {
    expect(WAIT_BUDGET_MS_PER_DAY).toBe(30 * 60 * 1000);
    expect(GLOBAL_WAIT_BUDGET_MS_PER_DAY).toBe(6 * 60 * 60 * 1000);
    const mailbox = await createConfirmedMailbox();
    const request = await postRequest(mailbox);
    const path = `/v1/mailboxes/${mailbox.mailbox}/requests/${request.body.id}/response`;
    const globalWaited = (): Promise<{ start: number; count: number } | undefined> =>
      runInDurableObject(enrollLimiter(), (_instance, state) => state.storage.kv.get("waited"));

    // Sin espera no se consulta el contador global.
    expect((await api(path, { headers: mailbox.pcHeaders })).status).toBe(204);
    expect(await globalWaited()).toBeUndefined();

    // Una espera reserva su duración en el contador global.
    expect((await api(`${path}?wait=1`, { headers: mailbox.pcHeaders })).status).toBe(204);
    const used = await globalWaited();
    expect(used?.count).toBe(1000);

    // Con el cupo global gastado responde al tiro, aunque el buzón tenga cupo.
    await runInDurableObject(enrollLimiter(), (_instance, state) => {
      state.storage.kv.put("waited", { start: used!.start, count: GLOBAL_WAIT_BUDGET_MS_PER_DAY });
    });
    const started = Date.now();
    expect((await api(`${path}?wait=10`, { headers: mailbox.pcHeaders })).status).toBe(204);
    expect(Date.now() - started).toBeLessThan(2000);
    // La respuesta del celular igual llega.
    expect((await putResponse(mailbox, request.body.id)).status).toBe(204);
    expect((await api(`${path}?wait=10`, { headers: mailbox.pcHeaders })).status).toBe(200);
  });

  it("entrega la respuesta que llegó mientras se pedía el cupo global", async () => {
    const mailbox = await createConfirmedMailbox();
    const request = await postRequest(mailbox);
    // La respuesta se guarda mientras el buzón espera al contador global.
    await withMailboxDo(mailbox.mailbox, (instance) => {
      const target = instance as unknown as {
        reserveGlobalWait: (ms: number) => Promise<boolean>;
        sql: SqlStorage;
      };
      target.reserveGlobalWait = async () => {
        target.sql.exec(
          "UPDATE requests SET response_body = ?, response_alg = ?, response_sig = ? WHERE id = ?",
          vectors.approve.body,
          vectors.approve.alg,
          vectors.approve.sig,
          request.body.id,
        );
        return true;
      };
    });
    const started = Date.now();
    const response = await api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${request.body.id}/response?wait=10`,
      { headers: mailbox.pcHeaders },
    );
    expect(response.status).toBe(200);
    expect(Date.now() - started).toBeLessThan(2000);
    expect(await response.json()).toEqual(vectors.approve);
  });

  it("acepta solo tokens de FCM de hasta 512 caracteres, o vacío", async () => {
    const mailbox = await createConfirmedMailbox();
    const put = (pushToken: unknown): Promise<Response> =>
      api(`/v1/mailboxes/${mailbox.mailbox}/push`, {
        method: "PUT",
        headers: jsonHeaders(mailbox.phoneToken),
        body: JSON.stringify({ pushToken }),
      });
    for (const bad of ["a.b", "a/b", "a+b", "a=b", "x".repeat(513), "ñ"]) {
      await expectJsonError(await put(bad), 400, "bad_request");
    }
    const fcmLike = `dGVzdA:APA91b${"Ab0_-".repeat(30)}`;
    for (const good of ["", fcmLike, "x".repeat(512)]) {
      expect((await put(good)).status).toBe(204);
    }
  });

  it("cuenta las solicitudes respondidas hasta que el PC las borra", async () => {
    const mailbox = await createConfirmedMailbox();
    const ids: string[] = [];
    for (let i = 0; i < MAX_PENDING_REQUESTS; i++) {
      const created = await postRequest(mailbox);
      expect(created.response.status).toBe(201);
      ids.push(created.body.id);
      expect((await putResponse(mailbox, created.body.id)).status).toBe(204);
    }
    await expectJsonError((await postRequest(mailbox)).response, 429, "too_many_pending");
    const deleted = await api(`/v1/mailboxes/${mailbox.mailbox}/requests/${ids[0]}`, {
      method: "DELETE",
      headers: mailbox.pcHeaders,
    });
    expect(deleted.status).toBe(204);
    expect((await postRequest(mailbox)).response.status).toBe(201);
  });

  it("limita lo que ocupan las solicitudes y respuestas guardadas de un buzón", async () => {
    expect(MAX_REQUEST_STORAGE_CHARS).toBe(1536 * 1024);
    const mailbox = await createConfirmedMailbox();
    const expiresAt = Math.floor(Date.now() / 1000) + 300;
    // Tres filas que ya llenan el tope, aunque sean menos de 10.
    await withMailboxDo(mailbox.mailbox, (_instance, state) => {
      const big = "A".repeat(MAX_REQUEST_STORAGE_CHARS / 4);
      for (let i = 0; i < 3; i++) {
        state.storage.sql.exec(
          "INSERT INTO requests (id, expires_at, nonce, box, response_body, response_alg, response_sig, created_at) VALUES (?, ?, 'n', ?, ?, 'ES256', 's', 0)",
          newId(),
          expiresAt,
          big,
          i === 0 ? big : null,
        );
      }
    });
    await expectJsonError((await postRequest(mailbox)).response, 429, "too_many_pending");
  });

  it("limita lo que guardan los dos lados de la sincronización", async () => {
    expect(MAX_SYNC_STORAGE_CHARS).toBe(256 * 1024);
    const mailbox = await createConfirmedMailbox();
    const nowSec = Math.floor(Date.now() / 1000);
    // Primero el PC crea la tabla con un mensaje propio.
    expect((await postSync(mailbox, mailbox.pcToken, { ack: 0, message: syncMessage(1) })).status).toBe(200);
    // Casi lleno entre los dos lados, con pocos mensajes cada uno.
    await withMailboxDo(mailbox.mailbox, (_instance, state) => {
      const box = "B".repeat(60 * 1024);
      for (const [side, seq] of [["pc", 2], ["pc", 3], ["phone", 1], ["phone", 2]] as const) {
        state.storage.sql.exec(
          "INSERT INTO sync_messages (side, seq, nonce, box, created_at) VALUES (?, ?, 'n', ?, ?)",
          side,
          seq,
          box,
          nowSec,
        );
      }
    });
    const big = syncMessage(4, MAX_SYNC_BOX_BYTES);
    await expectJsonError(
      await postSync(mailbox, mailbox.pcToken, { ack: 0, message: big }),
      429,
      "too_many_pending",
    );
    // Al confirmar el otro lado, vuelve a haber espacio.
    const freed = await postSync(mailbox, mailbox.pcToken, { ack: 2, message: big });
    expect(freed.status).toBe(200);
  });

  it("vence los cambios de sincronización a los 30 días, por lectura y por alarma", async () => {
    expect(SYNC_TTL_SECONDS).toBe(30 * 24 * 60 * 60);
    const mailbox = await createConfirmedMailbox();
    const first = syncMessage(1);
    expect((await postSync(mailbox, mailbox.pcToken, { ack: 0, message: first })).status).toBe(200);
    const nowSec = Math.floor(Date.now() / 1000);
    const alarm = await withMailboxDo(mailbox.mailbox, (_instance, state) => state.storage.getAlarm());
    expect(alarm).not.toBeNull();
    expect(alarm!).toBeLessThanOrEqual((nowSec + SYNC_TTL_SECONDS + 2) * 1000);

    await withMailboxDo(mailbox.mailbox, (_instance, state) => {
      state.storage.sql.exec("UPDATE sync_messages SET created_at = ?", nowSec - SYNC_TTL_SECONDS - 1);
    });
    const read = await postSync(mailbox, mailbox.phoneToken, { ack: 0, message: null });
    expect(((await read.json()) as { messages: unknown[] }).messages).toEqual([]);

    const stub = env.MAILBOX.get(env.MAILBOX.idFromName(mailbox.mailbox));
    await withMailboxDo(mailbox.mailbox, (_instance, state) => state.storage.setAlarm(Date.now() + 60_000));
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    const left = await withMailboxDo(mailbox.mailbox, (_instance, state) =>
      state.storage.sql.exec<{ c: number }>("SELECT COUNT(*) AS c FROM sync_messages").one().c,
    );
    expect(left).toBe(0);
  });

  it("le pone fecha a los cambios guardados antes de que vencieran, sin perderlos", async () => {
    const mailbox = await createConfirmedMailbox();
    await withMailboxDo(mailbox.mailbox, (_instance, state) => {
      state.storage.sql.exec(
        "CREATE TABLE sync_messages (side TEXT NOT NULL, seq INTEGER NOT NULL, nonce TEXT NOT NULL, box TEXT NOT NULL, PRIMARY KEY (side, seq)) WITHOUT ROWID",
      );
      state.storage.sql.exec("INSERT INTO sync_messages VALUES ('pc', 7, 'n', 'viejo')");
    });
    const read = await postSync(mailbox, mailbox.phoneToken, { ack: 0, message: null });
    expect(read.status).toBe(200);
    expect(((await read.json()) as { messages: unknown[] }).messages).toEqual([
      { seq: 7, nonce: "n", box: "viejo" },
    ]);
    expect((await postSync(mailbox, mailbox.pcToken, { ack: 0, message: syncMessage(8) })).status).toBe(200);
  });

  it("baja el tope global de buzones nuevos a 300 por día", () => {
    expect(CREATE_MAX_PER_DAY).toBe(300);
    expect(CREATE_MAX_PER_MINUTE).toBe(10);
  });

  it("agrupa IPv6 por /48 al crear buzones", async () => {
    const key = (ip: string, bits?: 48 | 64): string =>
      ipKey(new Request(BASE_URL, { headers: { "cf-connecting-ip": ip } }), bits);
    expect(key("2001:db8:1:2:3:4:5:6", 48)).toBe("2001:db8:1::/48");
    expect(key("2001:db8::1", 48)).toBe("2001:db8:0::/48");
    expect(key("203.0.113.7", 48)).toBe("203.0.113.7");
    expect(key("2001:db8:1:2::1")).toBe("2001:db8:1:2::/64");

    // El cupo diario de una red /48 se acaba aunque cambie el /64.
    const limiter = enrollLimiter();
    for (let i = 0; i < CREATE_MAX_PER_DAY_PER_IP; i++) {
      await runInDurableObject(limiter, (_instance, state) => {
        state.storage.kv.delete("minute");
      });
      expect((await limiter.consume("2001:db8:1::/48")).retryAfter).toBe(0);
    }
    await runInDurableObject(limiter, (_instance, state) => {
      state.storage.kv.delete("minute");
    });
    const post = async (ip: string): Promise<Response> =>
      api("/v1/mailboxes", { method: "POST", headers: enrollHeaders(ip), body: await newMailboxBody() });
    await expectJsonError(await post("2001:db8:1:ff::1"), 429, "rate_limited");
    expect((await post("2001:db8:2:ff::1")).status).toBe(201);

    // El límite por minuto de la IP también usa el /48.
    const seen: string[] = [];
    const fakeEnv = Object.create(env) as Env;
    Object.defineProperty(fakeEnv, "ENROLL_RATE_LIMITER", {
      value: {
        limit: async (options: { key: string }) => {
          seen.push(options.key);
          return { success: false };
        },
      },
      enumerable: true,
    });
    const limited = await handleFetch(
      new Request(`${BASE_URL}/v1/mailboxes`, {
        method: "POST",
        headers: enrollHeaders("2001:db8:3:4::5"),
        body: await newMailboxBody(),
      }),
      fakeEnv,
    );
    await expectJsonError(limited, 429, "rate_limited");
    expect(seen).toEqual(["2001:db8:3::/48"]);
  });

  it("cuenta un buzón nuevo solo si se creó", async () => {
    const counted = (): Promise<number | undefined> =>
      runInDurableObject(enrollLimiter(), (_instance, state) =>
        state.storage.kv.get<{ count: number }>("day")?.count,
      );
    const ip = randomIp();
    const body = await newMailboxBody();
    const post = (): Promise<Response> =>
      api("/v1/mailboxes", { method: "POST", headers: enrollHeaders(ip), body });
    expect((await post()).status).toBe(201);
    expect(await counted()).toBe(1);
    await expectJsonError(await post(), 409, "conflict");
    await expectJsonError(await post(), 409, "conflict");
    expect(await counted()).toBe(1);
    const perIp = await runInDurableObject(enrollLimiter(), (_instance, state) =>
      [...state.storage.kv.list<{ count: number }>({ prefix: "ip:" })].map(([, value]) => value.count),
    );
    expect(perIp).toEqual([1]);

    // Si el buzón falla, también se devuelve el cupo.
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {});
    const brokenEnv = Object.create(env) as Env;
    Object.defineProperty(brokenEnv, "MAILBOX", {
      value: {
        idFromName: () => ({ toString: () => "x" }),
        get: () => {
          throw new Error("roto");
        },
      },
      enumerable: true,
    });
    const broken = await handleFetch(
      new Request(`${BASE_URL}/v1/mailboxes`, {
        method: "POST",
        headers: enrollHeaders(),
        body: await newMailboxBody(),
      }),
      brokenEnv,
    );
    await expectJsonError(broken, 500, "internal_error");
    expect(errorSpy).toHaveBeenCalledTimes(1);
    expect(await counted()).toBe(1);
  });

  it("deja de avisar por FCM al pasar los 300 avisos del día de un buzón", async () => {
    expect(MAX_PUSHES_PER_DAY).toBe(300);
    const sent = vi.spyOn(FcmNotifier.prototype, "send").mockResolvedValue({
      pushed: true,
      unregistered: false,
    });
    const mailbox = await createConfirmedMailbox({ pushToken: "token-fcm" });
    const create = async (): Promise<boolean> => {
      const response = await handleFetch(
        new Request(`${BASE_URL}/v1/mailboxes/${mailbox.mailbox}/requests`, {
          method: "POST",
          headers: { ...jsonHeaders(mailbox.pcToken), "cf-connecting-ip": randomIp() },
          body: JSON.stringify({
            id: newId(),
            expiresAt: Math.floor(Date.now() / 1000) + 300,
            nonce: vectors.envelope.nonce,
            box: vectors.envelope.box,
          }),
        }),
        env,
      );
      expect(response.status).toBe(201);
      return ((await response.json()) as { pushed: boolean }).pushed;
    };
    const pushes = (): Promise<{ start: number; count: number } | undefined> =>
      withMailboxDo(mailbox.mailbox, (_instance, state) => state.storage.kv.get("pushes"));

    expect(await create()).toBe(true);
    const counter = await pushes();
    expect(counter?.count).toBe(1);
    await withMailboxDo(mailbox.mailbox, (_instance, state) => {
      state.storage.kv.put("pushes", { start: counter!.start, count: MAX_PUSHES_PER_DAY });
    });
    expect(await create()).toBe(false);
    expect(sent).toHaveBeenCalledTimes(1);

    // La sincronización tampoco avisa.
    const synced = await handleFetch(
      new Request(`${BASE_URL}/v1/mailboxes/${mailbox.mailbox}/sync`, {
        method: "POST",
        headers: { ...jsonHeaders(mailbox.pcToken), "cf-connecting-ip": randomIp() },
        body: JSON.stringify({ ack: 0, message: syncMessage(1) }),
      }),
      env,
    );
    expect(((await synced.json()) as { pushed: boolean }).pushed).toBe(false);
    expect(sent).toHaveBeenCalledTimes(1);

    // Al día siguiente vuelve a avisar.
    await withMailboxDo(mailbox.mailbox, (_instance, state) => {
      state.storage.kv.put("pushes", { start: counter!.start - DAY_MS, count: MAX_PUSHES_PER_DAY });
    });
    expect(await create()).toBe(true);
  });

  it("solo atiende la API por https, salvo en el propio equipo", async () => {
    const plain = await handleFetch(
      new Request("http://worker.test/v1/mailboxes", {
        method: "POST",
        headers: enrollHeaders(),
        body: await newMailboxBody(),
      }),
      env,
    );
    await expectJsonError(plain, 400, "https_required");
    const plainRead = await handleFetch(
      new Request(`http://worker.test/v1/mailboxes/${newId()}/pairing`, {
        headers: { authorization: `Bearer ${newToken()}` },
      }),
      env,
    );
    await expectJsonError(plainRead, 400, "https_required");
    for (const host of ["localhost:8787", "127.0.0.1:8787", "[::1]:8787"]) {
      const local = await handleFetch(
        new Request(`http://${host}/v1/mailboxes`, {
          method: "POST",
          headers: enrollHeaders(),
          body: await newMailboxBody(),
        }),
        env,
      );
      expect(local.status).toBe(201);
    }
  });

  it("rechaza un cuerpo en GET y DELETE, y uno que no se puede leer", async () => {
    const mailbox = await createConfirmedMailbox();
    const request = await postRequest(mailbox);
    const requestPath = `${BASE_URL}/v1/mailboxes/${mailbox.mailbox}/requests/${request.body.id}`;

    const withBody = await handleFetch(
      new Request(requestPath, { method: "DELETE", headers: mailbox.pcHeaders, body: "x" }),
      env,
    );
    await expectJsonError(withBody, 400, "bad_request");

    const broken = new ReadableStream<Uint8Array>({
      pull(controller) {
        controller.error(new Error("corte"));
      },
    });
    const unreadable = await handleFetch(
      new Request(requestPath, {
        method: "DELETE",
        headers: mailbox.pcHeaders,
        body: broken,
        duplex: "half",
      } as RequestInit & { duplex: string }),
      env,
    );
    await expectJsonError(unreadable, 400, "bad_request");

    // Un GET con cuerpo no se puede armar en workerd; se simula cambiando el método.
    const getWithBody = new Request(`${BASE_URL}/v1/mailboxes/${mailbox.mailbox}/requests`, {
      method: "PUT",
      headers: mailbox.phoneHeaders,
      body: "x",
    });
    Object.defineProperty(getWithBody, "method", { value: "GET" });
    await expectJsonError(await handleFetch(getWithBody, env), 400, "bad_request");

    const mailboxWithBody = await handleFetch(
      new Request(`${BASE_URL}/v1/mailboxes/${mailbox.mailbox}`, {
        method: "DELETE",
        headers: mailbox.pcHeaders,
        body: "{}",
      }),
      env,
    );
    await expectJsonError(mailboxWithBody, 400, "bad_request");

    // Nada se borró, y sin cuerpo (o con uno vacío) sí funciona.
    const list = await api(`/v1/mailboxes/${mailbox.mailbox}/requests`, { headers: mailbox.phoneHeaders });
    expect(((await list.json()) as { requests: { id: string }[] }).requests).toHaveLength(1);
    const empty = await handleFetch(
      new Request(requestPath, { method: "DELETE", headers: mailbox.pcHeaders, body: "" }),
      env,
    );
    expect(empty.status).toBe(204);
  });

  it("agrega cabeceras que impiden cargar la API desde otra página", async () => {
    const mailbox = await createMailbox();
    const responses = [
      await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, { headers: mailbox.pcHeaders }),
      await api(`/v1/mailboxes/${newId()}/pairing`, { headers: mailbox.pcHeaders }),
      await api(`/v1/mailboxes/${mailbox.mailbox}`, { method: "DELETE", headers: mailbox.pcHeaders }),
      await api("/v1/otra"),
    ];
    expect(responses.map((response) => response.status)).toEqual([404, 401, 204, 404]);
    for (const response of responses) {
      expect(response.headers.get("content-security-policy")).toBe(
        "default-src 'none'; frame-ancestors 'none'",
      );
      expect(response.headers.get("cross-origin-resource-policy")).toBe("same-origin");
      expect(response.headers.get("referrer-policy")).toBe("no-referrer");
      expect(response.headers.get("x-content-type-options")).toBe("nosniff");
    }
  });

  it("no publica la dirección workers.dev", () => {
    expect(wranglerConfig).toMatch(/^\s*"workers_dev": false,/m);
    expect(wranglerConfig).not.toMatch(/"workers_dev": true/);
  });
});
