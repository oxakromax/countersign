export interface DoResult<T = undefined> {
  status: number;
  error?: string;
  data?: T;
  retryAfter?: number;
}

export function doOk<T>(status: number, data?: T): DoResult<T> {
  return data === undefined ? { status } : { status, data };
}

export function doFail(status: number, error: string, retryAfter?: number): DoResult<never> {
  return retryAfter === undefined ? { status, error } : { status, error, retryAfter };
}

export type AuthRole = "pc" | "phone" | "pair" | "delete";

export interface RequestEnvelope {
  id: string;
  expiresAt: number;
  nonce: string;
  box: string;
}

export interface ResponsePayload {
  body: string;
  alg: string;
  sig: string;
}

/** Un lote cifrado de cambios de la bóveda. `seq` ordena los de un mismo sentido. */
export interface SyncMessage {
  seq: number;
  nonce: string;
  box: string;
}

export type WaitOutcome =
  | { kind: "response"; payload: ResponsePayload }
  | { kind: "timeout" }
  | { kind: "expired" }
  | { kind: "deleted" }
  | { kind: "cancelled" };
