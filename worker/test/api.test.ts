import { env, listDurableObjectIds, reset, runDurableObjectAlarm, runInDurableObject } from "cloudflare:test";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { b64urlDecodeStrict, hashToken } from "../src/crypto";
import { handleFetch, ipKey } from "../src/index";
import type { Env } from "../src/mailbox";
import { resetSharedNotifier } from "../src/notifier";
import {
  ABANDONED_AFTER_SECONDS,
  ACTIVITY_TOUCH_INTERVAL_SECONDS,
  CREATE_MAX_PER_DAY,
  CREATE_MAX_PER_DAY_PER_IP,
  CREATE_MAX_PER_MINUTE,
  MAX_BODY_BYTES,
  MAX_CONCURRENT_WAITS,
  MAX_PENDING_REQUESTS,
  RATE_LIMIT_MAX,
  WAIT_BUDGET_MS_PER_DAY,
} from "../src/limits";
import {
  BASE_URL,
  enrollHeaders,
  randomIp,
  api,
  bearer,
  confirmMailbox,
  createConfirmedMailbox,
  createMailbox,
  decodeJsonB64,
  expectJsonError,
  expectSecurityHeaders,
  hashTokenIndependent,
  jsonHeaders,
  newId,
  newToken,
  pairMailbox,
  postRequest,
  putResponse,
  readLastUsedAt,
  requestBody,
  revealMailbox,
  setLastUsedAt,
  setPairingExpiresAt,
  setRequestExpiresAt,
  storedPushToken,
  tableNames,
  vectors,
  withMailboxDo,
} from "./helpers";
import {
  FAKE_CLIENT_EMAIL,
  FAKE_PROJECT_ID,
  FAKE_TOKEN_URI,
} from "./fake-service-account";

async function createEnvelope(mailbox: Awaited<ReturnType<typeof createMailbox>>, body: Record<string, unknown>) {
  return api(`/v1/mailboxes/${mailbox.mailbox}/requests`, {
    method: "POST",
    headers: jsonHeaders(mailbox.pcToken),
    body: JSON.stringify(body),
  });
}

describe("API del Worker", () => {
  beforeEach(async () => {
    await reset();
    resetSharedNotifier();
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
    vi.stubGlobal("fetch", async () => {
      throw new Error("fetch no simulado");
    });
  });

  afterEach(async () => {
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
    await reset();
  });

  it("usa los vectores del protocolo para hashes y cuerpos de ejemplo", async () => {
    expect(await hashToken(vectors.pairing.pairToken)).toBe(vectors.pairing.pairTokenHash);
    expect(await hashToken(vectors.phoneToken)).toBe(vectors.phoneTokenHash);
    expect(await hashTokenIndependent(vectors.phoneToken)).toBe(vectors.phoneTokenHash);

    const pcToken = newToken();
    const pcTokenHash = await hashTokenIndependent(pcToken);
    const created = await createMailbox({
      mailbox: vectors.mailbox,
      pcToken,
      pairToken: vectors.pairing.pairToken,
      phoneToken: vectors.phoneToken,
      pcTokenHash,
      pairTokenHash: vectors.pairing.pairTokenHash,
      phoneTokenHash: vectors.phoneTokenHash,
    });
    expect(created.mailbox).toBe(vectors.mailbox);

    const now = Math.floor(Date.now() / 1000);
    const pairingResponse = await api(`/v1/mailboxes/${vectors.mailbox}/pairing`, {
      method: "PUT",
      headers: jsonHeaders(created.pairToken),
      body: JSON.stringify({
        spki: vectors.pairing.offer.spki,
        ephPub: vectors.pairing.offer.ephPub,
        name: vectors.pairing.offer.name,
        mac: vectors.pairing.offer.mac,
        pushToken: "",
      }),
    });
    expect(pairingResponse.status).toBe(204);

    const getPairingResponse = await api(`/v1/mailboxes/${vectors.mailbox}/pairing`, {
      headers: created.pcHeaders,
    });
    expect(getPairingResponse.status).toBe(200);
    expect(await getPairingResponse.json()).toEqual({
      spki: vectors.pairing.offer.spki,
      ephPub: vectors.pairing.offer.ephPub,
      name: vectors.pairing.offer.name,
      mac: vectors.pairing.offer.mac,
    });

    const revealResponse = await api(`/v1/mailboxes/${vectors.mailbox}/pairing/reveal`, {
      method: "PUT",
      headers: jsonHeaders(created.pcToken),
      body: JSON.stringify(vectors.pairing.reveal),
    });
    expect(revealResponse.status).toBe(204);
    const getRevealResponse = await api(`/v1/mailboxes/${vectors.mailbox}/pairing/reveal`, {
      headers: created.pairHeaders,
    });
    expect(getRevealResponse.status).toBe(200);
    expect(await getRevealResponse.json()).toEqual(vectors.pairing.reveal);

    const confirmResponse = await api(`/v1/mailboxes/${vectors.mailbox}/pairing/confirm`, {
      method: "POST",
      headers: jsonHeaders(created.pcToken),
      body: JSON.stringify({ phoneTokenHash: vectors.phoneTokenHash }),
    });
    expect(confirmResponse.status).toBe(204);

    const envelope = {
      id: vectors.envelope.id,
      expiresAt: now + 300,
      nonce: vectors.envelope.nonce,
      box: vectors.envelope.box,
    };
    const createRequestResponse = await api(`/v1/mailboxes/${vectors.mailbox}/requests`, {
      method: "POST",
      headers: jsonHeaders(created.pcToken),
      body: JSON.stringify(envelope),
    });
    expect(createRequestResponse.status).toBe(201);
    expect(await createRequestResponse.json()).toEqual({ pushed: false });

    const listResponse = await api(`/v1/mailboxes/${vectors.mailbox}/requests`, {
      headers: created.phoneHeaders,
    });
    expect(listResponse.status).toBe(200);
    expect(await listResponse.json()).toEqual({ requests: [envelope] });

    const approveResponse = await api(
      `/v1/mailboxes/${vectors.mailbox}/requests/${vectors.envelope.id}/response`,
      {
        method: "PUT",
        headers: jsonHeaders(created.phoneToken),
        body: JSON.stringify(vectors.approve),
      },
    );
    expect(approveResponse.status).toBe(204);

    const getResponseResponse = await api(
      `/v1/mailboxes/${vectors.mailbox}/requests/${vectors.envelope.id}/response`,
      { headers: created.pcHeaders },
    );
    expect(getResponseResponse.status).toBe(200);
    expect(await getResponseResponse.json()).toEqual(vectors.approve);

    const secondId = newId();
    const second = await postRequest(created, {
      id: secondId,
      expiresAt: now + 300,
      nonce: vectors.envelope.nonce,
      box: vectors.envelope.box,
    });
    expect(second.response.status).toBe(201);
    expect((await putResponse(created, secondId, vectors.deny)).status).toBe(204);
    const denyResponse = await api(
      `/v1/mailboxes/${vectors.mailbox}/requests/${secondId}/response`,
      { headers: created.pcHeaders },
    );
    expect(denyResponse.status).toBe(200);
    expect(await denyResponse.json()).toEqual(vectors.deny);
    expect(decodeJsonB64(vectors.deny.body)).toMatchObject({ id: vectors.envelope.id });
  });

  it("crea buzones sin credencial y rechaza conflictos y cuerpos inválidos", async () => {
    const body = {
      mailbox: newId(),
      pcTokenHash: await hashTokenIndependent(newToken()),
      pairTokenHash: vectors.pairing.pairTokenHash,
    };
    const created = await api("/v1/mailboxes", {
      method: "POST",
      headers: enrollHeaders(),
      body: JSON.stringify(body),
    });
    expect(created.status).toBe(201);
    expectSecurityHeaders(created);
    const createdBody = (await created.json()) as { pairingExpiresAt: number };
    const now = Math.floor(Date.now() / 1000);
    expect(createdBody.pairingExpiresAt).toBeGreaterThanOrEqual(now + 295);
    expect(createdBody.pairingExpiresAt).toBeLessThanOrEqual(now + 305);

    const duplicate = await api("/v1/mailboxes", {
      method: "POST",
      headers: enrollHeaders(),
      body: JSON.stringify(body),
    });
    await expectJsonError(duplicate, 409, "conflict");

    // Un cliente anterior todavía manda su token de inscripción: se ignora.
    const oldClient = await api("/v1/mailboxes", {
      method: "POST",
      headers: { ...enrollHeaders(), ...bearer("token-viejo") },
      body: JSON.stringify({ ...body, mailbox: newId() }),
    });
    expect(oldClient.status).toBe(201);

    await expectJsonError(
      await api("/v1/mailboxes", {
        method: "POST",
        headers: enrollHeaders(),
        body: "{",
      }),
      400,
      "bad_request",
    );
    await expectJsonError(
      await api("/v1/mailboxes", {
        method: "POST",
        headers: enrollHeaders(),
        body: "[]",
      }),
      400,
      "bad_request",
    );

    const invalidBodies = [
      { ...body, mailbox: "corto" },
      { ...body, mailbox: vectors.mailbox + "A" },
      { ...body, mailbox: `+${vectors.mailbox.slice(1)}` },
      { ...body, pcTokenHash: "x" },
      { ...body, pairTokenHash: `${vectors.pairing.pairTokenHash}A` },
      { mailbox: body.mailbox, pcTokenHash: body.pcTokenHash },
      { mailbox: newId(), pcTokenHash: body.pcTokenHash, phoneTokenHash: body.pairTokenHash },
    ];
    for (const invalid of invalidBodies) {
      await expectJsonError(
        await api("/v1/mailboxes", {
          method: "POST",
          headers: enrollHeaders(),
          body: JSON.stringify(invalid),
        }),
        400,
        "bad_request",
      );
    }
  });

  it("da 401 idéntico para token inválido y buzón inexistente sin crear almacenamiento", async () => {
    const existing = await createMailbox();
    const invalidTokenResponse = await api(`/v1/mailboxes/${existing.mailbox}/pairing`, {
      headers: bearer(newToken()),
    });
    const nonexistentMailbox = newId();
    const nonexistentResponse = await api(`/v1/mailboxes/${nonexistentMailbox}/pairing`, {
      headers: bearer(newToken()),
    });
    expect(invalidTokenResponse.status).toBe(401);
    expect(nonexistentResponse.status).toBe(401);
    const invalidTokenText = await invalidTokenResponse.text();
    const nonexistentText = await nonexistentResponse.text();
    expect(invalidTokenText).toBe(nonexistentText);
    expect(invalidTokenText).toBe('{"error":"unauthorized"}');
    expectSecurityHeaders(invalidTokenResponse);
    expectSecurityHeaders(nonexistentResponse);

    const absentToken = await api(`/v1/mailboxes/${existing.mailbox}/pairing`);
    expect(absentToken.status).toBe(401);
    expect(await absentToken.text()).toBe('{"error":"unauthorized"}');

    const wrongScheme = await api(`/v1/mailboxes/${existing.mailbox}/pairing`, {
      headers: { authorization: `Basic ${existing.pcToken}` },
    });
    expect(wrongScheme.status).toBe(401);

    const tables = await tableNames(nonexistentMailbox);
    expect(tables).toEqual([]);
    const storageState = await withMailboxDo(nonexistentMailbox, async (_instance, state) => {
      const list = await state.storage.list();
      const alarm = await state.storage.getAlarm();
      return { size: list.size, alarm };
    });
    expect(storageState).toEqual({ size: 0, alarm: null });

    const getExistingWithInvalid = await api(`/v1/mailboxes/${existing.mailbox}/pairing`, {
      headers: bearer(newToken()),
    });
    expect(getExistingWithInvalid.status).toBe(401);
    expect(await getExistingWithInvalid.text()).toBe('{"error":"unauthorized"}');
  });

  it("empareja con oferta y revelación nuevas, valida campos y restringe tokens por etapa", async () => {
    const mailbox = await createMailbox();
    const offer = vectors.pairing.offer;
    const reveal = vectors.pairing.reveal;

    const before = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
      headers: mailbox.pcHeaders,
    });
    await expectJsonError(before, 404, "not_found");
    const revealBefore = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing/reveal`, {
      headers: mailbox.pairHeaders,
    });
    await expectJsonError(revealBefore, 404, "not_found");

    const pairRouteBody = {
      spki: offer.spki,
      ephPub: offer.ephPub,
      name: offer.name,
      mac: offer.mac,
      pushToken: "",
    };
    await expectJsonError(
      await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
        method: "PUT",
        headers: jsonHeaders(mailbox.pcToken),
        body: JSON.stringify(pairRouteBody),
      }),
      401,
      "unauthorized",
    );
    await expectJsonError(
      await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
        method: "PUT",
        headers: jsonHeaders(mailbox.phoneToken),
        body: JSON.stringify(pairRouteBody),
      }),
      401,
      "unauthorized",
    );
    await expectJsonError(
      await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
        headers: mailbox.pairHeaders,
      }),
      401,
      "unauthorized",
    );
    await expectJsonError(
      await api(`/v1/mailboxes/${mailbox.mailbox}/pairing/reveal`, {
        method: "PUT",
        headers: jsonHeaders(mailbox.pcToken),
        body: JSON.stringify(reveal),
      }),
      409,
      "conflict",
    );
    await expectJsonError(
      await api(`/v1/mailboxes/${mailbox.mailbox}/pairing/confirm`, {
        method: "POST",
        headers: jsonHeaders(mailbox.pcToken),
        body: JSON.stringify({ phoneTokenHash: mailbox.phoneTokenHash }),
      }),
      409,
      "conflict",
    );

    const invalidPairings = [
      { ...pairRouteBody, spki: "no-es-spki" },
      { ...pairRouteBody, ephPub: offer.ephPub.slice(0, 42) },
      { ...pairRouteBody, ephPub: `${offer.ephPub}A` },
      { ...pairRouteBody, name: "" },
      { ...pairRouteBody, name: "x".repeat(65) },
      { ...pairRouteBody, name: "con\u0000control" },
      { ...pairRouteBody, name: "con\u0085c1" },
      { ...pairRouteBody, name: "con\nsalto" },
      { ...pairRouteBody, name: "con\u202Emarca" },
      { ...pairRouteBody, name: "con\u00a0espacio" },
      { ...pairRouteBody, mac: "corto" },
      { ...pairRouteBody, pushToken: "con espacio" },
      { ...pairRouteBody, pushToken: "x".repeat(4097) },
      { spki: offer.spki, name: offer.name, mac: offer.mac, pushToken: "" },
    ];
    for (const invalid of invalidPairings) {
      await expectJsonError(
        await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
          method: "PUT",
          headers: jsonHeaders(mailbox.pairToken),
          body: JSON.stringify(invalid),
        }),
        400,
        "bad_request",
      );
    }

    await pairMailbox(mailbox, { pushToken: "token-emparejamiento" });
    const secondPairing = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
      method: "PUT",
      headers: jsonHeaders(mailbox.pairToken),
      body: JSON.stringify(pairRouteBody),
    });
    await expectJsonError(secondPairing, 409, "conflict");

    const got = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
      headers: mailbox.pcHeaders,
    });
    expect(got.status).toBe(200);
    expect(await got.json()).toEqual({
      spki: offer.spki,
      ephPub: offer.ephPub,
      name: offer.name,
      mac: offer.mac,
    });
    await expectJsonError(
      await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
        headers: mailbox.pairHeaders,
      }),
      401,
      "unauthorized",
    );

    await expectJsonError(
      await api(`/v1/mailboxes/${mailbox.mailbox}/pairing/confirm`, {
        method: "POST",
        headers: jsonHeaders(mailbox.pcToken),
        body: JSON.stringify({ phoneTokenHash: mailbox.phoneTokenHash }),
      }),
      409,
      "conflict",
    );

    const revealBeforePut = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing/reveal`, {
      headers: mailbox.pairHeaders,
    });
    await expectJsonError(revealBeforePut, 404, "not_found");
    await expectJsonError(
      await api(`/v1/mailboxes/${mailbox.mailbox}/pairing/reveal`, {
        method: "PUT",
        headers: jsonHeaders(mailbox.pairToken),
        body: JSON.stringify(reveal),
      }),
      401,
      "unauthorized",
    );

    const invalidReveals = [
      { ...reveal, sigPub: reveal.sigPub.slice(0, 42) },
      { ...reveal, sigPub: `${reveal.sigPub}A` },
      { ...reveal, ephPub: reveal.ephPub.slice(0, 42) },
      { ...reveal, nonce: reveal.nonce.slice(0, 42) },
      { ...reveal, nonce: `${reveal.nonce}A` },
      { ...reveal, name: "" },
      { ...reveal, name: "x".repeat(65) },
      { ...reveal, name: "con\u0007control" },
      { ...reveal, name: "con\u200Fmarca" },
      { ...reveal, name: "con\rretorno" },
    ];
    for (const invalid of invalidReveals) {
      await expectJsonError(
        await api(`/v1/mailboxes/${mailbox.mailbox}/pairing/reveal`, {
          method: "PUT",
          headers: jsonHeaders(mailbox.pcToken),
          body: JSON.stringify(invalid),
        }),
        400,
        "bad_request",
      );
    }

    await revealMailbox(mailbox);
    await expectJsonError(
      await api(`/v1/mailboxes/${mailbox.mailbox}/pairing/reveal`, {
        method: "PUT",
        headers: jsonHeaders(mailbox.pcToken),
        body: JSON.stringify(reveal),
      }),
      409,
      "conflict",
    );
    await expectJsonError(
      await api(`/v1/mailboxes/${mailbox.mailbox}/pairing/reveal`, {
        headers: mailbox.pcHeaders,
      }),
      401,
      "unauthorized",
    );
    const gotReveal = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing/reveal`, {
      headers: mailbox.pairHeaders,
    });
    expect(gotReveal.status).toBe(200);
    expect(await gotReveal.json()).toEqual(reveal);

    await expectJsonError(
      await api(`/v1/mailboxes/${mailbox.mailbox}/requests`, {
        method: "POST",
        headers: jsonHeaders(mailbox.pairToken),
        body: JSON.stringify(requestBody()),
      }),
      401,
      "unauthorized",
    );
    await expectJsonError(
      await api(`/v1/mailboxes/${mailbox.mailbox}/push`, {
        method: "PUT",
        headers: jsonHeaders(mailbox.pairToken),
        body: JSON.stringify({ pushToken: "" }),
      }),
      401,
      "unauthorized",
    );
    await expectJsonError(
      await api(`/v1/mailboxes/${mailbox.mailbox}/push`, {
        method: "PUT",
        headers: jsonHeaders(mailbox.phoneToken),
        body: JSON.stringify({ pushToken: "" }),
      }),
      401,
      "unauthorized",
    );
    await expectJsonError(
      await api(`/v1/mailboxes/${mailbox.mailbox}/requests`, {
        headers: mailbox.phoneHeaders,
      }),
      401,
      "unauthorized",
    );
    for (const pairAttempt of [
      () => api(`/v1/mailboxes/${mailbox.mailbox}/requests`, { headers: mailbox.pairHeaders }),
      () =>
        api(`/v1/mailboxes/${mailbox.mailbox}/requests/${vectors.envelope.id}/response`, {
          headers: mailbox.pairHeaders,
        }),
      () =>
        api(`/v1/mailboxes/${mailbox.mailbox}/requests/${vectors.envelope.id}/response`, {
          method: "PUT",
          headers: jsonHeaders(mailbox.pairToken),
          body: JSON.stringify(vectors.approve),
        }),
      () =>
        api(`/v1/mailboxes/${mailbox.mailbox}/requests/${vectors.envelope.id}`, {
          method: "DELETE",
          headers: mailbox.pairHeaders,
        }),
    ]) {
      await expectJsonError(await pairAttempt(), 401, "unauthorized");
    }
    const beforeConfirm = await createEnvelope(mailbox, requestBody());
    await expectJsonError(beforeConfirm, 409, "conflict");

    await expectJsonError(
      await api(`/v1/mailboxes/${mailbox.mailbox}/pairing/confirm`, {
        method: "POST",
        headers: jsonHeaders(mailbox.pcToken),
        body: JSON.stringify({}),
      }),
      400,
      "bad_request",
    );
    await expectJsonError(
      await api(`/v1/mailboxes/${mailbox.mailbox}/pairing/confirm`, {
        method: "POST",
        headers: jsonHeaders(mailbox.phoneToken),
        body: JSON.stringify({ phoneTokenHash: mailbox.phoneTokenHash }),
      }),
      401,
      "unauthorized",
    );

    await confirmMailbox(mailbox);
    await expectJsonError(
      await api(`/v1/mailboxes/${mailbox.mailbox}/pairing/confirm`, {
        method: "POST",
        headers: jsonHeaders(mailbox.pcToken),
        body: JSON.stringify({ phoneTokenHash: mailbox.phoneTokenHash }),
      }),
      409,
      "conflict",
    );

    for (const pairAttempt of [
      () =>
        api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
          method: "PUT",
          headers: jsonHeaders(mailbox.pairToken),
          body: JSON.stringify(pairRouteBody),
        }),
      () =>
        api(`/v1/mailboxes/${mailbox.mailbox}/pairing/reveal`, {
          headers: mailbox.pairHeaders,
        }),
      () => api(`/v1/mailboxes/${mailbox.mailbox}/requests`, { headers: mailbox.pairHeaders }),
      () => api(`/v1/mailboxes/${mailbox.mailbox}`, { method: "DELETE", headers: mailbox.pairHeaders }),
    ]) {
      await expectJsonError(await pairAttempt(), 401, "unauthorized");
    }

    const afterConfirm = await createEnvelope(mailbox, requestBody());
    expect(afterConfirm.status).toBe(201);
    const pushAfterConfirm = await api(`/v1/mailboxes/${mailbox.mailbox}/push`, {
      method: "PUT",
      headers: jsonHeaders(mailbox.phoneToken),
      body: JSON.stringify({ pushToken: "token-nuevo" }),
    });
    expect(pushAfterConfirm.status).toBe(204);
    expect(await storedPushToken(mailbox.mailbox)).toBe("token-nuevo");

    const offerAfterConfirm = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
      headers: mailbox.pcHeaders,
    });
    await expectJsonError(offerAfterConfirm, 404, "not_found");

    const preserved = await createMailbox();
    await pairMailbox(preserved, { pushToken: "token-conservado" });
    await revealMailbox(preserved);
    await confirmMailbox(preserved);
    expect(await storedPushToken(preserved.mailbox)).toBe("token-conservado");
    const stored = await withMailboxDo(preserved.mailbox, (_instance, state) => {
      const rows = state.storage.sql
        .exec<{
          pair_token_hash: string | null;
          phone_token_hash: string | null;
          spki: string | null;
          offer_eph_pub: string | null;
        }>("SELECT pair_token_hash, phone_token_hash, spki, offer_eph_pub FROM meta WHERE id = 1")
        .toArray();
      return rows[0] ?? null;
    });
    expect(stored).not.toBeNull();
    expect(stored?.pair_token_hash).toBeNull();
    expect(stored?.phone_token_hash).not.toBeNull();
    expect(stored?.spki).toBeNull();
    expect(stored?.offer_eph_pub).toBeNull();
  });

  it("actualiza y limpia pushToken por el celular", async () => {
    const mailbox = await createConfirmedMailbox();
    const setResponse = await api(`/v1/mailboxes/${mailbox.mailbox}/push`, {
      method: "PUT",
      headers: jsonHeaders(mailbox.phoneToken),
      body: JSON.stringify({ pushToken: "token-falso-1" }),
    });
    expect(setResponse.status).toBe(204);
    expectSecurityHeaders(setResponse);
    expect(await storedPushToken(mailbox.mailbox)).toBe("token-falso-1");

    const clearResponse = await api(`/v1/mailboxes/${mailbox.mailbox}/push`, {
      method: "PUT",
      headers: jsonHeaders(mailbox.phoneToken),
      body: JSON.stringify({ pushToken: "" }),
    });
    expect(clearResponse.status).toBe(204);
    expect(await storedPushToken(mailbox.mailbox)).toBe("");

    const pcAttempt = await api(`/v1/mailboxes/${mailbox.mailbox}/push`, {
      method: "PUT",
      headers: jsonHeaders(mailbox.pcToken),
      body: JSON.stringify({ pushToken: "token-falso" }),
    });
    await expectJsonError(pcAttempt, 401, "unauthorized");

    const invalidPush = await api(`/v1/mailboxes/${mailbox.mailbox}/push`, {
      method: "PUT",
      headers: jsonHeaders(mailbox.phoneToken),
      body: JSON.stringify({ pushToken: "mal token" }),
    });
    await expectJsonError(invalidPush, 400, "bad_request");

    const missing = await api(`/v1/mailboxes/${mailbox.mailbox}/push`, {
      method: "PUT",
      headers: jsonHeaders(mailbox.phoneToken),
      body: JSON.stringify({}),
    });
    await expectJsonError(missing, 400, "bad_request");
  });

  it("gestiona solicitudes, límites de vigencia y pendientes, y lista solo pendientes", async () => {
    const mailbox = await createConfirmedMailbox();
    const now = Math.floor(Date.now() / 1000);

    const valid = await postRequest(mailbox, { expiresAt: now + 60 });
    expect(valid.response.status).toBe(201);
    expect(await valid.response.json()).toEqual({ pushed: false });

    const invalidTtls = [now + 20, now + 910, now - 10, now, 1800000000.5, "300"];
    for (const expiresAt of invalidTtls) {
      const bad = await api(`/v1/mailboxes/${mailbox.mailbox}/requests`, {
        method: "POST",
        headers: jsonHeaders(mailbox.pcToken),
        body: JSON.stringify({
          id: newId(),
          expiresAt,
          nonce: vectors.envelope.nonce,
          box: vectors.envelope.box,
        }),
      });
      await expectJsonError(bad, 400, "bad_request");
    }

    // Dentro de los 5 s de tolerancia entre relojes.
    const minTtl = await postRequest(mailbox, { expiresAt: now + 28, id: newId() });
    expect(minTtl.response.status).toBe(201);
    const maxTtl = await postRequest(mailbox, { expiresAt: now + 903, id: newId() });
    expect(maxTtl.response.status).toBe(201);

    const invalidFields = [
      { ...requestBody(), id: "corto" },
      { ...requestBody(), nonce: vectors.envelope.nonce.slice(0, 12) },
      { ...requestBody(), box: "corto" },
      { ...requestBody(), extra: true, id: "no-b64!" },
    ];
    for (const invalid of invalidFields) {
      await expectJsonError(
        await createEnvelope(mailbox, invalid),
        400,
        "bad_request",
      );
    }

    const duplicate = await postRequest(mailbox, { id: valid.body.id, expiresAt: now + 60 });
    await expectJsonError(duplicate.response, 409, "conflict");

    const phoneCreate = await api(`/v1/mailboxes/${mailbox.mailbox}/requests`, {
      method: "POST",
      headers: jsonHeaders(mailbox.phoneToken),
      body: JSON.stringify(requestBody()),
    });
    await expectJsonError(phoneCreate, 401, "unauthorized");

    const list = await api(`/v1/mailboxes/${mailbox.mailbox}/requests`, {
      headers: mailbox.phoneHeaders,
    });
    expect(list.status).toBe(200);
    const listBody = (await list.json()) as {
      requests: { id: string; expiresAt: number; nonce: string; box: string }[];
    };
    expect(listBody.requests.map((item) => item.id)).toContain(valid.body.id);
    expect(listBody.requests.map((item) => item.id)).toContain(minTtl.body.id);
    expect(listBody.requests.map((item) => item.id)).toContain(maxTtl.body.id);

    const pcList = await api(`/v1/mailboxes/${mailbox.mailbox}/requests`, {
      headers: mailbox.pcHeaders,
    });
    await expectJsonError(pcList, 401, "unauthorized");

    const answeredId = valid.body.id;
    expect((await putResponse(mailbox, answeredId)).status).toBe(204);
    const listAfterAnswer = (await (
      await api(`/v1/mailboxes/${mailbox.mailbox}/requests`, { headers: mailbox.phoneHeaders })
    ).json()) as { requests: { id: string }[] };
    expect(listAfterAnswer.requests.map((item) => item.id)).not.toContain(answeredId);

    // Límite de 10 guardadas: hay tres, y la respondida también ocupa lugar hasta
    // que el PC la borra. Se agregan siete y la siguiente se rechaza.
    for (let i = 0; i < MAX_PENDING_REQUESTS - 3; i++) {
      const created = await postRequest(mailbox, { expiresAt: now + 120 });
      expect(created.response.status).toBe(201);
    }
    const overLimit = await postRequest(mailbox, { expiresAt: now + 120 });
    await expectJsonError(overLimit.response, 429, "too_many_pending");

    expect(
      (
        await api(`/v1/mailboxes/${mailbox.mailbox}/requests/${minTtl.body.id}`, {
          method: "DELETE",
          headers: mailbox.pcHeaders,
        })
      ).status,
    ).toBe(204);
    const afterDelete = await postRequest(mailbox, { expiresAt: now + 120 });
    expect(afterDelete.response.status).toBe(201);
  });

  it("acepta cada respuesta una sola vez y resuelve carreras de dos PUT", async () => {
    const mailbox = await createConfirmedMailbox();
    const request = await postRequest(mailbox);
    expect(request.response.status).toBe(201);

    const [approveResult, denyResult] = await Promise.all([
      putResponse(mailbox, request.body.id, vectors.approve),
      putResponse(mailbox, request.body.id, vectors.deny),
    ]);
    const statuses = [approveResult.status, denyResult.status].sort((a, b) => a - b);
    expect(statuses).toEqual([204, 409]);
    expectSecurityHeaders(approveResult);
    expectSecurityHeaders(denyResult);

    const winner = await api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${request.body.id}/response`,
      { headers: mailbox.pcHeaders },
    );
    expect(winner.status).toBe(200);
    const winnerBody = (await winner.json()) as { body: string; alg: string; sig: string };
    expect([vectors.approve, vectors.deny]).toContainEqual(winnerBody);

    const secondPut = await putResponse(mailbox, request.body.id, vectors.approve);
    await expectJsonError(secondPut, 409, "conflict");

    const nonexistent = await putResponse(mailbox, newId(), vectors.approve);
    await expectJsonError(nonexistent, 404, "not_found");

    const invalidBody = await api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${request.body.id}/response`,
      {
        method: "PUT",
        headers: jsonHeaders(mailbox.phoneToken),
        body: JSON.stringify({ ...vectors.approve, alg: "RS256" }),
      },
    );
    await expectJsonError(invalidBody, 400, "bad_request");

    const pcAttempt = await api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${request.body.id}/response`,
      {
        method: "PUT",
        headers: jsonHeaders(mailbox.pcToken),
        body: JSON.stringify(vectors.approve),
      },
    );
    await expectJsonError(pcAttempt, 401, "unauthorized");
  });

  it("acepta y entrega tal cual una respuesta automática ES256A de la v2", async () => {
    const mailbox = await createConfirmedMailbox();
    const request = await postRequest(mailbox);
    expect(request.response.status).toBe(201);

    const auto = vectors.v2.approveAuto;
    expect(auto.alg).toBe("ES256A");
    const put = await putResponse(mailbox, request.body.id, auto);
    expect(put.status).toBe(204);

    const got = await api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${request.body.id}/response`,
      { headers: mailbox.pcHeaders },
    );
    expect(got.status).toBe(200);
    expect(await got.json()).toEqual(auto);
  });

  it("consulta respuestas, valida wait y despierta una espera larga sin sondear", async () => {
    const mailbox = await createConfirmedMailbox();
    const pending = await postRequest(mailbox);

    const waitZero = await api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${pending.body.id}/response?wait=0`,
      { headers: mailbox.pcHeaders },
    );
    expect(waitZero.status).toBe(204);
    expectSecurityHeaders(waitZero);

    for (const rawWait of ["-1", "26", "abc", "1.5", "", "01"]) {
      const invalid = await api(
        `/v1/mailboxes/${mailbox.mailbox}/requests/${pending.body.id}/response?wait=${rawWait}`,
        { headers: mailbox.pcHeaders },
      );
      await expectJsonError(invalid, 400, "bad_request");
    }
    const duplicateWait = await api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${pending.body.id}/response?wait=1&wait=2`,
      { headers: mailbox.pcHeaders },
    );
    await expectJsonError(duplicateWait, 400, "bad_request");

    const missingRequest = await api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${newId()}/response`,
      { headers: mailbox.pcHeaders },
    );
    await expectJsonError(missingRequest, 404, "not_found");

    const phoneGet = await api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${pending.body.id}/response`,
      { headers: mailbox.phoneHeaders },
    );
    await expectJsonError(phoneGet, 401, "unauthorized");

    const started = Date.now();
    const waitingPromise = api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${pending.body.id}/response?wait=25`,
      { headers: mailbox.pcHeaders },
    );
    await new Promise((resolve) => setTimeout(resolve, 50));
    const waitingCountWhileWaiting = await withMailboxDo(
      mailbox.mailbox,
      (instance) =>
        (instance as unknown as { waitersById: Map<string, unknown> }).waitersById.size,
    );
    expect(waitingCountWhileWaiting).toBe(1);

    const put = await putResponse(mailbox, pending.body.id, vectors.approve);
    expect(put.status).toBe(204);
    const waitedResponse = await waitingPromise;
    expect(waitedResponse.status).toBe(200);
    expect(Date.now() - started).toBeLessThan(5000);
    expect(await waitedResponse.json()).toEqual(vectors.approve);

    const noWaiters = await withMailboxDo(
      mailbox.mailbox,
      (instance) =>
        (instance as unknown as { waitersById: Map<string, unknown> }).waitersById.size,
    );
    expect(noWaiters).toBe(0);

    const repeatGet = await api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${pending.body.id}/response`,
      { headers: mailbox.pcHeaders },
    );
    expect(repeatGet.status).toBe(200);
    expect(await repeatGet.json()).toEqual(vectors.approve);

    const timeoutRequest = await postRequest(mailbox);
    const timeoutStarted = Date.now();
    const timeoutResponse = await api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${timeoutRequest.body.id}/response?wait=1`,
      { headers: mailbox.pcHeaders },
    );
    expect(timeoutResponse.status).toBe(204);
    expect(Date.now() - timeoutStarted).toBeGreaterThanOrEqual(800);
    expect(
      await withMailboxDo(
        mailbox.mailbox,
        (instance) =>
          (instance as unknown as { waitersById: Map<string, unknown> }).waitersById.size,
      ),
    ).toBe(0);

    const expiringRequest = await postRequest(mailbox);
    expect(expiringRequest.response.status).toBe(201);
    await setRequestExpiresAt(
      mailbox.mailbox,
      expiringRequest.body.id,
      Math.floor(Date.now() / 1000) + 2,
    );
    const expiringStarted = Date.now();
    const expiringWait = await api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${expiringRequest.body.id}/response?wait=10`,
      { headers: mailbox.pcHeaders },
    );
    await expectJsonError(expiringWait, 410, "gone");
    expect(Date.now() - expiringStarted).toBeLessThan(5000);
    expect(
      await withMailboxDo(
        mailbox.mailbox,
        (instance) =>
          (instance as unknown as { waitersById: Map<string, unknown> }).waitersById.size,
      ),
    ).toBe(0);

    const deleteResponse = await api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${timeoutRequest.body.id}`,
      { method: "DELETE", headers: mailbox.pcHeaders },
    );
    expect(deleteResponse.status).toBe(204);
    const deleteAgain = await api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${timeoutRequest.body.id}`,
      { method: "DELETE", headers: mailbox.pcHeaders },
    );
    expect(deleteAgain.status).toBe(204);
    const afterDelete = await api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${timeoutRequest.body.id}/response`,
      { headers: mailbox.pcHeaders },
    );
    await expectJsonError(afterDelete, 404, "not_found");
  });

  it("cancela una espera al abortar el cliente y limpia las esperas abandonadas", async () => {
    const mailbox = await createConfirmedMailbox();
    const request = await postRequest(mailbox);
    const controller = new AbortController();
    const abortableRequest = new Request(
      `${BASE_URL}/v1/mailboxes/${mailbox.mailbox}/requests/${request.body.id}/response?wait=25`,
      { headers: mailbox.pcHeaders, signal: controller.signal },
    );
    const waiting = handleFetch(abortableRequest, env);
    await new Promise((resolve) => setTimeout(resolve, 50));
    expect(
      await withMailboxDo(
        mailbox.mailbox,
        (instance) =>
          (instance as unknown as { waitersById: Map<string, unknown> }).waitersById.size,
      ),
    ).toBe(1);
    controller.abort();
    const cancelled = await waiting;
    expect(cancelled.status).toBe(204);
    expect(
      await withMailboxDo(
        mailbox.mailbox,
        (instance) =>
          (instance as unknown as { waitersById: Map<string, unknown> }).waitersById.size,
      ),
    ).toBe(0);
  });

  it("acota las esperas simultáneas y el tiempo de espera diario de un buzón", async () => {
    const mailbox = await createConfirmedMailbox();
    const request = await postRequest(mailbox);
    const path = `/v1/mailboxes/${mailbox.mailbox}/requests/${request.body.id}/response?wait=`;
    const get = (wait: number): Promise<Response> => api(`${path}${wait}`, { headers: mailbox.pcHeaders });
    const waiting = Array.from({ length: MAX_CONCURRENT_WAITS }, () => get(25));
    await new Promise((resolve) => setTimeout(resolve, 100));
    let started = Date.now();
    expect((await get(25)).status).toBe(204);
    expect(Date.now() - started).toBeLessThan(2000);
    expect((await putResponse(mailbox, request.body.id, vectors.approve)).status).toBe(204);
    for (const response of await Promise.all(waiting)) expect(response.status).toBe(200);

    const waited = (): Promise<{ start: number; count: number } | undefined> =>
      withMailboxDo(mailbox.mailbox, (_instance, state) => state.storage.kv.get("waited"));
    const used = await waited();
    expect(used!.count).toBeGreaterThanOrEqual(MAX_CONCURRENT_WAITS * 50);

    // Sin cupo responde al tiro, pero la respuesta del celular sigue llegando.
    const next = await postRequest(mailbox);
    const nextPath = `/v1/mailboxes/${mailbox.mailbox}/requests/${next.body.id}/response?wait=`;
    await withMailboxDo(mailbox.mailbox, (_instance, state) =>
      state.storage.kv.put("waited", { start: used!.start, count: WAIT_BUDGET_MS_PER_DAY }),
    );
    started = Date.now();
    expect((await api(`${nextPath}10`, { headers: mailbox.pcHeaders })).status).toBe(204);
    expect(Date.now() - started).toBeLessThan(2000);
    expect((await putResponse(mailbox, next.body.id, vectors.approve)).status).toBe(204);
    expect((await api(`${nextPath}10`, { headers: mailbox.pcHeaders })).status).toBe(200);

    // Al día siguiente vuelve a esperar.
    const another = await postRequest(mailbox);
    await withMailboxDo(mailbox.mailbox, (_instance, state) =>
      state.storage.kv.put("waited", { start: used!.start - 86_400_000, count: WAIT_BUDGET_MS_PER_DAY }),
    );
    started = Date.now();
    const again = await api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${another.body.id}/response?wait=1`,
      { headers: mailbox.pcHeaders },
    );
    expect(again.status).toBe(204);
    expect(Date.now() - started).toBeGreaterThanOrEqual(800);
  });

  it("no deja datos en un buzón borrado durante una espera", async () => {
    const mailbox = await createConfirmedMailbox();
    const request = await postRequest(mailbox);
    const waiting = api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${request.body.id}/response?wait=25`,
      { headers: mailbox.pcHeaders },
    );
    await new Promise((resolve) => setTimeout(resolve, 50));
    expect(
      (await api(`/v1/mailboxes/${mailbox.mailbox}`, { method: "DELETE", headers: mailbox.pcHeaders })).status,
    ).toBe(204);
    await waiting;
    expect(
      await withMailboxDo(mailbox.mailbox, (_instance, state) => [...state.storage.kv.list()].length),
    ).toBe(0);
  });

  it("despierta la espera al cancelar la solicitud con DELETE", async () => {
    const mailbox = await createConfirmedMailbox();
    const request = await postRequest(mailbox);
    const waiting = api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${request.body.id}/response?wait=25`,
      { headers: mailbox.pcHeaders },
    );
    await new Promise((resolve) => setTimeout(resolve, 50));
    const deleted = await api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${request.body.id}`,
      { method: "DELETE", headers: mailbox.pcHeaders },
    );
    expect(deleted.status).toBe(204);
    const response = await waiting;
    await expectJsonError(response, 404, "not_found");
  });

  it("vence por lectura aunque la alarma se atrase", async () => {
    const mailbox = await createConfirmedMailbox();
    const now = Math.floor(Date.now() / 1000);

    const getExpired = await postRequest(mailbox, { expiresAt: now + 60 });
    await setRequestExpiresAt(mailbox.mailbox, getExpired.body.id, now - 5);
    const getResponse = await api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${getExpired.body.id}/response`,
      { headers: mailbox.pcHeaders },
    );
    await expectJsonError(getResponse, 410, "gone");
    const getAfter = await api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${getExpired.body.id}/response`,
      { headers: mailbox.pcHeaders },
    );
    await expectJsonError(getAfter, 404, "not_found");

    const putExpired = await postRequest(mailbox, { expiresAt: now + 60 });
    await setRequestExpiresAt(mailbox.mailbox, putExpired.body.id, now - 5);
    const putResult = await putResponse(mailbox, putExpired.body.id);
    await expectJsonError(putResult, 410, "gone");

    const listExpired = await postRequest(mailbox, { expiresAt: now + 60 });
    const listPending = await postRequest(mailbox, { expiresAt: now + 120 });
    await setRequestExpiresAt(mailbox.mailbox, listExpired.body.id, now - 5);
    const listed = await api(`/v1/mailboxes/${mailbox.mailbox}/requests`, {
      headers: mailbox.phoneHeaders,
    });
    expect(listed.status).toBe(200);
    const listedBody = (await listed.json()) as { requests: { id: string }[] };
    expect(listedBody.requests.map((item) => item.id)).toContain(listPending.body.id);
    expect(listedBody.requests.map((item) => item.id)).not.toContain(listExpired.body.id);
  });

  it("vence por alarma, borra solicitud y respuesta, y reprograma la siguiente", async () => {
    const mailbox = await createConfirmedMailbox();
    const now = Math.floor(Date.now() / 1000);
    const first = await postRequest(mailbox, { expiresAt: now + 120 });
    const second = await postRequest(mailbox, { expiresAt: now + 240 });
    expect((await putResponse(mailbox, first.body.id)).status).toBe(204);

    const stub = env.MAILBOX.get(env.MAILBOX.idFromName(mailbox.mailbox));
    const beforeAlarm = await withMailboxDo(mailbox.mailbox, (_instance, state) =>
      state.storage.getAlarm(),
    );
    expect(beforeAlarm).toBe(first.body.expiresAt * 1000);

    await setRequestExpiresAt(mailbox.mailbox, first.body.id, now - 10);
    const ran = await runDurableObjectAlarm(stub);
    expect(ran).toBe(true);

    const stateAfter = await withMailboxDo(mailbox.mailbox, async (_instance, state) => {
      const rows = state.storage.sql
        .exec<{ id: string; response_body: string | null }>(
          "SELECT id, response_body FROM requests",
        )
        .toArray();
      return { rows: [...rows], alarm: await state.storage.getAlarm() };
    });
    expect(stateAfter.rows.map((row) => row.id)).toEqual([second.body.id]);
    expect(stateAfter.rows[0]?.response_body).toBeNull();
    expect(stateAfter.alarm).toBe(second.body.expiresAt * 1000);

    await setRequestExpiresAt(mailbox.mailbox, second.body.id, now - 1);
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    const finalState = await withMailboxDo(mailbox.mailbox, async (_instance, state) => {
      const countRows = state.storage.sql
        .exec<{ c: number }>("SELECT COUNT(*) AS c FROM requests")
        .toArray();
      const metaRows = state.storage.sql
        .exec<{ last_used_at: number }>("SELECT last_used_at FROM meta WHERE id = 1")
        .toArray();
      return {
        count: countRows[0]?.c ?? 0,
        alarm: await state.storage.getAlarm(),
        lastUsed: metaRows[0]?.last_used_at ?? null,
      };
    });
    expect(finalState.count).toBe(0);
    expect(finalState.lastUsed).not.toBeNull();
    expect(finalState.alarm).toBe((finalState.lastUsed! + ABANDONED_AFTER_SECONDS) * 1000);
  });

  it("deja salir el error de reprogramación dentro de alarm()", async () => {
    const mailbox = await createConfirmedMailbox();
    const now = Math.floor(Date.now() / 1000);
    const request = await postRequest(mailbox, { expiresAt: now + 120 });
    expect(request.response.status).toBe(201);
    const rejected = await withMailboxDo(mailbox.mailbox, async (instance, state) => {
      const storage = state.storage as unknown as { setAlarm: (time: number) => Promise<void> };
      const original = storage.setAlarm.bind(state.storage);
      storage.setAlarm = async () => {
        throw new Error("fallo simulado de alarma");
      };
      try {
        await instance.alarm();
        return false;
      } catch {
        return true;
      } finally {
        storage.setAlarm = original;
      }
    });
    expect(rejected).toBe(true);
  });

  it("vence el emparejamiento sin confirmar por lectura y por alarma y borra el buzón", async () => {
    const mailbox = await createMailbox();
    const now = Math.floor(Date.now() / 1000);
    await setPairingExpiresAt(mailbox.mailbox, now - 5);
    const putExpired = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
      method: "PUT",
      headers: jsonHeaders(mailbox.pairToken),
      body: JSON.stringify({
        spki: vectors.pairing.offer.spki,
        ephPub: vectors.pairing.offer.ephPub,
        name: vectors.pairing.offer.name,
        mac: vectors.pairing.offer.mac,
        pushToken: "",
      }),
    });
    await expectJsonError(putExpired, 410, "gone");
    expect(await tableNames(mailbox.mailbox)).toEqual([]);
    const afterDelete = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
      headers: mailbox.pcHeaders,
    });
    await expectJsonError(afterDelete, 401, "unauthorized");

    const byAlarm = await createMailbox();
    await pairMailbox(byAlarm);
    await setPairingExpiresAt(byAlarm.mailbox, now - 5);
    const stub = env.MAILBOX.get(env.MAILBOX.idFromName(byAlarm.mailbox));
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    expect(await tableNames(byAlarm.mailbox)).toEqual([]);
    const alarmState = await withMailboxDo(byAlarm.mailbox, async (_instance, state) => {
      const list = await state.storage.list();
      return { size: list.size, alarm: await state.storage.getAlarm() };
    });
    expect(alarmState).toEqual({ size: 0, alarm: null });
    const afterAlarm = await api(`/v1/mailboxes/${byAlarm.mailbox}/pairing`, {
      headers: byAlarm.pcHeaders,
    });
    await expectJsonError(afterAlarm, 401, "unauthorized");
  });

  it("borra todo el buzón con token de PC o de celular y permite recrearlo", async () => {
    const mailbox = await createConfirmedMailbox({ pushToken: "token-falso" });
    const request = await postRequest(mailbox);
    expect((await putResponse(mailbox, request.body.id)).status).toBe(204);

    const deleted = await api(`/v1/mailboxes/${mailbox.mailbox}`, {
      method: "DELETE",
      headers: mailbox.pcHeaders,
    });
    expect(deleted.status).toBe(204);
    expectSecurityHeaders(deleted);
    expect(await tableNames(mailbox.mailbox)).toEqual([]);
    const stateAfter = await withMailboxDo(mailbox.mailbox, async (_instance, state) => {
      const list = await state.storage.list();
      return { size: list.size, alarm: await state.storage.getAlarm() };
    });
    expect(stateAfter).toEqual({ size: 0, alarm: null });

    for (const headers of [mailbox.pcHeaders, mailbox.phoneHeaders]) {
      const gone = await api(`/v1/mailboxes/${mailbox.mailbox}`, {
        method: "DELETE",
        headers,
      });
      await expectJsonError(gone, 401, "unauthorized");
    }
    const oldRequest = await api(
      `/v1/mailboxes/${mailbox.mailbox}/requests/${request.body.id}/response`,
      { headers: mailbox.pcHeaders },
    );
    await expectJsonError(oldRequest, 401, "unauthorized");

    const recreated = await createMailbox({
      mailbox: mailbox.mailbox,
      pcToken: newToken(),
      phoneToken: newToken(),
    });
    expect(recreated.mailbox).toBe(mailbox.mailbox);
    const pairing = await api(`/v1/mailboxes/${recreated.mailbox}/pairing`, {
      headers: recreated.pcHeaders,
    });
    await expectJsonError(pairing, 404, "not_found");

    const byPhone = await createConfirmedMailbox();
    const deletedByPhone = await api(`/v1/mailboxes/${byPhone.mailbox}`, {
      method: "DELETE",
      headers: byPhone.phoneHeaders,
    });
    expect(deletedByPhone.status).toBe(204);
    await expectJsonError(
      await api(`/v1/mailboxes/${byPhone.mailbox}/pairing`, { headers: byPhone.pcHeaders }),
      401,
      "unauthorized",
    );
  });

  it("rechaza tokens cruzados entre buzones distintos", async () => {
    const first = await createConfirmedMailbox();
    const second = await createConfirmedMailbox();
    const firstRequest = await postRequest(first);
    const secondRequest = await postRequest(second);

    const cases: { path: string; method?: string; headers: Record<string, string>; body?: string }[] = [
      { path: `/v1/mailboxes/${second.mailbox}/pairing`, headers: first.pcHeaders },
      { path: `/v1/mailboxes/${second.mailbox}/requests`, headers: first.phoneHeaders },
      { path: `/v1/mailboxes/${second.mailbox}/requests`, method: "POST", headers: jsonHeaders(first.pcToken), body: JSON.stringify(requestBody()) },
      {
        path: `/v1/mailboxes/${second.mailbox}/requests/${secondRequest.body.id}/response`,
        method: "PUT",
        headers: jsonHeaders(first.phoneToken),
        body: JSON.stringify(vectors.approve),
      },
      {
        path: `/v1/mailboxes/${second.mailbox}/requests/${secondRequest.body.id}/response`,
        headers: first.pcHeaders,
      },
      {
        path: `/v1/mailboxes/${second.mailbox}/requests/${secondRequest.body.id}`,
        method: "DELETE",
        headers: first.pcHeaders,
      },
      { path: `/v1/mailboxes/${second.mailbox}`, method: "DELETE", headers: first.pcHeaders },
      { path: `/v1/mailboxes/${first.mailbox}/requests/${firstRequest.body.id}/response`, headers: second.pcHeaders },
      { path: `/v1/mailboxes/${first.mailbox}/requests/${firstRequest.body.id}/response`, method: "PUT", headers: jsonHeaders(second.phoneToken), body: JSON.stringify(vectors.deny) },
      { path: `/v1/mailboxes/${first.mailbox}`, method: "DELETE", headers: first.phoneHeaders },
    ];
    // El último caso usa el token correcto; se verifica aparte.
    for (const item of cases.slice(0, -1)) {
      const response = await api(item.path, {
        method: item.method ?? "GET",
        headers: item.headers,
        body: item.body,
      });
      await expectJsonError(response, 401, "unauthorized");
    }
    const validDelete = await api(cases[cases.length - 1]!.path, {
      method: "DELETE",
      headers: first.phoneHeaders,
    });
    expect(validDelete.status).toBe(204);
  });

  it("limita la frecuencia por buzón con 429", async () => {
    const mailbox = await createMailbox();
    for (let i = 0; i < RATE_LIMIT_MAX; i++) {
      const response = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
        headers: mailbox.pcHeaders,
      });
      expect(response.status).toBe(404);
    }
    const limited = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
      headers: mailbox.pcHeaders,
    });
    await expectJsonError(limited, 429, "rate_limited");
    expect(Number(limited.headers.get("retry-after"))).toBeGreaterThan(0);
  });

  it("separa el cupo de frecuencia entre PC y celular", async () => {
    const exhaustPc = async (
      mailbox: Awaited<ReturnType<typeof createMailbox>>,
    ): Promise<Response> => {
      let limited: Response | null = null;
      for (let i = 0; i < RATE_LIMIT_MAX + 10; i++) {
        const response = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
          headers: mailbox.pcHeaders,
        });
        if (response.status === 429) {
          limited = response;
          break;
        }
        expect([200, 404]).toContain(response.status);
      }
      expect(limited).not.toBeNull();
      await expectJsonError(limited!, 429, "rate_limited");
      return limited!;
    };

    const pairingMailbox = await createMailbox();
    await exhaustPc(pairingMailbox);
    const phonePairing = await api(`/v1/mailboxes/${pairingMailbox.mailbox}/pairing`, {
      method: "PUT",
      headers: jsonHeaders(pairingMailbox.pairToken),
      body: JSON.stringify({
        spki: vectors.pairing.offer.spki,
        ephPub: vectors.pairing.offer.ephPub,
        name: vectors.pairing.offer.name,
        mac: vectors.pairing.offer.mac,
        pushToken: "",
      }),
    });
    expect(phonePairing.status).toBe(204);

    const responseMailbox = await createConfirmedMailbox();
    const request = await postRequest(responseMailbox);
    expect(request.response.status).toBe(201);
    await exhaustPc(responseMailbox);
    const phoneResponse = await putResponse(responseMailbox, request.body.id);
    expect(phoneResponse.status).toBe(204);
    expectSecurityHeaders(phoneResponse);
    const storedResponse = await withMailboxDo(responseMailbox.mailbox, (_instance, state) => {
      const rows = state.storage.sql
        .exec<{ response_body: string | null }>("SELECT response_body FROM requests WHERE id = ?", request.body.id)
        .toArray();
      return rows[0]?.response_body ?? null;
    });
    expect(storedResponse).toBe(vectors.approve.body);
  });

  const newMailboxBody = async (): Promise<string> =>
    JSON.stringify({
      mailbox: newId(),
      pcTokenHash: await hashTokenIndependent(newToken()),
      pairTokenHash: await hashTokenIndependent(newToken()),
    });

  it("limita los buzones que crea una misma IP, sin gastar el cupo global ni el de otras", async () => {
    const ip = randomIp();
    const post = async (from: string): Promise<Response> =>
      api("/v1/mailboxes", { method: "POST", headers: enrollHeaders(from), body: await newMailboxBody() });
    let limited: Response | undefined;
    let created = 0;
    while (limited === undefined && created <= 10) {
      const response = await post(ip);
      if (response.status === 429) limited = response;
      else {
        expect(response.status).toBe(201);
        created++;
      }
    }
    expect(created).toBe(10);
    await expectJsonError(limited!, 429, "rate_limited");
    expect(limited!.headers.get("retry-after")).toBe("60");
    const limiter = env.ENROLL_LIMITER.get(env.ENROLL_LIMITER.idFromName("enroll"));
    // El tope global por minuto también es 10: se libera para probar solo el de la IP.
    await runInDurableObject(limiter, (_instance, state) => {
      state.storage.kv.delete("minute");
    });
    expect((await post(randomIp())).status).toBe(201);
    const counted = await runInDurableObject(limiter, (_instance, state) =>
      state.storage.kv.get<{ count: number }>("day"),
    );
    expect(counted?.count).toBe(11);
  });

  it("limita los buzones que crea una misma IP en el día, sin guardar la IP", async () => {
    const limiter = env.ENROLL_LIMITER.get(env.ENROLL_LIMITER.idFromName("enroll"));
    const freeMinute = (): Promise<void> =>
      runInDurableObject(limiter, (_instance, state) => {
        state.storage.kv.delete("minute");
      });
    const ip = randomIp();
    for (let i = 0; i < CREATE_MAX_PER_DAY_PER_IP; i++) {
      await freeMinute();
      expect((await limiter.consume(ip)).retryAfter).toBe(0);
    }
    await freeMinute();
    const limited = await limiter.consume(ip);
    expect(limited.retryAfter).toBeGreaterThan(0);
    expect(limited.retryAfter).toBeLessThanOrEqual(86_400);
    expect((await limiter.consume(randomIp())).retryAfter).toBe(0);
    await runInDurableObject(limiter, (_instance, state) => {
      expect(state.storage.kv.get<{ count: number }>("day")?.count).toBe(CREATE_MAX_PER_DAY_PER_IP + 1);
      expect(JSON.stringify([...state.storage.kv.list()])).not.toContain(ip);
      // Al cambiar el día se borran la sal y los hash.
      const salt = state.storage.kv.get<{ start: number; value: string }>("salt")!;
      state.storage.kv.put("salt", { ...salt, start: salt.start - 86_400_000 });
    });
    expect((await limiter.consume(ip)).retryAfter).toBe(0);
    await runInDurableObject(limiter, (_instance, state) => {
      expect([...state.storage.kv.list({ prefix: "ip:" })]).toHaveLength(1);
    });
  });

  it("no crea buzones desde el formulario o fetch sin CORS de otra página", async () => {
    const before = (await listDurableObjectIds(env.MAILBOX)).length;
    for (const type of ["text/plain", "application/x-www-form-urlencoded", "text/plain; x=application/json"]) {
      const response = await api("/v1/mailboxes", {
        method: "POST",
        headers: { ...enrollHeaders(), "content-type": type },
        body: await newMailboxBody(),
      });
      await expectJsonError(response, 415, "unsupported_media_type");
    }
    const preflight = await api("/v1/mailboxes", {
      method: "OPTIONS",
      headers: { origin: "https://otra.example", "access-control-request-method": "POST" },
    });
    expect(preflight.headers.get("access-control-allow-origin")).toBeNull();
    expect((await listDurableObjectIds(env.MAILBOX)).length).toBe(before);
    const withCharset = await api("/v1/mailboxes", {
      method: "POST",
      headers: { ...enrollHeaders(), "content-type": "application/json; charset=utf-8" },
      body: await newMailboxBody(),
    });
    expect(withCharset.status).toBe(201);
  });

  it("limita los buzones de todo el Worker por minuto y por día, sin crear el sobrante", async () => {
    const limiter = env.ENROLL_LIMITER.get(env.ENROLL_LIMITER.idFromName("enroll"));
    const cases = [
      { key: "minute", ms: 60_000, max: CREATE_MAX_PER_MINUTE },
      { key: "day", ms: 86_400_000, max: CREATE_MAX_PER_DAY },
    ];
    for (const { key, ms, max } of cases) {
      const fill = (count: number): Promise<void> =>
        runInDurableObject(limiter, (_instance, state) => {
          for (const other of cases) state.storage.kv.delete(other.key);
          const now = Date.now();
          state.storage.kv.put(key, { start: now - (now % ms), count });
        });
      const send = async (): Promise<Response> =>
        api("/v1/mailboxes", { method: "POST", headers: enrollHeaders(), body: await newMailboxBody() });
      await fill(max - 1);
      expect((await send()).status).toBe(201);
      await fill(max);
      const before = (await listDurableObjectIds(env.MAILBOX)).length;
      const limited = await send();
      await expectJsonError(limited, 429, "rate_limited");
      const retryAfter = Number(limited.headers.get("retry-after"));
      expect(retryAfter).toBeGreaterThan(0);
      expect(retryAfter).toBeLessThanOrEqual(ms / 1000);
      expect((await listDurableObjectIds(env.MAILBOX)).length).toBe(before);
      // Una ventana anterior ya no cuenta.
      await runInDurableObject(limiter, (_instance, state) => {
        const now = Date.now();
        state.storage.kv.put(key, { start: now - (now % ms) - ms, count: max });
      });
      expect((await send()).status).toBe(201);
    }
  });

  it("agrupa IPv6 por /64 para los cupos", () => {
    const key = (ip?: string): string =>
      ipKey(new Request(BASE_URL, ip === undefined ? {} : { headers: { "cf-connecting-ip": ip } }));
    expect(key("203.0.113.7")).toBe("203.0.113.7");
    expect(key()).toBe("unknown");
    expect(key("2001:db8:1:2:3:4:5:6")).toBe("2001:db8:1:2::/64");
    expect(key("2001:DB8:0001:2::9")).toBe("2001:db8:1:2::/64");
    expect(key("2001:db8::1")).toBe("2001:db8:0:0::/64");
    expect(key("2001:db8:1:3::9")).not.toBe(key("2001:db8:1:2::9"));
    expect(key("::1")).toBe("0:0:0:0::/64");
  });

  it("limita el cuerpo a 64 KiB aunque falte Content-Length y sin CORS", async () => {
    const mailbox = await createConfirmedMailbox();

    const validSmall = JSON.stringify({ pushToken: "a".repeat(100) });
    const paddingNeeded = MAX_BODY_BYTES - new TextEncoder().encode(validSmall).length;
    const exactByteLength = validSmall + " ".repeat(paddingNeeded);
    expect(new TextEncoder().encode(exactByteLength).length).toBe(MAX_BODY_BYTES);

    const streamRequest = (payload: string, headers: Record<string, string>): Request => {
      const bytes = new TextEncoder().encode(payload);
      const stream = new ReadableStream<Uint8Array>({
        start(controller) {
          const midpoint = Math.floor(bytes.length / 2);
          controller.enqueue(bytes.subarray(0, midpoint));
          controller.enqueue(bytes.subarray(midpoint));
          controller.close();
        },
      });
      const init = {
        method: "PUT",
        headers,
        body: stream,
        duplex: "half",
      } as RequestInit & { duplex: string };
      return new Request(`${BASE_URL}/v1/mailboxes/${mailbox.mailbox}/push`, init);
    };

    const okRequest = streamRequest(exactByteLength, {
      authorization: `Bearer ${mailbox.phoneToken}`,
      "content-type": "application/json",
    });
    expect(okRequest.headers.get("content-length")).toBeNull();
    const okResponse = await handleFetch(okRequest, env);
    expect(okResponse.status).toBe(204);

    const tooBigPayload = exactByteLength + " ";
    const tooBigRequest = streamRequest(tooBigPayload, {
      authorization: `Bearer ${mailbox.phoneToken}`,
      "content-type": "application/json",
    });
    expect(tooBigRequest.headers.get("content-length")).toBeNull();
    const tooBigResponse = await handleFetch(tooBigRequest, env);
    await expectJsonError(tooBigResponse, 413, "payload_too_large");

    const declaredTooBig = new Request(`${BASE_URL}/v1/mailboxes/${mailbox.mailbox}/push`, {
      method: "PUT",
      headers: {
        authorization: `Bearer ${mailbox.phoneToken}`,
        "content-type": "application/json",
      },
      body: tooBigPayload,
    });
    const declaredResponse = await handleFetch(declaredTooBig, env);
    await expectJsonError(declaredResponse, 413, "payload_too_large");

    const bodylessStream = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(new TextEncoder().encode("x".repeat(MAX_BODY_BYTES + 1)));
        controller.close();
      },
    });
    const bodylessRequest = new Request(
      `${BASE_URL}/v1/mailboxes/${mailbox.mailbox}/pairing/confirm`,
      {
        method: "POST",
        headers: mailbox.pcHeaders,
        body: bodylessStream,
        duplex: "half",
      } as RequestInit & { duplex: string },
    );
    const bodylessResponse = await handleFetch(bodylessRequest, env);
    await expectJsonError(bodylessResponse, 413, "payload_too_large");

    const options = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
      method: "OPTIONS",
      headers: {
        origin: "https://ajeno.test",
        "access-control-request-method": "GET",
      },
    });
    expect(options.status).toBe(405);
    expectSecurityHeaders(options);

    const notFound = await api("/otra/ruta");
    await expectJsonError(notFound, 404, "not_found");

    const invalidPathMailbox = await api("/v1/mailboxes/no-valido/pairing", {
      headers: mailbox.pcHeaders,
    });
    await expectJsonError(invalidPathMailbox, 400, "bad_request");

    const invalidPathId = await api(`/v1/mailboxes/${mailbox.mailbox}/requests/corto/response`, {
      headers: mailbox.pcHeaders,
    });
    await expectJsonError(invalidPathId, 400, "bad_request");
  });

  it("registra solo la ruta y la clase del error en 500", async () => {
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {});
    const secretMessage = "mensaje-secreto-del-error";
    const secretToken = newToken();
    try {
      const brokenEnv = Object.create(env) as Env;
      Object.defineProperty(brokenEnv, "MAILBOX", {
        value: {
          idFromName: () => ({ toString: () => "id-secreto" }),
          get: () => {
            throw new Error(secretMessage);
          },
        },
        enumerable: true,
      });
      const request = new Request(
        `${BASE_URL}/v1/mailboxes/${newId()}/pairing`,
        { headers: bearer(secretToken) },
      );
      const response = await handleFetch(request, brokenEnv);
      await expectJsonError(response, 500, "internal_error");
      expect(errorSpy).toHaveBeenCalledTimes(1);
      const logged = (errorSpy.mock.calls[0] ?? []).map((value) => String(value)).join(" ");
      expect(logged).toContain("getPairing");
      expect(logged).toContain("Error");
      expect(logged).not.toContain(secretMessage);
      expect(logged).not.toContain(request.url);
      expect(logged).not.toContain(secretToken);
    } finally {
      errorSpy.mockRestore();
    }
  });

  it("limita por IP antes de llegar al Durable Object y responde 429 con Retry-After", async () => {
    const idsBefore = await listDurableObjectIds(env.MAILBOX);
    const seenKeys: string[] = [];
    const fakeEnv = Object.create(env) as Env;
    Object.defineProperty(fakeEnv, "IP_RATE_LIMITER", {
      value: {
        limit: async (options: { key: string }) => {
          seenKeys.push(options.key);
          return { success: false };
        },
      },
      enumerable: true,
    });
    const request = new Request(`${BASE_URL}/v1/mailboxes/${newId()}/pairing`, {
      headers: {
        ...bearer(newToken()),
        "cf-connecting-ip": "203.0.113.10",
      },
    });
    const response = await handleFetch(request, fakeEnv);
    await expectJsonError(response, 429, "rate_limited");
    expect(response.headers.get("retry-after")).toBe("60");
    expect(seenKeys).toEqual(["203.0.113.10"]);
    const idsAfter = await listDurableObjectIds(env.MAILBOX);
    expect(idsAfter.length).toBe(idsBefore.length);
  });

  it("deja seguir la petición si el binding de IP falla o no existe", async () => {
    const override = (value: unknown): Env => {
      const custom = Object.create(env) as Env;
      Object.defineProperty(custom, "IP_RATE_LIMITER", { value, enumerable: true });
      return custom;
    };
    const send = (customEnv: Env, ip: string): Promise<Response> => {
      const request = new Request(`${BASE_URL}/v1/mailboxes/${newId()}/pairing`, {
        headers: { ...bearer(newToken()), "cf-connecting-ip": ip },
      });
      return handleFetch(request, customEnv);
    };

    await expectJsonError(await send(override(undefined), "198.51.100.1"), 401, "unauthorized");
    await expectJsonError(
      await send(
        override({
          limit: async () => {
            throw new Error("binding roto");
          },
        }),
        "198.51.100.2",
      ),
      401,
      "unauthorized",
    );
    const seen: string[] = [];
    await expectJsonError(
      await send(
        override({
          limit: async (options: { key: string }) => {
            seen.push(options.key);
            return { success: true };
          },
        }),
        "198.51.100.3",
      ),
      401,
      "unauthorized",
    );
    expect(seen).toEqual(["198.51.100.3"]);
  });

  it("tiene el binding local de rate limiting disponible", async () => {
    expect(env.IP_RATE_LIMITER).toBeDefined();
    const outcome = await env.IP_RATE_LIMITER!.limit({ key: `prueba-${newId()}` });
    expect(outcome.success).toBe(true);
  });

  it("programa la alarma a 180 días y actualiza la marca de uso como mucho una vez al día", async () => {
    const mailbox = await createConfirmedMailbox();
    const now = Math.floor(Date.now() / 1000);
    const initialLastUsed = await readLastUsedAt(mailbox.mailbox);
    expect(initialLastUsed).not.toBeNull();
    expect(initialLastUsed!).toBeGreaterThanOrEqual(now - 2);
    expect(initialLastUsed!).toBeLessThanOrEqual(now + 1);
    expect(
      await withMailboxDo(mailbox.mailbox, (_instance, state) => state.storage.getAlarm()),
    ).toBe((initialLastUsed! + ABANDONED_AFTER_SECONDS) * 1000);

    const recent = now - ACTIVITY_TOUCH_INTERVAL_SECONDS + 300;
    await setLastUsedAt(mailbox.mailbox, recent);
    const recentResponse = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
      headers: mailbox.pcHeaders,
    });
    await expectJsonError(recentResponse, 404, "not_found");
    expect(await readLastUsedAt(mailbox.mailbox)).toBe(recent);

    const stale = now - 2 * ACTIVITY_TOUCH_INTERVAL_SECONDS;
    await setLastUsedAt(mailbox.mailbox, stale);
    const invalidResponse = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
      headers: bearer(newToken()),
    });
    await expectJsonError(invalidResponse, 401, "unauthorized");
    expect(await readLastUsedAt(mailbox.mailbox)).toBe(stale);

    const beforeTouch = Math.floor(Date.now() / 1000);
    const touchedResponse = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
      headers: mailbox.pcHeaders,
    });
    await expectJsonError(touchedResponse, 404, "not_found");
    const updated = await readLastUsedAt(mailbox.mailbox);
    expect(updated).not.toBeNull();
    expect(updated!).toBeGreaterThanOrEqual(beforeTouch);
    expect(updated!).toBeLessThanOrEqual(Math.floor(Date.now() / 1000) + 1);
    expect(
      await withMailboxDo(mailbox.mailbox, (_instance, state) => state.storage.getAlarm()),
    ).toBe((updated! + ABANDONED_AFTER_SECONDS) * 1000);

    const secondResponse = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
      headers: mailbox.pcHeaders,
    });
    await expectJsonError(secondResponse, 404, "not_found");
    expect(await readLastUsedAt(mailbox.mailbox)).toBe(updated);
  });

  it("borra por alarma un buzón confirmado abandonado 180 días y no lo borra antes", async () => {
    const mailbox = await createConfirmedMailbox();
    const now = Math.floor(Date.now() / 1000);
    const stub = env.MAILBOX.get(env.MAILBOX.idFromName(mailbox.mailbox));

    const almostAbandoned = now - ABANDONED_AFTER_SECONDS + 60;
    await setLastUsedAt(mailbox.mailbox, almostAbandoned);
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    expect(await tableNames(mailbox.mailbox)).toContain("meta");
    expect(
      await withMailboxDo(mailbox.mailbox, (_instance, state) => state.storage.getAlarm()),
    ).toBe((almostAbandoned + ABANDONED_AFTER_SECONDS) * 1000);

    await setLastUsedAt(mailbox.mailbox, now - ABANDONED_AFTER_SECONDS - 5);
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    expect(await tableNames(mailbox.mailbox)).toEqual([]);
    const finalState = await withMailboxDo(mailbox.mailbox, async (_instance, state) => {
      const list = await state.storage.list();
      return { size: list.size, alarm: await state.storage.getAlarm() };
    });
    expect(finalState).toEqual({ size: 0, alarm: null });
    const oldToken = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
      headers: mailbox.pcHeaders,
    });
    await expectJsonError(oldToken, 401, "unauthorized");
  });

  it("permite borrar con pairToken o PC antes de confirmar, no con phoneToken", async () => {
    const withPair = await createMailbox();
    await pairMailbox(withPair);
    const deletePair = await api(`/v1/mailboxes/${withPair.mailbox}`, {
      method: "DELETE",
      headers: withPair.pairHeaders,
    });
    expect(deletePair.status).toBe(204);
    expect(await tableNames(withPair.mailbox)).toEqual([]);

    const withPc = await createMailbox();
    const deletePc = await api(`/v1/mailboxes/${withPc.mailbox}`, {
      method: "DELETE",
      headers: withPc.pcHeaders,
    });
    expect(deletePc.status).toBe(204);

    const withPhone = await createMailbox();
    const deletePhone = await api(`/v1/mailboxes/${withPhone.mailbox}`, {
      method: "DELETE",
      headers: withPhone.phoneHeaders,
    });
    await expectJsonError(deletePhone, 401, "unauthorized");
  });
});

describe("Push por FCM en la API", () => {
  beforeEach(async () => {
    await reset();
    resetSharedNotifier();
    vi.unstubAllGlobals();
  });

  afterEach(async () => {
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
    await reset();
  });

  it("envía push con FCM simulado exitoso y solo con m e id", async () => {
    const calls: { url: string; init: RequestInit | undefined }[] = [];
    vi.stubGlobal("fetch", async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      calls.push({ url, init });
      if (url === FAKE_TOKEN_URI) {
        return new Response(JSON.stringify({ access_token: "access-falso", expires_in: 3600 }), {
          status: 200,
          headers: { "content-type": "application/json" },
        });
      }
      if (url === `https://fcm.googleapis.com/v1/projects/${FAKE_PROJECT_ID}/messages:send`) {
        return new Response(JSON.stringify({ name: "projects/x/messages/1" }), {
          status: 200,
          headers: { "content-type": "application/json" },
        });
      }
      throw new Error(`URL inesperada: ${url}`);
    });

    const mailbox = await createConfirmedMailbox({ pushToken: "fcm-token-falso" });
    const created = await postRequest(mailbox);
    expect(created.response.status).toBe(201);
    expect(await created.response.json()).toEqual({ pushed: true });

    const fcmCall = calls.find((call) => call.url.includes("messages:send"));
    expect(fcmCall).toBeDefined();
    expect(calls.some((call) => call.url === FAKE_TOKEN_URI)).toBe(true);
    const headers = new Headers(fcmCall?.init?.headers);
    expect(headers.get("authorization")).toBe("Bearer access-falso");
    expect(headers.get("content-type")).toBe("application/json");
    const payload = JSON.parse(String(fcmCall?.init?.body)) as {
      message: {
        token: string;
        data: Record<string, string>;
        android: { priority: string; ttl: string };
      };
    };
    expect(payload.message.token).toBe("fcm-token-falso");
    expect(payload.message.data).toEqual({ m: mailbox.mailbox, id: created.body.id });
    expect(payload.message.android.priority).toBe("high");
    expect(payload.message.android.ttl).toMatch(/^\d+s$/);
    expect(Object.keys(payload.message).sort()).toEqual(["android", "data", "token"]);
    expect(JSON.stringify(payload)).not.toContain(vectors.pairing.offer.name);
    expect(JSON.stringify(payload)).not.toContain(FAKE_TOKEN_URI);
    expect(JSON.stringify(payload)).not.toContain("oauth");

    const tokenCall = calls.find((call) => call.url === FAKE_TOKEN_URI);
    const tokenForm = new URLSearchParams(String(tokenCall?.init?.body));
    expect(tokenForm.get("grant_type")).toBe("urn:ietf:params:oauth:grant-type:jwt-bearer");
    const assertion = tokenForm.get("assertion");
    expect(assertion?.split(".")).toHaveLength(3);
    const [jwtHeader, jwtClaims] = assertion!.split(".");
    const decodePart = (part: string): unknown => {
      const bytes = b64urlDecodeStrict(part);
      if (bytes === null) throw new Error("jwt inválido");
      return JSON.parse(new TextDecoder().decode(bytes));
    };
    expect(decodePart(jwtHeader ?? "")).toEqual({ alg: "RS256", typ: "JWT" });
    const claims = decodePart(jwtClaims ?? "") as Record<string, unknown>;
    expect(claims.iss).toBe(FAKE_CLIENT_EMAIL);
    expect(claims.scope).toBe("https://www.googleapis.com/auth/firebase.messaging");
    expect(claims.aud).toBe(FAKE_TOKEN_URI);
  });

  it("un error de FCM no hace fallar la solicitud y conserva el token", async () => {
    vi.stubGlobal("fetch", async (input: RequestInfo | URL) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (url === FAKE_TOKEN_URI) {
        return new Response(JSON.stringify({ access_token: "access-falso", expires_in: 3600 }), {
          status: 200,
          headers: { "content-type": "application/json" },
        });
      }
      return new Response(JSON.stringify({ error: { code: 500, status: "INTERNAL" } }), {
        status: 500,
        headers: { "content-type": "application/json" },
      });
    });
    const mailbox = await createConfirmedMailbox({ pushToken: "token-con-error" });
    const created = await postRequest(mailbox);
    expect(created.response.status).toBe(201);
    expect(await created.response.json()).toEqual({ pushed: false });
    expect(await storedPushToken(mailbox.mailbox)).toBe("token-con-error");
    const listed = await api(`/v1/mailboxes/${mailbox.mailbox}/requests`, {
      headers: mailbox.phoneHeaders,
    });
    const listedBody = (await listed.json()) as { requests: { id: string }[] };
    expect(listedBody.requests.map((item) => item.id)).toContain(created.body.id);
  });

  it("borra el pushToken si FCM responde UNREGISTERED", async () => {
    let fcmCalls = 0;
    vi.stubGlobal("fetch", async (input: RequestInfo | URL) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (url === FAKE_TOKEN_URI) {
        return new Response(JSON.stringify({ access_token: "access-falso", expires_in: 3600 }), {
          status: 200,
          headers: { "content-type": "application/json" },
        });
      }
      fcmCalls += 1;
      return new Response(
        JSON.stringify({
          error: {
            code: 404,
            message: "Requested entity was not found.",
            status: "NOT_FOUND",
            details: [
              {
                "@type": "type.googleapis.com/google.firebase.fcm.v1.FcmError",
                errorCode: "UNREGISTERED",
              },
            ],
          },
        }),
        { status: 404, headers: { "content-type": "application/json" } },
      );
    });
    const mailbox = await createConfirmedMailbox({ pushToken: "token-muerto" });
    const first = await postRequest(mailbox);
    expect(first.response.status).toBe(201);
    expect(await first.response.json()).toEqual({ pushed: false });
    expect(await storedPushToken(mailbox.mailbox)).toBe("");
    const callsAfterFirst = fcmCalls;

    const second = await postRequest(mailbox);
    expect(second.response.status).toBe(201);
    expect(await second.response.json()).toEqual({ pushed: false });
    expect(fcmCalls).toBe(callsAfterFirst);
  });

  it("devuelve pushed:false si falta FCM_SERVICE_ACCOUNT", async () => {
    const fetchSpy = vi.fn(async () => {
      throw new Error("no debería llamar a fetch");
    });
    vi.stubGlobal("fetch", fetchSpy);
    const mailbox = await createConfirmedMailbox({ pushToken: "token-sin-secreto" });
    const noFcmEnv = Object.create(env) as Env;
    Object.defineProperty(noFcmEnv, "FCM_SERVICE_ACCOUNT", { value: undefined, enumerable: true });
    const body = requestBody();
    const request = new Request(`${BASE_URL}/v1/mailboxes/${mailbox.mailbox}/requests`, {
      method: "POST",
      headers: jsonHeaders(mailbox.pcToken),
      body: JSON.stringify(body),
    });
    const response = await handleFetch(request, noFcmEnv);
    expect(response.status).toBe(201);
    expect(await response.json()).toEqual({ pushed: false });
    expect(fetchSpy).not.toHaveBeenCalled();
  });

  it("corta el push a los 4 s y responde 201 con pushed:false", async () => {
    const never = new Promise<Response>(() => {});
    const fetchSpy = vi.fn((_input: RequestInfo | URL, _init?: RequestInit) => never);
    vi.stubGlobal("fetch", fetchSpy);
    const mailbox = await createConfirmedMailbox({ pushToken: "token-lento" });
    const started = Date.now();
    const created = await postRequest(mailbox);
    const elapsed = Date.now() - started;
    expect(created.response.status).toBe(201);
    expect(await created.response.json()).toEqual({ pushed: false });
    expect(elapsed).toBeGreaterThanOrEqual(3800);
    expect(elapsed).toBeLessThan(6000);
    expect(fetchSpy).toHaveBeenCalled();
    const listed = await api(`/v1/mailboxes/${mailbox.mailbox}/requests`, {
      headers: mailbox.phoneHeaders,
    });
    expect(listed.status).toBe(200);
    const listedBody = (await listed.json()) as { requests: { id: string }[] };
    expect(listedBody.requests.map((item) => item.id)).toContain(created.body.id);
  }, 15000);
});
