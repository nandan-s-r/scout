// Both callers authenticate before dispatch: workspace users or scoped Scout workers.
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const workerOps = new Set(["worker_claim", "worker_complete"]);
const userOps = new Set(["status", "enqueue", "patent_capture", "cancel"]);
const headers = { "access-control-allow-origin": "*", "access-control-allow-methods": "POST, OPTIONS",
  "access-control-allow-headers": "authorization, apikey, content-type, x-client-info, x-workspace-id",
  "content-type": "application/json", "cache-control": "no-store" };

export interface LiteratureDeps {
  user(token: string): Promise<string | null>;
  worker(token: string): Promise<{ worker_id: string; workspace_id: string } | null>;
  rpc(args: Record<string, unknown>): Promise<unknown>;
}
export function publicReference(value: unknown): value is string {
  if (typeof value !== "string" || value.length > 2048 || /[\s\\\x00-\x1f]/.test(value)) return false;
  try {
    const u = new URL(value);
    return u.protocol === "https:" && !u.username && !u.password && !u.hash && (!u.port || u.port === "443") &&
      /^(?:[a-z0-9-]+\.)+[a-z][a-z0-9-]*$/i.test(u.hostname) &&
      !/\.(local|internal|localhost|test|invalid)$/i.test(u.hostname);
  } catch { return false; }
}
function invalid(message: string): never { throw new Error(message); }
export function validateInput(op: string, input: any, worker: boolean) {
  if (!input || typeof input !== "object" || Array.isArray(input)) invalid("A JSON object is required.");
  if (worker ? !workerOps.has(op) : !userOps.has(op)) invalid("Unknown operation.");
  if (op === "enqueue") {
    if (!UUID.test(input.company_id) || !UUID.test(input.idempotency_key)) invalid("Valid company and request IDs are required.");
    if (typeof input.question !== "string" || input.question.trim().length < 8 || input.question.length > 2000) invalid("Enter a question between 8 and 2000 characters.");
    if (!Array.isArray(input.documents) || !input.documents.length || input.documents.length > 6) invalid("Choose between one and six sources.");
    for (const d of input.documents) {
      if (!d || !publicReference(d.url)) invalid("Use public HTTPS document links without credentials or fragments.");
      if (d.patent_id !== undefined ? !UUID.test(d.patent_id) : Object.keys(d).some(k => k !== "url")) invalid("Use a paper URL or a captured patent record.");
    }
  }
  if (op === "patent_capture") {
    if (!UUID.test(input.company_id) || !UUID.test(input.idempotency_key)) invalid("Valid company and request IDs are required.");
    for (const [key, min, max] of [["application_number", 3, 80], ["title", 3, 500], ["applicants", 2, 1500], ["excerpt", 40, 8000]] as const) {
      if (typeof input[key] !== "string" || input[key].trim().length < min || input[key].length > max) invalid(`Check the patent ${key.replaceAll("_", " ")}.`);
    }
    if (!publicReference(input.source_url) || !["iprsearch.ipindia.gov.in", "ipindiaservices.gov.in", "ipindia.gov.in", "www.ipindia.gov.in"].includes(new URL(input.source_url).hostname)) invalid("Use an official IP India source URL.");
    if (!/^\d{4}-\d{2}-\d{2}$/.test(input.observed_on) || Number.isNaN(Date.parse(input.observed_on))) invalid("Enter the observation date.");
    if (!["published_application", "granted", "refused", "withdrawn", "expired", "unknown"].includes(input.patent_status)) invalid("Select the status recorded by the source.");
  }
  if (op === "cancel" && !UUID.test(input.review_id)) invalid("A valid review ID is required.");
  if (op === "worker_claim" && (typeof input.ready !== "boolean" || typeof input.model !== "string" || input.model.length > 120)) invalid("Invalid worker readiness report.");
  if (op === "worker_claim" && input.available !== undefined && typeof input.available !== "boolean") invalid("Invalid worker capability report.");
  if (op === "worker_complete") {
    if (!UUID.test(input.review_id) || !UUID.test(input.lease_id)) invalid("A valid review lease is required.");
    if (!["completed", "failed"].includes(input.state)) invalid("Invalid review state.");
    if (input.state === "completed" && (!input.result || typeof input.result.answer !== "string" || input.result.answer.length > 24000 ||
      !Array.isArray(input.result.citations) || input.result.citations.length > 12 ||
      !input.result.citations.every((c: any) => c && publicReference(c.url) && typeof c.quote === "string" && c.quote.length <= 6000))) invalid("Invalid cited review result.");
  }
}
export async function handleLiterature(request: Request, deps: LiteratureDeps): Promise<Response> {
  if (request.method === "OPTIONS") return new Response(null, { status: 204, headers });
  let status = 400;
  try {
    if (request.method !== "POST") invalid("POST required.");
    const token = /^Bearer (\S+)$/i.exec(request.headers.get("authorization") ?? "")?.[1];
    if (!token) { status = 401; invalid("Sign in to Scout."); }
    // Worker identity is selected by a dedicated header, never a user-supplied workspace ID.
    const isWorker = request.headers.get("x-scout-worker") === "1";
    const identity = isWorker ? await deps.worker(token!) : await deps.user(token!);
    if (!identity) { status = 401; invalid("Scout credentials are invalid or revoked."); }
    const reader = request.body?.getReader();
    if (!reader) invalid("JSON required.");
    let size = 0; const chunks: Uint8Array[] = [];
    try { while (true) { const { value, done } = await reader!.read(); if (done) break;
      size += value.length; if (size > 196608) { await reader!.cancel(); invalid("Request exceeds 192 KiB."); } chunks.push(value); }
    } finally { reader!.releaseLock(); }
    const bytes = new Uint8Array(size); let offset = 0;
    for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.length; }
    let input; try { input = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes)); } catch { invalid("Valid JSON required."); }
    const op = input?.op; validateInput(op, input, isWorker);
    const w = isWorker ? identity as { worker_id: string; workspace_id: string } : null;
    const workspace = w?.workspace_id ?? request.headers.get("x-workspace-id");
    if (!workspace || !UUID.test(workspace)) invalid("Select a workspace.");
    const result = await deps.rpc({ p_workspace_id: workspace, p_user_id: w ? null : identity,
      p_worker_id: w?.worker_id ?? null, p_op: op, p_input: input });
    return new Response(JSON.stringify(result), { headers });
  } catch (e) {
    const message = e instanceof Error ? e.message : "Research integration is temporarily unavailable.";
    // Database failures use safe messages chosen by the stored procedure, never raw SQL details.
    const safe = message.startsWith("SCOUT:") ? message.slice(6) :
      e instanceof Error ? message : "Research integration is temporarily unavailable.";
    return new Response(JSON.stringify({ error: { code: status === 401 ? "invalid_credential" : "invalid_contract", safe_message: safe } }), { status, headers });
  }
}
