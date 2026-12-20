import { DurableObject } from "cloudflare:workers";
import { b64urlDecodeStrict, constantTimeEqual, hashToken, randomToken } from "./crypto";
import {
  ABANDONED_AFTER_SECONDS,
  ACTIVITY_TOUCH_INTERVAL_SECONDS,
  CLOCK_SKEW_SECONDS,
  CREATE_MAX_PER_DAY,
  CREATE_MAX_PER_DAY_PER_IP,
  CREATE_MAX_PER_MINUTE,
  MAX_CONCURRENT_WAITS,
  MAX_PENDING_REQUESTS,
  MAX_SYNC_PENDING,
  PAIRING_TTL_SECONDS,
  RATE_LIMIT_MAX,
  RATE_WINDOW_MS,
  REQUEST_MAX_TTL_SECONDS,
  REQUEST_MIN_TTL_SECONDS,
  SYNC_PAGE_CHARS,
  WAIT_BUDGET_MS_PER_DAY,
} from "./limits";
import type {
  AuthRole,
  DoResult,
  RequestEnvelope,
  ResponsePayload,
  SyncMessage,
  WaitOutcome,
} from "./types";
import { doFail, doOk } from "./types";

export interface Env {
  MAILBOX: DurableObjectNamespace<Mailbox>;
  ENROLL_LIMITER: DurableObjectNamespace<EnrollLimiter>;
  IP_RATE_LIMITER?: RateLimit;
  ENROLL_RATE_LIMITER?: RateLimit;
  /** APK publicados y `publicado.json`. Solo lo lee la página de instalación. */
  DOWNLOADS?: R2Bucket;
  FCM_SERVICE_ACCOUNT?: string;
}

type MetaRow = {
  id: number;
  pc_token_hash: string;
  pair_token_hash: string | null;
  phone_token_hash: string | null;
  pairing_expires_at: number | null;
  confirmed: number;
  spki: string | null;
  offer_eph_pub: string | null;
  name: string | null;
  mac: string | null;
  reveal_sig_pub: string | null;
  reveal_eph_pub: string | null;
  reveal_nonce: string | null;
  reveal_name: string | null;
  push_token: string;
  created_at: number;
  last_used_at: number;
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

/** Quién envió un cambio de la bóveda. */
type SyncSide = "pc" | "phone";

const DAY_MS = 24 * 60 * 60 * 1000;

interface Counter {
  start: number;
  count: number;
}

interface Waiter {
  waitId: string;
  requestId: string;
  expiresAtMs: number;
  expiryDeadline: boolean;
  timer: ReturnType<typeof setTimeout> | null;
  settled: boolean;
  resolve: (outcome: WaitOutcome) => void;
}

interface AuthResult {
  meta: MetaRow;
  touchedActivity: boolean;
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
          "SELECT id, pc_token_hash, pair_token_hash, phone_token_hash, pairing_expires_at, confirmed, spki, offer_eph_pub, name, mac, reveal_sig_pub, reveal_eph_pub, reveal_nonce, reveal_name, push_token, created_at, last_used_at FROM meta WHERE id = 1",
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
      "CREATE TABLE IF NOT EXISTS meta (id INTEGER PRIMARY KEY CHECK (id = 1), pc_token_hash TEXT NOT NULL, pair_token_hash TEXT, phone_token_hash TEXT, pairing_expires_at INTEGER, confirmed INTEGER NOT NULL DEFAULT 0, spki TEXT, offer_eph_pub TEXT, name TEXT, mac TEXT, reveal_sig_pub TEXT, reveal_eph_pub TEXT, reveal_nonce TEXT, reveal_name TEXT, push_token TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL, last_used_at INTEGER NOT NULL)",
    );
    this.sql.exec(
      "CREATE TABLE IF NOT EXISTS requests (id TEXT PRIMARY KEY, expires_at INTEGER NOT NULL, nonce TEXT NOT NULL, box TEXT NOT NULL, response_body TEXT, response_alg TEXT, response_sig TEXT, created_at INTEGER NOT NULL)",
    );
    this.sql.exec("CREATE INDEX IF NOT EXISTS idx_requests_expires ON requests(expires_at)");
    this.sql.exec("CREATE TABLE IF NOT EXISTS rate_events (role TEXT NOT NULL, ts INTEGER NOT NULL)");
    this.sql.exec("CREATE INDEX IF NOT EXISTS idx_rate_events_role_ts ON rate_events(role, ts)");
  }

  private authenticate(
    tokenHash: string,
    role: AuthRole,
    touchActivity = true,
  ): AuthResult | null {
    const meta = this.getMeta();
    if (meta === null) return null;
    const incoming = b64urlDecodeStrict(tokenHash);
    const storedPc = b64urlDecodeStrict(meta.pc_token_hash);
    const storedPair =
      meta.pair_token_hash !== null ? b64urlDecodeStrict(meta.pair_token_hash) : null;
    const storedPhone =
      meta.phone_token_hash !== null ? b64urlDecodeStrict(meta.phone_token_hash) : null;
    if (incoming === null || storedPc === null) return null;
    const matchesPc = constantTimeEqual(incoming, storedPc);
    const matchesPair =
      storedPair !== null && meta.confirmed === 0 && constantTimeEqual(incoming, storedPair);
    const matchesPhone =
      storedPhone !== null && meta.confirmed === 1 && constantTimeEqual(incoming, storedPhone);
    const allowed =
      role === "pc"
        ? matchesPc
        : role === "pair"
          ? matchesPair
          : role === "phone"
            ? matchesPhone
            : matchesPc || matchesPair || matchesPhone;
    if (!allowed) return null;

    let touchedActivity = false;
    if (touchActivity && meta.confirmed === 1) {
      const nowSec = Math.floor(Date.now() / 1000);
      if (nowSec - meta.last_used_at >= ACTIVITY_TOUCH_INTERVAL_SECONDS) {
        this.sql.exec("UPDATE meta SET last_used_at = ? WHERE id = 1", nowSec);
        meta.last_used_at = nowSec;
        touchedActivity = true;
      }
    }
    return { meta, touchedActivity };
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

  private ackSync(from: SyncSide, ack: number): void {
    if (ack <= 0) return;
    try {
      this.sql.exec("DELETE FROM sync_messages WHERE side = ? AND seq <= ?", from, ack);
    } catch (error) {
      if (!isMissingTable(error)) throw error;
    }
  }

  private hasSync(from: SyncSide): boolean {
    try {
      return (
        this.sql.exec("SELECT 1 AS x FROM sync_messages WHERE side = ? LIMIT 1", from).toArray()
          .length > 0
      );
    } catch (error) {
      if (isMissingTable(error)) return false;
      throw error;
    }
  }

  /** Los más antiguos primero, hasta llenar una página. Siempre va al menos uno. */
  private syncPage(from: SyncSide): SyncMessage[] {
    const page: SyncMessage[] = [];
    let chars = 0;
    try {
      for (const row of this.sql.exec<{ seq: number; nonce: string; box: string }>(
        "SELECT seq, nonce, box FROM sync_messages WHERE side = ? ORDER BY seq ASC",
        from,
      )) {
        chars += row.box.length;
        if (page.length > 0 && chars > SYNC_PAGE_CHARS) break;
        page.push({ seq: row.seq, nonce: row.nonce, box: row.box });
      }
    } catch (error) {
      if (!isMissingTable(error)) throw error;
    }
    return page;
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
        if (meta.confirmed === 1) {
          next = meta.last_used_at + ABANDONED_AFTER_SECONDS;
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

  private waitedToday(nowMs: number): Counter {
    const start = nowMs - (nowMs % DAY_MS);
    const saved = this.ctx.storage.kv.get<Counter>("waited");
    return saved?.start === start ? saved : { start, count: 0 };
  }

  private mayWait(nowMs: number): boolean {
    return (
      this.waitersById.size < MAX_CONCURRENT_WAITS &&
      this.waitedToday(nowMs).count < WAIT_BUDGET_MS_PER_DAY
    );
  }

  private chargeWait(startMs: number): void {
    // El buzón pudo borrarse durante la espera: no debe volver a tener datos.
    if (this.getMeta() === null) return;
    const now = Date.now();
    const { start, count } = this.waitedToday(now);
    this.ctx.storage.kv.put<Counter>("waited", { start, count: count + Math.max(0, now - startMs) });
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
      this.sql.exec("DROP TABLE IF EXISTS sync_messages");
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
    pcTokenHash: string;
    pairTokenHash: string;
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
      "INSERT INTO meta (id, pc_token_hash, pair_token_hash, phone_token_hash, pairing_expires_at, confirmed, spki, offer_eph_pub, name, mac, reveal_sig_pub, reveal_eph_pub, reveal_nonce, reveal_name, push_token, created_at, last_used_at) VALUES (1, ?, ?, NULL, ?, 0, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, '', ?, ?)",
      input.pcTokenHash,
      input.pairTokenHash,
      pairingExpiresAt,
      nowSec,
      nowSec,
    );
    await this.reschedule();
    return doOk(201, { pairingExpiresAt });
  }

  async getPairing(input: {
    tokenHash: string;
    role: "pc";
  }): Promise<DoResult<{ spki: string; ephPub: string; name: string; mac: string }>> {
    const auth = this.authenticate(input.tokenHash, input.role);
    if (auth === null) return doFail(401, "unauthorized");
    if (auth.touchedActivity) await this.reschedule();
    const meta = auth.meta;
    const nowMs = Date.now();
    if (this.isPairingExpired(meta, nowMs)) {
      await this.deleteEverything();
      return doFail(401, "unauthorized");
    }
    const retryAfter = this.checkRate(nowMs, "pc");
    if (retryAfter !== null) return doFail(429, "rate_limited", retryAfter);
    if (
      meta.spki === null ||
      meta.offer_eph_pub === null ||
      meta.name === null ||
      meta.mac === null
    ) {
      return doFail(404, "not_found");
    }
    return doOk(200, {
      spki: meta.spki,
      ephPub: meta.offer_eph_pub,
      name: meta.name,
      mac: meta.mac,
    });
  }

  async putPairing(input: {
    tokenHash: string;
    role: "pair";
    spki: string;
    ephPub: string;
    name: string;
    mac: string;
    pushToken: string;
  }): Promise<DoResult> {
    const auth = this.authenticate(input.tokenHash, input.role);
    if (auth === null) return doFail(401, "unauthorized");
    const meta = auth.meta;
    const nowMs = Date.now();
    if (this.isPairingExpired(meta, nowMs)) {
      await this.deleteEverything();
      return doFail(410, "gone");
    }
    const retryAfter = this.checkRate(nowMs, "phone");
    if (retryAfter !== null) return doFail(429, "rate_limited", retryAfter);
    if (meta.spki !== null || meta.offer_eph_pub !== null || meta.mac !== null) {
      return doFail(409, "conflict");
    }
    this.sql.exec(
      "UPDATE meta SET spki = ?, offer_eph_pub = ?, name = ?, mac = ?, push_token = ? WHERE id = 1",
      input.spki,
      input.ephPub,
      input.name,
      input.mac,
      input.pushToken,
    );
    return doOk(204);
  }

  async putReveal(input: {
    tokenHash: string;
    role: "pc";
    sigPub: string;
    ephPub: string;
    nonce: string;
    name: string;
  }): Promise<DoResult> {
    const auth = this.authenticate(input.tokenHash, input.role);
    if (auth === null) return doFail(401, "unauthorized");
    if (auth.touchedActivity) await this.reschedule();
    const meta = auth.meta;
    const nowMs = Date.now();
    if (this.isPairingExpired(meta, nowMs)) {
      await this.deleteEverything();
      return doFail(401, "unauthorized");
    }
    const retryAfter = this.checkRate(nowMs, "pc");
    if (retryAfter !== null) return doFail(429, "rate_limited", retryAfter);
    if (
      meta.spki === null ||
      meta.offer_eph_pub === null ||
      meta.name === null ||
      meta.mac === null
    ) {
      return doFail(409, "conflict");
    }
    if (
      meta.reveal_sig_pub !== null ||
      meta.reveal_eph_pub !== null ||
      meta.reveal_nonce !== null ||
      meta.reveal_name !== null
    ) {
      return doFail(409, "conflict");
    }
    this.sql.exec(
      "UPDATE meta SET reveal_sig_pub = ?, reveal_eph_pub = ?, reveal_nonce = ?, reveal_name = ? WHERE id = 1",
      input.sigPub,
      input.ephPub,
      input.nonce,
      input.name,
    );
    return doOk(204);
  }

  async getReveal(input: {
    tokenHash: string;
    role: "pair";
  }): Promise<DoResult<{ sigPub: string; ephPub: string; nonce: string; name: string }>> {
    const auth = this.authenticate(input.tokenHash, input.role);
    if (auth === null) return doFail(401, "unauthorized");
    const meta = auth.meta;
    const nowMs = Date.now();
    if (this.isPairingExpired(meta, nowMs)) {
      await this.deleteEverything();
      return doFail(401, "unauthorized");
    }
    const retryAfter = this.checkRate(nowMs, "phone");
    if (retryAfter !== null) return doFail(429, "rate_limited", retryAfter);
    if (
      meta.reveal_sig_pub === null ||
      meta.reveal_eph_pub === null ||
      meta.reveal_nonce === null ||
      meta.reveal_name === null
    ) {
      return doFail(404, "not_found");
    }
    return doOk(200, {
      sigPub: meta.reveal_sig_pub,
      ephPub: meta.reveal_eph_pub,
      nonce: meta.reveal_nonce,
      name: meta.reveal_name,
    });
  }

  async confirmPairing(input: {
    tokenHash: string;
    role: "pc";
    phoneTokenHash: string;
  }): Promise<DoResult> {
    const auth = this.authenticate(input.tokenHash, input.role);
    if (auth === null) return doFail(401, "unauthorized");
    if (auth.touchedActivity) await this.reschedule();
    const meta = auth.meta;
    const nowMs = Date.now();
    if (this.isPairingExpired(meta, nowMs)) {
      await this.deleteEverything();
      return doFail(401, "unauthorized");
    }
    const retryAfter = this.checkRate(nowMs, "pc");
    if (retryAfter !== null) return doFail(429, "rate_limited", retryAfter);
    if (
      meta.reveal_sig_pub === null ||
      meta.reveal_eph_pub === null ||
      meta.reveal_nonce === null ||
      meta.reveal_name === null
    ) {
      return doFail(409, "conflict");
    }
    const nowSec = Math.floor(nowMs / 1000);
    this.sql.exec(
      "UPDATE meta SET phone_token_hash = ?, pair_token_hash = NULL, confirmed = 1, pairing_expires_at = NULL, spki = NULL, offer_eph_pub = NULL, name = NULL, mac = NULL, reveal_sig_pub = NULL, reveal_eph_pub = NULL, reveal_nonce = NULL, reveal_name = NULL, last_used_at = ? WHERE id = 1",
      input.phoneTokenHash,
      nowSec,
    );
    await this.reschedule();
    return doOk(204);
  }

  async putPush(input: { tokenHash: string; role: "phone"; pushToken: string }): Promise<DoResult> {
    const auth = this.authenticate(input.tokenHash, input.role);
    if (auth === null) return doFail(401, "unauthorized");
    if (auth.touchedActivity) await this.reschedule();
    const meta = auth.meta;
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

  async deleteMailbox(input: { tokenHash: string; role: "delete" }): Promise<DoResult> {
    const auth = this.authenticate(input.tokenHash, input.role, false);
    if (auth === null) return doFail(401, "unauthorized");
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
    const auth = this.authenticate(input.tokenHash, input.role);
    if (auth === null) return doFail(401, "unauthorized");
    if (auth.touchedActivity) await this.reschedule();
    const meta = auth.meta;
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
    if (
      ttl < REQUEST_MIN_TTL_SECONDS - CLOCK_SKEW_SECONDS ||
      ttl > REQUEST_MAX_TTL_SECONDS + CLOCK_SKEW_SECONDS
    ) {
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
    /** Último cambio de la bóveda que el celular ya guardó; null si su versión no sincroniza. */
    syncAck: number | null;
  }): Promise<DoResult<{ requests: RequestEnvelope[]; sync?: SyncMessage[] }>> {
    const auth = this.authenticate(input.tokenHash, input.role);
    if (auth === null) return doFail(401, "unauthorized");
    if (auth.touchedActivity) await this.reschedule();
    const meta = auth.meta;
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
      ...this.syncForPhone(input.syncAck),
    });
  }

  private syncForPhone(ack: number | null): { sync?: SyncMessage[] } {
    if (ack === null) return {};
    this.ackSync("pc", ack);
    return { sync: this.syncPage("pc") };
  }

  /**
   * Deja un cambio de la bóveda para el otro lado (si trae uno), borra los
   * recibidos y entrega los que esperan. Todo en una llamada, para gastar pocas.
   */
  async sync(input: {
    tokenHash: string;
    ack: number;
    message: SyncMessage | null;
  }): Promise<DoResult<{ messages: SyncMessage[]; pushToken: string; onlyPending: boolean }>> {
    const pc = this.authenticate(input.tokenHash, "pc");
    const auth = pc ?? this.authenticate(input.tokenHash, "phone");
    if (auth === null) return doFail(401, "unauthorized");
    const side: SyncSide = pc !== null ? "pc" : "phone";
    const peer: SyncSide = pc !== null ? "phone" : "pc";
    if (auth.touchedActivity) await this.reschedule();
    const nowMs = Date.now();
    if (this.isPairingExpired(auth.meta, nowMs)) {
      await this.deleteEverything();
      return doFail(401, "unauthorized");
    }
    const retryAfter = this.checkRate(nowMs, side);
    if (retryAfter !== null) return doFail(429, "rate_limited", retryAfter);
    if (auth.meta.confirmed !== 1) return doFail(409, "conflict");

    this.ackSync(peer, input.ack);
    let onlyPending = false;
    if (input.message !== null) {
      // Los buzones creados antes de la sincronización no tienen esta tabla.
      this.sql.exec(
        "CREATE TABLE IF NOT EXISTS sync_messages (side TEXT NOT NULL, seq INTEGER NOT NULL, nonce TEXT NOT NULL, box TEXT NOT NULL, PRIMARY KEY (side, seq)) WITHOUT ROWID",
      );
      const { count, last } = this.sql
        .exec<{ count: number; last: number | null }>(
          "SELECT COUNT(*) AS count, MAX(seq) AS last FROM sync_messages WHERE side = ?",
          side,
        )
        .one();
      if (last !== null && input.message.seq <= last) return doFail(409, "conflict");
      if (count >= MAX_SYNC_PENDING) return doFail(429, "too_many_pending");
      this.sql.exec(
        "INSERT INTO sync_messages (side, seq, nonce, box) VALUES (?, ?, ?, ?)",
        side,
        input.message.seq,
        input.message.nonce,
        input.message.box,
      );
      onlyPending = count === 0;
    }
    return doOk(200, {
      messages: this.syncPage(peer),
      pushToken: side === "pc" ? auth.meta.push_token : "",
      onlyPending,
    });
  }

  async putResponse(
    input: { tokenHash: string; role: "phone"; id: string } & ResponsePayload,
  ): Promise<DoResult> {
    const auth = this.authenticate(input.tokenHash, input.role);
    if (auth === null) return doFail(401, "unauthorized");
    if (auth.touchedActivity) await this.reschedule();
    const meta = auth.meta;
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
  }): Promise<DoResult<ResponsePayload & { sync?: true }>> {
    const auth = this.authenticate(input.tokenHash, input.role);
    if (auth === null) return doFail(401, "unauthorized");
    if (auth.touchedActivity) await this.reschedule();
    const meta = auth.meta;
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
        ...this.syncHint(),
      });
    }
    if (input.wait === 0 || !this.mayWait(nowMs)) return doOk(204);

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
    this.chargeWait(nowMs);
    switch (outcome.kind) {
      case "response":
        return doOk(200, { ...outcome.payload, ...this.syncHint() });
      case "timeout":
      case "cancelled":
        return doOk(204);
      case "expired":
        return doFail(410, "gone");
      case "deleted":
        return doFail(404, "not_found");
    }
  }

  /** Le dice al PC, en una respuesta que ya pidió, que hay cambios del celular esperando. */
  private syncHint(): { sync?: true } {
    return this.hasSync("phone") ? { sync: true } : {};
  }

  async deleteRequest(input: { tokenHash: string; role: "pc"; id: string }): Promise<DoResult> {
    const auth = this.authenticate(input.tokenHash, input.role);
    if (auth === null) return doFail(401, "unauthorized");
    if (auth.touchedActivity) await this.reschedule();
    const meta = auth.meta;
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
    if (meta.confirmed === 1 && meta.last_used_at + ABANDONED_AFTER_SECONDS <= nowSec) {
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

const ENROLL_WINDOWS = [
  { key: "day", ms: DAY_MS, max: CREATE_MAX_PER_DAY },
  { key: "minute", ms: 60_000, max: CREATE_MAX_PER_MINUTE },
] as const;

/** Cuenta los buzones creados en todo el Worker y por IP, en ventanas fijas. */
export class EnrollLimiter extends DurableObject<Env> {
  /** Segundos que hay que esperar, o 0 si la creación queda permitida y contada. */
  async consume(ip: string): Promise<{ retryAfter: number }> {
    const kv = this.ctx.storage.kv;
    // La IP no se guarda: solo un hash con una sal que se borra cada día.
    const salt = this.todaysSalt(Date.now());
    const ipHash = await hashToken(`${salt}|${ip}`);
    const now = Date.now();
    const windows = [
      ...ENROLL_WINDOWS,
      { key: `ip:${ipHash}`, ms: DAY_MS, max: CREATE_MAX_PER_DAY_PER_IP },
    ].map(({ key, ms, max }) => {
      const start = now - (now % ms);
      const saved = kv.get<Counter>(key);
      return { key, max, start, end: start + ms, count: saved?.start === start ? saved.count : 0 };
    });
    const waits = windows
      .filter((window) => window.count >= window.max)
      .map((window) => Math.max(1, Math.ceil((window.end - now) / 1000)));
    if (waits.length > 0) return { retryAfter: Math.max(...waits) };
    for (const { key, start, count } of windows) kv.put<Counter>(key, { start, count: count + 1 });
    return { retryAfter: 0 };
  }

  private todaysSalt(now: number): string {
    const kv = this.ctx.storage.kv;
    const start = now - (now % DAY_MS);
    const saved = kv.get<{ start: number; value: string }>("salt");
    if (saved?.start === start) return saved.value;
    for (const [key] of [...kv.list({ prefix: "ip:" })]) kv.delete(key);
    const value = randomToken(16);
    kv.put("salt", { start, value });
    return value;
  }
}
