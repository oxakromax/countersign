import { afterEach, describe, expect, it, vi } from "vitest";
import { env } from "cloudflare:test";
import { handleFetch } from "../src/index";
import { FcmNotifier, resetSharedNotifier } from "../src/notifier";
import { b64urlEncode } from "../src/crypto";
import { MAX_SYNC_BOX_BYTES, MAX_SYNC_PENDING } from "../src/limits";
import { FAKE_PROJECT_ID, FAKE_TOKEN_URI, fakeServiceAccount } from "./fake-service-account";
import {
  api,
  createConfirmedMailbox,
  createMailbox,
  expectJsonError,
  jsonHeaders,
  postRequest,
  putResponse,
  randomBytes,
  randomIp,
  tableNames,
  withMailboxDo,
  type TestMailbox,
} from "./helpers";

type Message = { seq: number; nonce: string; box: string };
type SyncReply = { messages: Message[]; pushed: boolean };

function message(seq: number, boxBytes = 200): Message {
  // getRandomValues acepta 64 KiB como máximo; las cajas de prueba caben.
  return { seq, nonce: b64urlEncode(randomBytes(12)), box: b64urlEncode(randomBytes(boxBytes)) };
}

function post(mailbox: TestMailbox, token: string, body: unknown): Promise<Response> {
  return api(`/v1/mailboxes/${mailbox.mailbox}/sync`, {
    method: "POST",
    headers: jsonHeaders(token),
    body: JSON.stringify(body),
  });
}

async function sync(
  mailbox: TestMailbox,
  side: "pc" | "phone",
  msg: Message | null = null,
  ack = 0,
): Promise<SyncReply> {
  const token = side === "pc" ? mailbox.pcToken : mailbox.phoneToken;
  const response = await post(mailbox, token, { ack, message: msg });
  expect(response.status).toBe(200);
  return (await response.json()) as SyncReply;
}

describe("sincronización de la bóveda", () => {
  it("entrega los cambios al otro lado, en orden, hasta que confirma", async () => {
    const mailbox = await createConfirmedMailbox();
    const first = message(10);
    const second = message(11);
    expect(await sync(mailbox, "pc", first)).toEqual({ messages: [], pushed: false });
    await sync(mailbox, "pc", second);

    expect((await sync(mailbox, "phone")).messages).toEqual([first, second]);
    expect((await sync(mailbox, "phone", null, 10)).messages).toEqual([second]);
    expect((await sync(mailbox, "phone", null, 11)).messages).toEqual([]);
  });

  it("no le devuelve a nadie sus propios cambios ni deja que los confirme", async () => {
    const mailbox = await createConfirmedMailbox();
    const own = message(5);
    await sync(mailbox, "phone", own);
    expect((await sync(mailbox, "phone", null, 99)).messages).toEqual([]);
    expect((await sync(mailbox, "pc")).messages).toEqual([own]);
  });

  it("va gratis en las consultas que cada lado ya hacía", async () => {
    const mailbox = await createConfirmedMailbox();
    const toPhone = message(1);
    await sync(mailbox, "pc", toPhone);
    const list = async (query: string): Promise<Record<string, unknown>> =>
      (
        await api(`/v1/mailboxes/${mailbox.mailbox}/requests${query}`, { headers: mailbox.phoneHeaders })
      ).json();
    expect(await list("")).toEqual({ requests: [] });
    expect(await list("?sync=0")).toEqual({ requests: [], sync: [toPhone] });
    expect(await list("?sync=1")).toEqual({ requests: [], sync: [] });
    for (const bad of ["?sync=", "?sync=-1", "?sync=1.5", "?sync=x", "?sync=1&sync=2"]) {
      const response = await api(`/v1/mailboxes/${mailbox.mailbox}/requests${bad}`, {
        headers: mailbox.phoneHeaders,
      });
      await expectJsonError(response, 400);
    }

    const answer = async (): Promise<Record<string, unknown>> => {
      const { body } = await postRequest(mailbox);
      expect((await putResponse(mailbox, body.id)).status).toBe(204);
      return (
        await api(`/v1/mailboxes/${mailbox.mailbox}/requests/${body.id}/response`, {
          headers: mailbox.pcHeaders,
        })
      ).json();
    };
    expect(await answer()).not.toHaveProperty("sync");
    await sync(mailbox, "phone", message(1));
    expect(await answer()).toHaveProperty("sync", true);
  });

  it("rechaza órdenes repetidos, colas llenas y cuerpos inválidos", async () => {
    const mailbox = await createConfirmedMailbox();
    await sync(mailbox, "pc", message(5));
    await expectJsonError(await post(mailbox, mailbox.pcToken, { ack: 0, message: message(5) }), 409);
    await expectJsonError(await post(mailbox, mailbox.pcToken, { ack: 0, message: message(4) }), 409);
    for (const bad of [
      {},
      { ack: 0 },
      { ack: -1, message: null },
      { ack: 1.5, message: null },
      { ack: "0", message: null },
      { ack: 0, message: [] },
      { ack: 0, message: { ...message(6), seq: 0 } },
      { ack: 0, message: { ...message(6), seq: 2 ** 60 } },
      { ack: 0, message: { ...message(6), nonce: "abc" } },
      { ack: 0, message: { ...message(6), box: "***" } },
      { ack: 0, message: message(6, MAX_SYNC_BOX_BYTES + 1) },
    ]) {
      await expectJsonError(await post(mailbox, mailbox.pcToken, bad), 400);
    }
    await withMailboxDo(mailbox.mailbox, (_instance, state) => {
      for (let seq = 100; seq < 100 + MAX_SYNC_PENDING - 1; seq++) {
        state.storage.sql.exec(
          "INSERT INTO sync_messages (side, seq, nonce, box, created_at) VALUES ('pc', ?, 'n', 'b', ?)",
          seq,
          Math.floor(Date.now() / 1000),
        );
      }
    });
    await expectJsonError(
      await post(mailbox, mailbox.pcToken, { ack: 0, message: message(1000) }),
      429,
      "too_many_pending",
    );
  });

  it("pagina las entregas grandes sin pasarse de lo que leen los clientes", async () => {
    const mailbox = await createConfirmedMailbox();
    for (let seq = 1; seq <= 3; seq++) await sync(mailbox, "pc", message(seq, MAX_SYNC_BOX_BYTES));
    const seen: number[] = [];
    for (let ack = 0; ; ack = seen.at(-1) ?? 0) {
      const response = await post(mailbox, mailbox.phoneToken, { ack, message: null });
      const text = await response.text();
      expect(text.length).toBeLessThan(64 * 1024);
      const { messages } = JSON.parse(text) as SyncReply;
      if (messages.length === 0) break;
      seen.push(...messages.map((m) => m.seq));
    }
    expect(seen).toEqual([1, 2, 3]);
  });

  it("exige un token del buzón y un emparejamiento confirmado", async () => {
    const mailbox = await createConfirmedMailbox();
    const other = await createConfirmedMailbox();
    const body = { ack: 0, message: null };
    await expectJsonError(await post(mailbox, other.pcToken, body), 401);
    await expectJsonError(await post(mailbox, mailbox.pairToken, body), 401);
    const unpaired = await createMailbox();
    await expectJsonError(await post(unpaired, unpaired.pcToken, body), 409);
    await expectJsonError(await post(unpaired, unpaired.pairToken, body), 401);
    const get = await api(`/v1/mailboxes/${mailbox.mailbox}/sync`, { headers: mailbox.pcHeaders });
    await expectJsonError(get, 405);
  });

  it("borra los cambios al desemparejar", async () => {
    const mailbox = await createConfirmedMailbox();
    await sync(mailbox, "pc", message(1));
    expect(await tableNames(mailbox.mailbox)).toContain("sync_messages");
    const response = await api(`/v1/mailboxes/${mailbox.mailbox}`, {
      method: "DELETE",
      headers: mailbox.phoneHeaders,
    });
    expect(response.status).toBe(204);
    expect(await tableNames(mailbox.mailbox)).not.toContain("sync_messages");
  });
});

describe("aviso de sincronización", () => {
  afterEach(() => {
    vi.restoreAllMocks();
    resetSharedNotifier();
  });

  it("lleva el cambio dentro del aviso si cabe, y solo al celular", async () => {
    const mailbox = await createConfirmedMailbox({ pushToken: "token-fcm" });
    const sent = vi.spyOn(FcmNotifier.prototype, "send").mockResolvedValue({
      pushed: true,
      unregistered: false,
    });
    const withPush = { ...env, FCM_SERVICE_ACCOUNT: fakeServiceAccount() };
    const send = async (token: string, msg: Message | null): Promise<SyncReply> => {
      const response = await handleFetch(
        new Request(`https://worker.test/v1/mailboxes/${mailbox.mailbox}/sync`, {
          method: "POST",
          headers: { ...jsonHeaders(token), "cf-connecting-ip": randomIp() },
          body: JSON.stringify({ ack: 0, message: msg }),
        }),
        withPush,
      );
      expect(response.status).toBe(200);
      return response.json();
    };
    const small = message(1);
    expect((await send(mailbox.pcToken, small)).pushed).toBe(true);
    expect(sent.mock.lastCall?.[0]).toMatchObject({
      token: "token-fcm",
      mailbox: mailbox.mailbox,
      sync: JSON.stringify(small),
    });
    // Con otro esperando, el aviso va vacío: si el primero se perdió, el
    // celular tiene que pedir los dos y no dar el primero por recibido.
    await send(mailbox.pcToken, message(2));
    expect(sent.mock.lastCall?.[0]).toMatchObject({ sync: "" });

    await sync(mailbox, "phone", null, 2);
    await send(mailbox.pcToken, message(3, 4000));
    expect(sent.mock.lastCall?.[0]).toMatchObject({ sync: "" });

    await send(mailbox.pcToken, null);
    expect((await send(mailbox.phoneToken, message(1))).pushed).toBe(false);
    expect(sent).toHaveBeenCalledTimes(3);
  });

  it("cabe en el límite de FCM y no lleva un id de solicitud", async () => {
    let data: Record<string, string> = {};
    const notifier = new FcmNotifier({
      serviceAccount: fakeServiceAccount(),
      fetchFn: async (input, init) => {
        if (String(input) === FAKE_TOKEN_URI) {
          return Response.json({ access_token: "falso", expires_in: 3600 });
        }
        expect(String(input)).toContain(FAKE_PROJECT_ID);
        data = (JSON.parse(String(init?.body)) as { message: { data: Record<string, string> } }).message.data;
        return Response.json({ name: "ok" });
      },
    });
    const content = "x".repeat(3600);
    const result = await notifier.send({
      token: "t",
      mailbox: b64urlEncode(randomBytes(16)),
      sync: content,
      expiresAt: Math.floor(Date.now() / 1000) + 60,
    });
    expect(result.pushed).toBe(true);
    expect(Object.keys(data).sort()).toEqual(["m", "sync"]);
    const size = Object.entries(data).reduce((sum, [key, value]) => sum + key.length + value.length, 0);
    expect(size).toBeLessThan(4096);
  });
});
