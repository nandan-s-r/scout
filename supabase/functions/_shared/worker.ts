// worker-control core logic. Pure: all I/O is injected so it is testable under Node and runs under Deno.
import { ScoutError, HTTP_STATUS, errorBody, fromDbError } from "./errors.ts";

export const MAX_BODY_BYTES = 256 * 1024;
const OPS = ["claim", "heartbeat", "reserve_usage", "discovery_plan", "checkpoint", "commit_batch", "complete", "fail"] as const;
type Op = typeof OPS[number];

export interface WorkerDeps {
  /** Look up an active, unrevoked worker by sha256(token). Returns null if unknown/revoked. */
  authenticate(tokenHash: string): Promise<{ worker_id: string; workspace_id: string } | null>;
  /** Call a service-only Postgres RPC; must reject with {message: <contract code>} on RPC errors. */
  rpc(name: string, args: Record<string, unknown>): Promise<any>;
  /** JSON Schema validator for worker_control#/$defs/request; returns field errors or []. */
  validate(body: unknown): { path: string; message: string }[];
  sha256Hex(s: string): Promise<string>;
  now(): string;
  requestId(): string;
}

export interface HttpResult { status: number; body: unknown; headers?: Record<string, string> }

export async function handleWorkerControl(
  method: string, authorization: string | null, rawBody: string, deps: WorkerDeps,
): Promise<HttpResult> {
  const requestId = deps.requestId();
  const fail = (e: ScoutError): HttpResult => ({
    status: HTTP_STATUS[e.code], body: errorBody(e, requestId, deps.now(), e.code === "cancelled"),
    headers: e.retryAfter ? { "Retry-After": String(e.retryAfter) } : undefined,
  });
  try {
    if (method !== "POST") throw new ScoutError("invalid_contract", "POST only");
    // Byte length, not string length.
    if (new TextEncoder().encode(rawBody).length > MAX_BODY_BYTES) throw new ScoutError("payload_too_large", "max 256 KiB");

    // Authenticate the worker token BEFORE parsing/acting on anything else.
    const m = /^Bearer ([A-Za-z0-9_\-.]{32,512})$/.exec(authorization ?? "");
    if (!m) throw new ScoutError("invalid_credential", "missing or malformed worker token");
    const worker = await deps.authenticate(await deps.sha256Hex(m[1]));
    if (!worker) throw new ScoutError("invalid_credential", "worker token invalid or revoked");

    let body: any;
    try { body = JSON.parse(rawBody); } catch { throw new ScoutError("invalid_contract", "body is not JSON"); }
    if (!body || typeof body !== "object" || !OPS.includes(body.op)) throw new ScoutError("invalid_contract", "unknown op");
    const fieldErrors = deps.validate(body);
    if (fieldErrors.length) throw new ScoutError("invalid_contract", "body does not match contract v1.0", fieldErrors.slice(0, 20));

    const w = worker.worker_id;
    const lease = { p_worker_id: w, p_job_id: body.job_id, p_lease_id: body.lease_id, p_fence: body.fence };
    const op = body.op as Op;
    let env: any;
    try {
      switch (op) {
        case "claim":
          env = body.source_catalog === undefined
            ? await deps.rpc("worker_claim", { p_worker_id: w })
            : await deps.rpc("worker_claim_with_sources", { p_worker_id: w, p_sources: body.source_catalog });
          break;
        case "heartbeat": env = await deps.rpc("worker_heartbeat", { ...lease, p_progress: body.progress ?? {} }); break;
        case "discovery_plan": env = await deps.rpc("worker_discovery_plan", { ...lease, p_plan: body.plan ?? null }); break;
        case "checkpoint": env = await deps.rpc("worker_checkpoint", { ...lease, p_step: body.step }); break;
        case "reserve_usage": env = await deps.rpc("worker_reserve_usage", { p_worker_id: w, p_body: body }); break;
        case "commit_batch": env = await deps.rpc("worker_commit_batch", { p_worker_id: w, p_body: body }); break;
        case "complete": env = await deps.rpc("worker_complete", { ...lease, p_outcome: body.outcome,
                                p_summary: body.summary ?? null, p_missing: body.missing_work ?? [] }); break;
        case "fail": env = await deps.rpc("worker_fail", { ...lease, p_error_code: body.error_code,
                                p_safe_message: body.safe_message, p_retryable: body.retryable }); break;
      }
    } catch (e: any) {
      throw e instanceof ScoutError ? e : fromDbError(e);
    }
    return {
      status: 200,
      body: { ok: true, op, request_id: requestId, server_time: deps.now(),
              lease_expires_at: env.lease_expires_at ?? null, cancel_requested: !!env.cancel_requested,
              budgets: env.budgets ?? null, result: env.result },
    };
  } catch (e: any) {
    return fail(e instanceof ScoutError ? e : new ScoutError("unavailable", "temporary error"));
  }
}
