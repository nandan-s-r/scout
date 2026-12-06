// Contract error envelope + HTTP mapping (packages/contracts/schemas/common.schema.json#/$defs/error_envelope).
export type ErrorCode =
  | "invalid_contract" | "invalid_credential" | "forbidden" | "stale_lease" | "idempotency_conflict"
  | "payload_too_large" | "quota_exceeded" | "rate_limited" | "unavailable" | "cancelled" | "not_found";

export const HTTP_STATUS: Record<ErrorCode, number> = {
  invalid_contract: 400, invalid_credential: 401, forbidden: 403, not_found: 404,
  stale_lease: 409, idempotency_conflict: 409, cancelled: 409, payload_too_large: 413,
  quota_exceeded: 429, rate_limited: 429, unavailable: 503,
};

const RETRYABLE = new Set<ErrorCode>(["rate_limited", "unavailable"]);

export class ScoutError extends Error {
  code: ErrorCode;
  safeMessage: string;
  fieldErrors?: { path: string; message: string }[];
  retryAfter: number | null;
  constructor(code: ErrorCode, safeMessage: string = code,
              fieldErrors?: { path: string; message: string }[], retryAfter: number | null = null) {
    super(code);
    this.code = code; this.safeMessage = safeMessage; this.fieldErrors = fieldErrors; this.retryAfter = retryAfter;
  }
}

/** Postgres RPC errors carry the contract code as MESSAGE (see supabase/migrations/*_worker_rpcs.sql). */
export function fromDbError(e: { message?: string; details?: string } | null | undefined): ScoutError {
  const code = (e?.message ?? "") as ErrorCode;
  if (code in HTTP_STATUS) return new ScoutError(code, safeDetail(e?.details) ?? code);
  return new ScoutError("unavailable", "temporary backend error");
}

function safeDetail(d?: string): string | undefined {
  if (!d) return undefined;
  return d.length > 300 ? d.slice(0, 300) : d;
}

export function errorBody(err: ScoutError, requestId: string, serverTime: string, cancelRequested = false) {
  return {
    ok: false as const, request_id: requestId, server_time: serverTime, cancel_requested: cancelRequested,
    error: {
      code: err.code, safe_message: err.safeMessage, retryable: RETRYABLE.has(err.code),
      retry_after_seconds: err.retryAfter, request_id: requestId,
      ...(err.fieldErrors?.length ? { field_errors: err.fieldErrors } : {}),
    },
  };
}
