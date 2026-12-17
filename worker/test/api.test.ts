import { env, reset, runDurableObjectAlarm } from "cloudflare:test";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { b64urlDecodeStrict, hashToken } from "../src/crypto";
import { handleFetch } from "../src/index";
import type { Env } from "../src/mailbox";
import { resetSharedNotifier } from "../src/notifier";
import {
  CREATE_RATE_LIMIT_MAX,
  MAX_BODY_BYTES,
  MAX_PENDING_REQUESTS,
  RATE_LIMIT_MAX,
} from "../src/limits";
import {
  BASE_URL,
  ENROLL_TOKEN,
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
  requestBody,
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
    expect(await hashToken(vectors.phoneToken)).toBe(vectors.phoneTokenHash);
    expect(await hashTokenIndependent(vectors.phoneToken)).toBe(vectors.phoneTokenHash);

    const pcToken = newToken();
    const pcTokenHash = await hashTokenIndependent(pcToken);
    const created = await createMailbox({
      mailbox: vectors.mailbox,
      pcToken,
      phoneToken: vectors.phoneToken,
      pcTokenHash,
      phoneTokenHash: vectors.phoneTokenHash,
    });
    expect(created.mailbox).toBe(vectors.mailbox);

    const now = Math.floor(Date.now() / 1000);
    const pairingResponse = await api(`/v1/mailboxes/${vectors.mailbox}/pairing`, {
      method: "PUT",
      headers: jsonHeaders(created.phoneToken),
      body: JSON.stringify({
        spki: vectors.spki,
        name: vectors.name,
        mac: vectors.pairMac,
        pushToken: "",
      }),
    });
    expect(pairingResponse.status).toBe(204);

    const getPairingResponse = await api(`/v1/mailboxes/${vectors.mailbox}/pairing`, {
      headers: created.pcHeaders,
    });
    expect(getPairingResponse.status).toBe(200);
    expect(await getPairingResponse.json()).toEqual({
      spki: vectors.spki,
      name: vectors.name,
      mac: vectors.pairMac,
    });

    const confirmResponse = await api(`/v1/mailboxes/${vectors.mailbox}/pairing/confirm`, {
      method: "POST",
      headers: created.pcHeaders,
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

  it("crea buzones con ENROLL_TOKEN y rechaza conflictos y cuerpos inválidos", async () => {
    const body = {
      mailbox: newId(),
      pcTokenHash: await hashTokenIndependent(newToken()),
      phoneTokenHash: vectors.phoneTokenHash,
    };
    const created = await api("/v1/mailboxes", {
      method: "POST",
      headers: jsonHeaders(ENROLL_TOKEN),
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
      headers: jsonHeaders(ENROLL_TOKEN),
      body: JSON.stringify(body),
    });
    await expectJsonError(duplicate, 409, "conflict");

    const missingToken = await api("/v1/mailboxes", {
      method: "POST",
      headers: jsonHeaders(),
      body: JSON.stringify(body),
    });
    await expectJsonError(missingToken, 401, "unauthorized");

    const wrongToken = await api("/v1/mailboxes", {
      method: "POST",
      headers: jsonHeaders("otro-token"),
      body: JSON.stringify(body),
    });
    await expectJsonError(wrongToken, 401, "unauthorized");

    await expectJsonError(
      await api("/v1/mailboxes", {
        method: "POST",
        headers: jsonHeaders(ENROLL_TOKEN),
        body: "{",
      }),
      400,
      "bad_request",
    );
    await expectJsonError(
      await api("/v1/mailboxes", {
        method: "POST",
        headers: jsonHeaders(ENROLL_TOKEN),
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
      { ...body, phoneTokenHash: `${vectors.phoneTokenHash}A` },
      { mailbox: body.mailbox, pcTokenHash: body.pcTokenHash },
    ];
    for (const invalid of invalidBodies) {
      await expectJsonError(
        await api("/v1/mailboxes", {
          method: "POST",
          headers: jsonHeaders(ENROLL_TOKEN),
          body: JSON.stringify(invalid),
        }),
        400,
        "bad_request",
      );
    }
  });

  it("responde 503 al crear buzones si falta ENROLL_TOKEN", async () => {
    const noEnrollEnv = Object.create(env) as Env;
    Object.defineProperty(noEnrollEnv, "ENROLL_TOKEN", { value: undefined, enumerable: true });
    const request = new Request(`${BASE_URL}/v1/mailboxes`, {
      method: "POST",
      headers: jsonHeaders(ENROLL_TOKEN),
      body: JSON.stringify({
        mailbox: newId(),
        pcTokenHash: await hashTokenIndependent(newToken()),
        phoneTokenHash: await hashTokenIndependent(newToken()),
      }),
    });
    const response = await handleFetch(request, noEnrollEnv);
    await expectJsonError(response, 503, "service_unavailable");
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

  it("empareja, consulta, confirma y rechaza tokens cruzados y campos inválidos", async () => {
    const mailbox = await createMailbox();

    const before = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
      headers: mailbox.pcHeaders,
    });
    await expectJsonError(before, 404, "not_found");

    const pcOnPhoneRoute = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
      method: "PUT",
      headers: jsonHeaders(mailbox.pcToken),
      body: JSON.stringify({
        spki: vectors.spki,
        name: vectors.name,
        mac: vectors.pairMac,
        pushToken: "",
      }),
    });
    await expectJsonError(pcOnPhoneRoute, 401, "unauthorized");

    const phoneOnPcRoute = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
      headers: mailbox.phoneHeaders,
    });
    await expectJsonError(phoneOnPcRoute, 401, "unauthorized");

    const invalidPairings = [
      { spki: "no-es-spki", name: vectors.name, mac: vectors.pairMac, pushToken: "" },
      { spki: vectors.spki, name: "", mac: vectors.pairMac, pushToken: "" },
      { spki: vectors.spki, name: "x".repeat(257), mac: vectors.pairMac, pushToken: "" },
      { spki: vectors.spki, name: "con\u0000control", mac: vectors.pairMac, pushToken: "" },
      { spki: vectors.spki, name: vectors.name, mac: "corto", pushToken: "" },
      { spki: vectors.spki, name: vectors.name, mac: vectors.pairMac, pushToken: "con espacio" },
      { spki: vectors.spki, name: vectors.name, mac: vectors.pairMac, pushToken: "x".repeat(4097) },
      { spki: vectors.spki, name: vectors.name, mac: vectors.pairMac },
    ];
    for (const invalid of invalidPairings) {
      await expectJsonError(
        await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
          method: "PUT",
          headers: jsonHeaders(mailbox.phoneToken),
          body: JSON.stringify(invalid),
        }),
        400,
        "bad_request",
      );
    }

    await pairMailbox(mailbox);
    const secondPairing = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
      method: "PUT",
      headers: jsonHeaders(mailbox.phoneToken),
      body: JSON.stringify({
        spki: vectors.spki,
        name: vectors.name,
        mac: vectors.pairMac,
        pushToken: "",
      }),
    });
    await expectJsonError(secondPairing, 409, "conflict");

    const got = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing`, {
      headers: mailbox.pcHeaders,
    });
    expect(got.status).toBe(200);
    expect(await got.json()).toEqual({
      spki: vectors.spki,
      name: vectors.name,
      mac: vectors.pairMac,
    });

    const beforeConfirm = await createEnvelope(mailbox, requestBody());
    await expectJsonError(beforeConfirm, 409, "conflict");

    const phoneConfirm = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing/confirm`, {
      method: "POST",
      headers: mailbox.phoneHeaders,
    });
    await expectJsonError(phoneConfirm, 401, "unauthorized");

    await confirmMailbox(mailbox);
    const secondConfirm = await api(`/v1/mailboxes/${mailbox.mailbox}/pairing/confirm`, {
      method: "POST",
      headers: mailbox.pcHeaders,
    });
    expect(secondConfirm.status).toBe(204);

    const afterConfirm = await createEnvelope(mailbox, requestBody());
    expect(afterConfirm.status).toBe(201);

    const unpaired = await createMailbox();
    const confirmWithoutPairing = await api(`/v1/mailboxes/${unpaired.mailbox}/pairing/confirm`, {
      method: "POST",
      headers: unpaired.pcHeaders,
    });
    await expectJsonError(confirmWithoutPairing, 409, "conflict");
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

    const invalidTtls = [now + 29, now + 901, now - 10, now, 1800000000.5, "300"];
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

    const minTtl = await postRequest(mailbox, { expiresAt: now + 30, id: newId() });
    expect(minTtl.response.status).toBe(201);
    const maxTtl = await postRequest(mailbox, { expiresAt: now + 900, id: newId() });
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

    // Límite de 10 pendientes: tres ya existen, se agregan siete y el siguiente se rechaza.
    for (let i = 0; i < MAX_PENDING_REQUESTS - 2; i++) {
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
      return { count: countRows[0]?.c ?? 0, alarm: await state.storage.getAlarm() };
    });
    expect(finalState).toEqual({ count: 0, alarm: null });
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
      headers: jsonHeaders(mailbox.phoneToken),
      body: JSON.stringify({
        spki: vectors.spki,
        name: vectors.name,
        mac: vectors.pairMac,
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
      headers: jsonHeaders(pairingMailbox.phoneToken),
      body: JSON.stringify({
        spki: vectors.spki,
        name: vectors.name,
        mac: vectors.pairMac,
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

  it("limita la creación de buzones con 429", async () => {
    for (let i = 0; i < CREATE_RATE_LIMIT_MAX; i++) {
      const response = await api("/v1/mailboxes", {
        method: "POST",
        headers: jsonHeaders(ENROLL_TOKEN),
        body: JSON.stringify({
          mailbox: newId(),
          pcTokenHash: await hashTokenIndependent(newToken()),
          phoneTokenHash: await hashTokenIndependent(newToken()),
        }),
      });
      expect(response.status).toBe(201);
    }
    const createLimited = await api("/v1/mailboxes", {
      method: "POST",
      headers: jsonHeaders(ENROLL_TOKEN),
      body: JSON.stringify({
        mailbox: newId(),
        pcTokenHash: await hashTokenIndependent(newToken()),
        phoneTokenHash: await hashTokenIndependent(newToken()),
      }),
    });
    await expectJsonError(createLimited, 429, "rate_limited");
    expect(Number(createLimited.headers.get("retry-after"))).toBeGreaterThan(0);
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
    expect(JSON.stringify(payload)).not.toContain(vectors.name);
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
