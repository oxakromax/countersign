import { DurableObject } from "cloudflare:workers";
import { b64urlDecodeStrict, constantTimeEqual } from "./crypto";
import {
  CREATE_RATE_LIMIT_MAX,
  CREATE_RATE_WINDOW_MS,
  MAX_PENDING_REQUESTS,
  PAIRING_TTL_SECONDS,
  RATE_LIMIT_MAX,
  RATE_WINDOW_MS,
  REQUEST_MAX_TTL_SECONDS,
  REQUEST_MIN_TTL_SECONDS,
} from "./limits";
import type {
  AuthRole,
  DoResult,
  RequestEnvelope,
  ResponsePayload,
  WaitOutcome,
} from "./types";
import { doFail, doOk } from "./types";

export interface Env {
  MAILBOX: DurableObjectNamespace<Mailbox>;
  ENROLL_LIMITER: DurableObjectNamespace<EnrollLimiter>;
  ENROLL_TOKEN?: string;
  FCM_SERVICE_ACCOUNT?: string;
}

type MetaRow = {
  id: number;
  pc_token_hash: string;
  phone_token_hash: string;
  pairing_expires_at: number | null;
  confirmed: number;
  spki: string | null;
  name: string | null;
  mac: string | null;
  push_token: string;
  created_at: number;
};

type RequestRow = {
  id: string;
  expires_at: number;
  nonce: string;
  box: string;
  response_body: string | null;
  response_alg: string | null;
  response_sig: string | null;
  created_at: number;
};

type PendingRow = {
  id: string;
  expires_at: number;
  nonce: string;
  box: string;
};

interface Waiter {
  waitId: string;
  requestId: string;
  expiresAtMs: number;
  expiryDeadline: boolean;
  timer: ReturnType<typeof setTimeout> | null;
  settled: boolean;
  resolve: (outcome: WaitOutcome) => void;
}

function isMissingTable(error: unknown): boolean {
  return /no such table/i.test(String(error));
}

export class Mailbox extends DurableObject<Env> {
  private waitersByRequest = new Map<string, Map<string, Waiter>>();
  private waitersById = new Map<string, Waiter>();
  private scheduling: Promise<void> = Promise.resolve();

  private get sql(): SqlStorage {
    return this.ctx.storage.sql;
  }

  private getMeta(): MetaRow | null {
    try {
      const rows = this.sql
        .exec<MetaRow>(
          "SELECT id, pc_token_hash, phone_token_hash, pairing_expires_at, confirmed, spki, name, mac, push_token, created_at FROM meta WHERE id = 1",
        )
        .toArray();
      return rows.length > 0 ? (rows[0] ?? null) : null;
    } catch (error) {
      if (isMissingTable(error)) return null;
      throw error;
    }
  }

  private getRequestRow(id: string): RequestRow | null {
    try {
      const rows = this.sql
        .exec<RequestRow>(
          "SELECT id, expires_at, nonce, box, response_body, response_alg, response_sig, created_at FROM requests WHERE id = ?",
          id,
        )
        .toArray();
      return rows.length > 0 ? (rows[0] ?? null) : null;
    } catch (error) {
      if (isMissingTable(error)) return null;
      throw error;
    }
  }

  private createSchema(): void {
    this.sql.exec(
      "CREATE TABLE IF NOT EXISTS meta (id INTEGER PRIMARY KEY CHECK (id = 1), pc_token_hash TEXT NOT NULL, phone_token_hash TEXT NOT NULL, pairing_expires_at INTEGER, confirmed INTEGER NOT NULL DEFAULT 0, spki TEXT, name TEXT, mac TEXT, push_token TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL)",
    );
    this.sql.exec(
      "CREATE TABLE IF NOT EXISTS requests (id TEXT PRIMARY KEY, expires_at INTEGER NOT NULL, nonce TEXT NOT NULL, box TEXT NOT NULL, response_body TEXT, response_alg TEXT, response_sig TEXT, created_at INTEGER NOT NULL)",
    );
    this.sql.exec("CREATE INDEX IF NOT EXISTS idx_requests_expires ON requests(expires_at)");
    this.sql.exec("CREATE TABLE IF NOT EXISTS rate_events (role TEXT NOT NULL, ts INTEGER NOT NULL)");
    this.sql.exec("CREATE INDEX IF NOT EXISTS idx_rate_events_role_ts ON rate_events(role, ts)");
  }

  private authenticate(tokenHash: string, role: AuthRole): MetaRow | null {
    const meta = this.getMeta();
    if (meta === null) return null;
    const incoming = b64urlDecodeStrict(tokenHash);
    const storedPc = b64urlDecodeStrict(meta.pc_token_hash);
    const storedPhone = b64urlDecodeStrict(meta.phone_token_hash);
    if (incoming === null || storedPc === null || storedPhone === null) return null;
    const matchesPc = constantTimeEqual(incoming, storedPc);
    const matchesPhone = constantTimeEqual(incoming, storedPhone);
    const allowed = role === "pc" ? matchesPc : role === "phone" ? matchesPhone : matchesPc || matchesPhone;
    return allowed ? meta : null;
  }

  private isPairingExpired(meta: MetaRow, nowMs: number): boolean {
    const nowSec = Math.floor(nowMs / 1000);
    return (
      meta.confirmed === 0 &&
      meta.pairing_expires_at !== null &&
      meta.pairing_expires_at <= nowSec
    );
  }

  private checkRate(nowMs: number, role: "pc" | "phone"): number | null {
    try {
      this.sql.exec(
        "DELETE FROM rate_events WHERE role = ? AND ts <= ?",
        role,
        nowMs - RATE_WINDOW_MS,
      );
      const countRows = this.sql
        .exec<{ c: number }>("SELECT COUNT(*) AS c FROM rate_events WHERE role = ?", role)
        .toArray();
      const count = countRows.length > 0 ? (countRows[0]?.c ?? 0) : 0;
      if (count >= RATE_LIMIT_MAX) {
        const oldestRows = this.sql
          .exec<{ ts: number | null }>("SELECT MIN(ts) AS ts FROM rate_events WHERE role = ?", role)
          .toArray();
        const oldest = oldestRows.length > 0 ? (oldestRows[0]?.ts ?? null) : null;
        if (oldest !== null) {
          return Math.max(1, Math.ceil((oldest + RATE_WINDOW_MS - nowMs) / 1000));
        }
        return 1;
      }
      this.sql.exec("INSERT INTO rate_events (role, ts) VALUES (?, ?)", role, nowMs);
      return null;
    } catch (error) {
      if (isMissingTable(error)) return null;
      throw error;
    }
  }

  private countPending(nowSec: number): number {
    const rows = this.sql
      .exec<{ c: number }>(
        "SELECT COUNT(*) AS c FROM requests WHERE response_body IS NULL AND expires_at > ?",
        nowSec,
      )
      .toArray();
    return rows.length > 0 ? (rows[0]?.c ?? 0) : 0;
  }

  private expireRequests(nowMs: number): boolean {
    const nowSec = Math.floor(nowMs / 1000);
    let expired: { id: string }[] = [];
    try {
      expired = this.sql
        .exec<{ id: string }>("SELECT id FROM requests WHERE expires_at <= ?", nowSec)
        .toArray();
    } catch (error) {
      if (isMissingTable(error)) return false;
      throw error;
    }
    if (expired.length === 0) return false;
    this.sql.exec("DELETE FROM requests WHERE expires_at <= ?", nowSec);
    for (const row of expired) {
      this.notifyWaiters(row.id, { kind: "expired" });
    }
    return true;
  }

  private applySchedule(): Promise<void> {
    const run = async (): Promise<void> => {
      let next: number | null = null;
      try {
        const meta = this.getMeta();
        if (meta === null) {
          await this.ctx.storage.deleteAlarm();
          return;
        }
        if (meta.confirmed === 0 && meta.pairing_expires_at !== null) {
          next = meta.pairing_expires_at;
        }
        const nowSec = Math.floor(Date.now() / 1000);
        const rows = this.sql
          .exec<{ next: number | null }>(
            "SELECT MIN(expires_at) AS next FROM requests WHERE expires_at > ?",
            nowSec,
          )
          .toArray();
        const requestNext = rows.length > 0 ? (rows[0]?.next ?? null) : null;
        if (requestNext !== null && (next === null || requestNext < next)) {
          next = requestNext;
        }
      } catch (error) {
        if (!isMissingTable(error)) throw error;
        next = null;
      }
      if (next === null) {
        await this.ctx.storage.deleteAlarm();
      } else {
        await this.ctx.storage.setAlarm(next * 1000);
      }
    };
    const nextSchedule = this.scheduling.then(run, run);
    this.scheduling = nextSchedule.catch(() => {});
    return nextSchedule;
  }

  private reschedule(): Promise<void> {
    return this.applySchedule().catch(() => {});
  }

  private settleWaiter(waiter: Waiter, outcome: WaitOutcome): void {
    if (waiter.settled) return;
    waiter.settled = true;
    if (waiter.timer !== null) {
      clearTimeout(waiter.timer);
      waiter.timer = null;
    }
    this.waitersById.delete(waiter.waitId);
    const forRequest = this.waitersByRequest.get(waiter.requestId);
    if (forRequest !== undefined) {
      forRequest.delete(waiter.waitId);
      if (forRequest.size === 0) this.waitersByRequest.delete(waiter.requestId);
    }
    waiter.resolve(outcome);
  }

  private notifyWaiters(requestId: string, outcome: WaitOutcome): void {
    const forRequest = this.waitersByRequest.get(requestId);
    if (forRequest === undefined) return;
    for (const waiter of [...forRequest.values()]) {
      this.settleWaiter(waiter, outcome);
    }
  }

  private notifyAllWaiters(outcome: WaitOutcome): void {
    for (const waiter of [...this.waitersById.values()]) {
      this.settleWaiter(waiter, outcome);
    }
  }

  private onWaiterTimer(waiter: Waiter): void {
    if (waiter.settled) return;
    if (waiter.expiryDeadline) {
      const nowMs = Math.max(Date.now(), waiter.expiresAtMs);
      this.expireRequests(nowMs);
      void this.reschedule();
      this.settleWaiter(waiter, { kind: "expired" });
      return;
    }
    this.settleWaiter(waiter, { kind: "timeout" });
  }

  private async deleteEverything(propagateScheduleError = false): Promise<void> {
    this.notifyAllWaiters({ kind: "deleted" });
    try {
      this.sql.exec("DROP TABLE IF EXISTS requests");
      this.sql.exec("DROP TABLE IF EXISTS meta");
      this.sql.exec("DROP TABLE IF EXISTS rate_events");
    } catch (error) {
      if (!isMissingTable(error)) throw error;
    }
    await this.ctx.storage.deleteAll();
    if (propagateScheduleError) {
      await this.applySchedule();
    } else {
      await this.reschedule();
    }
  }

  async create(input: {
    mailbox: string;
    pcTokenHash: string;
    phoneTokenHash: string;
  }): Promise<DoResult<{ pairingExpiresAt: number }>> {
    const nowMs = Date.now();
    const nowSec = Math.floor(nowMs / 1000);
    const existing = this.getMeta();
    if (existing !== null) {
      if (this.isPairingExpired(existing, nowMs)) {
        await this.deleteEverything();
      } else {
        return doFail(409, "conflict");
      }
    }
    this.createSchema();
    const pairingExpiresAt = nowSec + PAIRING_TTL_SECONDS;
    this.sql.exec(
      "INSERT INTO meta (id, pc_token_hash, phone_token_hash, pairing_expires_at, confirmed, spki, name, mac, push_token, created_at) VALUES (1, ?, ?, ?, 0, NULL, NULL, NULL, '', ?)",
      input.pcTokenHash,
      input.phoneTokenHash,
      pairingExpiresAt,
      nowSec,
    );
    await this.reschedule();
    return doOk(201, { pairingExpiresAt });
  }

  async getPairing(input: {
    tokenHash: string;
    role: "pc";
  }): Promise<DoResult<{ spki: string; name: string; mac: string }>> {
    const meta = this.authenticate(input.tokenHash, input.role);
    if (meta === null) return doFail(401, "unauthorized");
    const nowMs = Date.now();
    if (this.isPairingExpired(meta, nowMs)) {
      await this.deleteEverything();
      return doFail(401, "unauthorized");
    }
    const retryAfter = this.checkRate(nowMs, "pc");
    if (retryAfter !== null) return doFail(429, "rate_limited", retryAfter);
    if (meta.spki === null || meta.name === null || meta.mac === null) {
      return doFail(404, "not_found");
    }
    return doOk(200, { spki: meta.spki, name: meta.name, mac: meta.mac });
  }

  async putPairing(input: {
    tokenHash: string;
    role: "phone";
    spki: string;
    name: string;
    mac: string;
    pushToken: string;
  }): Promise<DoResult> {
    const meta = this.authenticate(input.tokenHash, input.role);
    if (meta === null) return doFail(401, "unauthorized");
    const nowMs = Date.now();
    if (this.isPairingExpired(meta, nowMs)) {
      await this.deleteEverything();
      return doFail(410, "gone");
    }
    const retryAfter = this.checkRate(nowMs, "phone");
    if (retryAfter !== null) return doFail(429, "rate_limited", retryAfter);
    if (meta.spki !== null) return doFail(409, "conflict");
    this.sql.exec(
      "UPDATE meta SET spki = ?, name = ?, mac = ?, push_token = ? WHERE id = 1",
      input.spki,
      input.name,
      input.mac,
      input.pushToken,
    );
    await this.reschedule();
    return doOk(204);
  }

  async confirmPairing(input: { tokenHash: string; role: "pc" }): Promise<DoResult> {
    const meta = this.authenticate(input.tokenHash, input.role);
    if (meta === null) return doFail(401, "unauthorized");
    const nowMs = Date.now();
    if (this.isPairingExpired(meta, nowMs)) {
      await this.deleteEverything();
      return doFail(401, "unauthorized");
    }
    const retryAfter = this.checkRate(nowMs, "pc");
    if (retryAfter !== null) return doFail(429, "rate_limited", retryAfter);
    if (meta.spki === null) return doFail(409, "conflict");
    this.sql.exec("UPDATE meta SET confirmed = 1, pairing_expires_at = NULL WHERE id = 1");
    await this.reschedule();
    return doOk(204);
  }

  async putPush(input: { tokenHash: string; role: "phone"; pushToken: string }): Promise<DoResult> {
    const meta = this.authenticate(input.tokenHash, input.role);
    if (meta === null) return doFail(401, "unauthorized");
    const nowMs = Date.now();
    if (this.isPairingExpired(meta, nowMs)) {
      await this.deleteEverything();
      return doFail(401, "unauthorized");
    }
    const retryAfter = this.checkRate(nowMs, "phone");
    if (retryAfter !== null) return doFail(429, "rate_limited", retryAfter);
    this.sql.exec("UPDATE meta SET push_token = ? WHERE id = 1", input.pushToken);
    return doOk(204);
  }

  async deleteMailbox(input: { tokenHash: string; role: "any" }): Promise<DoResult> {
    const meta = this.authenticate(input.tokenHash, input.role);
    if (meta === null) return doFail(401, "unauthorized");
    await this.deleteEverything();
    return doOk(204);
  }

  async clearPushToken(input: { token: string }): Promise<{ ok: boolean }> {
    try {
      const meta = this.getMeta();
      if (meta === null) return { ok: false };
      this.sql.exec("UPDATE meta SET push_token = '' WHERE id = 1 AND push_token = ?", input.token);
      return { ok: true };
    } catch (error) {
      if (isMissingTable(error)) return { ok: false };
      throw error;
    }
  }

  async createRequest(
    input: { tokenHash: string; role: "pc" } & RequestEnvelope,
  ): Promise<DoResult<{ expiresAt: number; pushToken: string }>> {
    const meta = this.authenticate(input.tokenHash, input.role);
    if (meta === null) return doFail(401, "unauthorized");
    const nowMs = Date.now();
    const nowSec = Math.floor(nowMs / 1000);
    if (this.isPairingExpired(meta, nowMs)) {
      await this.deleteEverything();
      return doFail(401, "unauthorized");
    }
    const retryAfter = this.checkRate(nowMs, "pc");
    if (retryAfter !== null) return doFail(429, "rate_limited", retryAfter);
    if (meta.confirmed !== 1) return doFail(409, "conflict");

    if (!Number.isSafeInteger(input.expiresAt)) return doFail(400, "bad_request");
    const ttl = input.expiresAt - nowSec;
    if (ttl < REQUEST_MIN_TTL_SECONDS || ttl > REQUEST_MAX_TTL_SECONDS) {
      return doFail(400, "bad_request");
    }

    const hadExpired = this.expireRequests(nowMs);
    if (this.getRequestRow(input.id) !== null) {
      if (hadExpired) await this.reschedule();
      return doFail(409, "conflict");
    }
    if (this.countPending(nowSec) >= MAX_PENDING_REQUESTS) {
      if (hadExpired) await this.reschedule();
      return doFail(429, "too_many_pending");
    }
    this.sql.exec(
      "INSERT INTO requests (id, expires_at, nonce, box, response_body, response_alg, response_sig, created_at) VALUES (?, ?, ?, ?, NULL, NULL, NULL, ?)",
      input.id,
      input.expiresAt,
      input.nonce,
      input.box,
      nowSec,
    );
    await this.reschedule();
    return doOk(201, { expiresAt: input.expiresAt, pushToken: meta.push_token });
  }

  async listRequests(input: {
    tokenHash: string;
    role: "phone";
  }): Promise<DoResult<{ requests: { id: string; expiresAt: number; nonce: string; box: string }[] }>> {
    const meta = this.authenticate(input.tokenHash, input.role);
    if (meta === null) return doFail(401, "unauthorized");
    const nowMs = Date.now();
    const nowSec = Math.floor(nowMs / 1000);
    if (this.isPairingExpired(meta, nowMs)) {
      await this.deleteEverything();
      return doFail(401, "unauthorized");
    }
    const retryAfter = this.checkRate(nowMs, "phone");
    if (retryAfter !== null) return doFail(429, "rate_limited", retryAfter);
    const hadExpired = this.expireRequests(nowMs);
    if (hadExpired) await this.reschedule();
    let rows: PendingRow[] = [];
    try {
      rows = this.sql
        .exec<PendingRow>(
          "SELECT id, expires_at, nonce, box FROM requests WHERE response_body IS NULL AND expires_at > ? ORDER BY expires_at ASC, id ASC",
          nowSec,
        )
        .toArray();
    } catch (error) {
      if (!isMissingTable(error)) throw error;
    }
    return doOk(200, {
      requests: rows.map((row) => ({
        id: row.id,
        expiresAt: row.expires_at,
        nonce: row.nonce,
        box: row.box,
      })),
    });
  }

  async putResponse(
    input: { tokenHash: string; role: "phone"; id: string } & ResponsePayload,
  ): Promise<DoResult> {
    const meta = this.authenticate(input.tokenHash, input.role);
    if (meta === null) return doFail(401, "unauthorized");
    const nowMs = Date.now();
    const nowSec = Math.floor(nowMs / 1000);
    if (this.isPairingExpired(meta, nowMs)) {
      await this.deleteEverything();
      return doFail(401, "unauthorized");
    }
    const retryAfter = this.checkRate(nowMs, "phone");
    if (retryAfter !== null) return doFail(429, "rate_limited", retryAfter);
    const row = this.getRequestRow(input.id);
    if (row === null) return doFail(404, "not_found");
    if (row.expires_at <= nowSec) {
      this.expireRequests(nowMs);
      await this.reschedule();
      return doFail(410, "gone");
    }
    if (row.response_body !== null) return doFail(409, "conflict");
    this.sql.exec(
      "UPDATE requests SET response_body = ?, response_alg = ?, response_sig = ? WHERE id = ? AND response_body IS NULL",
      input.body,
      input.alg,
      input.sig,
      input.id,
    );
    this.notifyWaiters(input.id, {
      kind: "response",
      payload: { body: input.body, alg: input.alg, sig: input.sig },
    });
    return doOk(204);
  }

  async getResponse(input: {
    tokenHash: string;
    role: "pc";
    id: string;
    wait: number;
    waitId: string;
  }): Promise<DoResult<ResponsePayload>> {
    const meta = this.authenticate(input.tokenHash, input.role);
    if (meta === null) return doFail(401, "unauthorized");
    const nowMs = Date.now();
    const nowSec = Math.floor(nowMs / 1000);
    if (this.isPairingExpired(meta, nowMs)) {
      await this.deleteEverything();
      return doFail(401, "unauthorized");
    }
    if (!Number.isInteger(input.wait) || input.wait < 0 || input.wait > 25) {
      return doFail(400, "bad_request");
    }
    if (typeof input.waitId !== "string" || input.waitId.length === 0 || input.waitId.length > 128) {
      return doFail(400, "bad_request");
    }
    const retryAfter = this.checkRate(nowMs, "pc");
    if (retryAfter !== null) return doFail(429, "rate_limited", retryAfter);
    const row = this.getRequestRow(input.id);
    if (row === null) return doFail(404, "not_found");
    if (row.expires_at <= nowSec) {
      this.expireRequests(nowMs);
      await this.reschedule();
      return doFail(410, "gone");
    }
    if (row.response_body !== null && row.response_alg !== null && row.response_sig !== null) {
      return doOk(200, {
        body: row.response_body,
        alg: row.response_alg,
        sig: row.response_sig,
      });
    }
    if (input.wait === 0) return doOk(204);

    const expiresAtMs = row.expires_at * 1000;
    const waitDeadline = nowMs + input.wait * 1000;
    const expiryDeadline = expiresAtMs <= waitDeadline;
    const deadline = expiryDeadline ? expiresAtMs : waitDeadline;
    const promise = new Promise<WaitOutcome>((resolve) => {
      const waiter: Waiter = {
        waitId: input.waitId,
        requestId: input.id,
        expiresAtMs,
        expiryDeadline,
        timer: null,
        settled: false,
        resolve,
      };
      let forRequest = this.waitersByRequest.get(input.id);
      if (forRequest === undefined) {
        forRequest = new Map();
        this.waitersByRequest.set(input.id, forRequest);
      }
      forRequest.set(waiter.waitId, waiter);
      this.waitersById.set(waiter.waitId, waiter);
      waiter.timer = setTimeout(() => this.onWaiterTimer(waiter), Math.max(0, deadline - Date.now()));
    });
    const outcome = await promise;
    switch (outcome.kind) {
      case "response":
        return doOk(200, outcome.payload);
      case "timeout":
      case "cancelled":
        return doOk(204);
      case "expired":
        return doFail(410, "gone");
      case "deleted":
        return doFail(404, "not_found");
    }
  }

  async deleteRequest(input: { tokenHash: string; role: "pc"; id: string }): Promise<DoResult> {
    const meta = this.authenticate(input.tokenHash, input.role);
    if (meta === null) return doFail(401, "unauthorized");
    const nowMs = Date.now();
    if (this.isPairingExpired(meta, nowMs)) {
      await this.deleteEverything();
      return doFail(401, "unauthorized");
    }
    const retryAfter = this.checkRate(nowMs, "pc");
    if (retryAfter !== null) return doFail(429, "rate_limited", retryAfter);
    const row = this.getRequestRow(input.id);
    if (row !== null) {
      this.sql.exec("DELETE FROM requests WHERE id = ?", input.id);
      this.notifyWaiters(input.id, { kind: "deleted" });
      await this.reschedule();
    }
    return doOk(204);
  }

  async cancelWait(input: { waitId: string }): Promise<DoResult> {
    const waiter = this.waitersById.get(input.waitId);
    if (waiter !== undefined) {
      this.settleWaiter(waiter, { kind: "cancelled" });
    }
    return doOk(204);
  }

  override async alarm(): Promise<void> {
    const nowMs = Date.now();
    const nowSec = Math.floor(nowMs / 1000);
    const meta = this.getMeta();
    if (meta === null) {
      await this.ctx.storage.deleteAlarm();
      return;
    }
    if (this.isPairingExpired(meta, nowMs)) {
      await this.deleteEverything(true);
      return;
    }
    try {
      const expired = this.sql
        .exec<{ id: string }>("SELECT id FROM requests WHERE expires_at <= ?", nowSec)
        .toArray();
      if (expired.length > 0) {
        this.sql.exec("DELETE FROM requests WHERE expires_at <= ?", nowSec);
        for (const row of expired) {
          this.notifyWaiters(row.id, { kind: "expired" });
        }
      }
      try {
        this.sql.exec("DELETE FROM rate_events WHERE ts <= ?", nowMs - RATE_WINDOW_MS);
      } catch (error) {
        if (!isMissingTable(error)) throw error;
      }
    } catch (error) {
      if (!isMissingTable(error)) throw error;
      await this.ctx.storage.deleteAlarm();
      return;
    }
    await this.applySchedule();
  }
}

export class EnrollLimiter extends DurableObject<Env> {
  async consume(): Promise<{ allowed: boolean; retryAfter?: number }> {
    const nowMs = Date.now();
    try {
      const sql = this.ctx.storage.sql;
      sql.exec("CREATE TABLE IF NOT EXISTS enroll_events (ts INTEGER NOT NULL)");
      const cutoff = nowMs - CREATE_RATE_WINDOW_MS;
      sql.exec("DELETE FROM enroll_events WHERE ts <= ?", cutoff);
      const countRows = sql
        .exec<{ c: number }>("SELECT COUNT(*) AS c FROM enroll_events")
        .toArray();
      const count = countRows.length > 0 ? (countRows[0]?.c ?? 0) : 0;
      if (count >= CREATE_RATE_LIMIT_MAX) {
        const oldestRows = sql
          .exec<{ ts: number | null }>("SELECT MIN(ts) AS ts FROM enroll_events")
          .toArray();
        const oldest = oldestRows.length > 0 ? (oldestRows[0]?.ts ?? null) : null;
        const retryAfter =
          oldest !== null ? Math.max(1, Math.ceil((oldest + CREATE_RATE_WINDOW_MS - nowMs) / 1000)) : 1;
        return { allowed: false, retryAfter };
      }
      sql.exec("INSERT INTO enroll_events (ts) VALUES (?)", nowMs);
      return { allowed: true };
    } catch (error) {
      if (isMissingTable(error)) return { allowed: true };
      throw error;
    }
  }
}
