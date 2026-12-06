import { errorBody, fromDbError, HTTP_STATUS, ScoutError } from "./errors.ts";

export type Endpoint = "company-memos" | "research-export" | "research-submit" | "research-cancel" | "analyst-mutate" | "draft-request" | "membership-admin";
type Payload = Record<string, unknown>;

export interface AnalystDeps {
  authenticate(token: string): Promise<string | null>;
  validate(endpoint: Endpoint, payload: Payload): {path: string; message: string}[];
  rpc(name: string, args: Payload): Promise<unknown>;
}

const headers = {
  "access-control-allow-origin": "*",
  "access-control-allow-methods": "POST, OPTIONS",
  "access-control-allow-headers": "authorization, apikey, content-type, x-client-info, x-workspace-id",
  "content-type": "application/json",
  "cache-control": "no-store",
};
const UUID = /^[a-f\d]{8}-[a-f\d]{4}-[a-f\d]{4}-[a-f\d]{4}-[a-f\d]{12}$/i;
const LIMIT = 32 * 1024;
async function readPayload(request: Request): Promise<Payload> {
  if (Number(request.headers.get("content-length")) > LIMIT) throw new ScoutError("payload_too_large");
  const reader = request.body?.getReader();
  if (!reader) throw new ScoutError("invalid_contract", "JSON object required");
  const decoder = new TextDecoder("utf-8", {fatal: true});
  let raw = "", total = 0;
  try {
    while (true) {
      const {done, value} = await reader.read();
      if (done) break;
      total += value.length;
      if (total > LIMIT) {
        await reader.cancel();
        throw new ScoutError("payload_too_large");
      }
      raw += decoder.decode(value, {stream: true});
    }
    const payload = JSON.parse(raw + decoder.decode());
    if (payload && typeof payload === "object" && !Array.isArray(payload)) return payload;
  } catch (error) {
    if (error instanceof ScoutError) throw error;
  } finally {
    reader.releaseLock();
  }
  throw new ScoutError("invalid_contract", "Valid JSON object required");
}

export async function handleAnalyst(endpoint: Endpoint, request: Request, deps: AnalystDeps): Promise<Response> {
  if (request.method === "OPTIONS") return new Response(null, {status: 204, headers});
  const id = crypto.randomUUID();
  try {
    if (request.method !== "POST") throw new ScoutError("invalid_contract", "POST required");
    const match = /^Bearer (\S+)$/i.exec(request.headers.get("authorization") ?? "");
    if (!match) throw new ScoutError("invalid_credential");
    const userId = await deps.authenticate(match[1]);
    if (!userId) throw new ScoutError("invalid_credential", "Sign in to continue");
    const workspace = request.headers.get("x-workspace-id");
    if (!workspace || !UUID.test(workspace)) throw new ScoutError("invalid_contract", "Select a workspace");
    const data = await readPayload(request);
    const errors = deps.validate(endpoint, data);
    if (errors.length) throw new ScoutError("invalid_contract", "Check the request fields", errors);
    const args: Payload = {p_user_id: userId, p_workspace_id: workspace};
    let rpc: string, status = 200, token: string | undefined;
    switch (endpoint) {
      case "company-memos": rpc = "company_memos"; args.p_input = data; break;
      case "research-export": rpc = "research_export"; args.p_input = data; break;
      case "research-submit": rpc = "submit_research"; args.p_request = data; status = 202; break;
      case "research-cancel": rpc = "scoped_cancel"; args.p_job_id = data.job_id; break;
      case "analyst-mutate":
        if (["decision_create","decision_revise","decision_set_visibility","decision_archive"].includes(String(data.op))) rpc = "decision_mutate";
        else if (data.op === "link_company_identity" || data.op === "undo_identity_link") rpc = "review_company_identity";
        else if (data.op === "create_company_from_source" || data.op === "record_company_evidence") rpc = "record_analyst_evidence";
        else if (data.op === "review_qualification") rpc = "review_qualification";
        else if (data.op === "record_professional") rpc = "record_professional_evidence";
        else if (data.op === "record_funding_report") rpc = "record_funding_report";
        else if (data.op === "technical_assess") rpc = "assess_technical_evidence";
        else rpc = "analyst_mutate";
        args.p_input = data; break;
      case "draft-request": rpc = "request_draft"; args.p_request = data; status = 202; break;
      case "membership-admin":
        if (data.op === "list_audit") {
          rpc = "workspace_audit_summary"; args.p_before = data.before ?? null;
          break;
        }
        rpc = "manage_membership"; args.p_input = data;
        if (data.op === "register_worker" || data.op === "rotate_worker") {
          token = Array.from(crypto.getRandomValues(new Uint8Array(32)), b => b.toString(16).padStart(2, "0")).join("");
          const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(token));
          args.p_token_hash = Array.from(new Uint8Array(digest), b => b.toString(16).padStart(2, "0")).join("");
        }
        break;
    }
    const result = await deps.rpc(rpc, args);
    const body = token ? { ...(result as Payload), token } : result;
    return Response.json(body, {status, headers});
  } catch (e) {
    const error = e instanceof ScoutError ? e : fromDbError(e as {message?: string; details?: string});
    return Response.json(errorBody(error, id, new Date().toISOString()), {status: HTTP_STATUS[error.code], headers});
  }
}
