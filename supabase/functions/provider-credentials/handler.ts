// Only a scoped worker with a current job lease can receive a request author's key.
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
export interface CredentialDeps {
  worker(token: string): Promise<{ worker_id: string; workspace_id: string } | null>;
  rpc(args: Record<string, unknown>): Promise<unknown>;
}
export async function handleCredentials(request: Request, deps: CredentialDeps): Promise<Response> {
  const headers = { "content-type": "application/json", "cache-control": "no-store" };
  let status = 400;
  try {
    if (request.method !== "POST") throw Error();
    const token = /^Bearer ([A-Za-z0-9_.-]{32,512})$/.exec(request.headers.get("authorization") ?? "")?.[1];
    const worker = token ? await deps.worker(token) : null;
    if (!worker) { status = 401; throw Error(); }
    const reader = request.body?.getReader(); if (!reader) throw Error();
    const bytes: number[] = [];
    try { while (true) { const { done, value } = await reader.read(); if (done) break;
      if (bytes.length + value.length > 2048) throw Error(); bytes.push(...value); }
    } finally { await reader.cancel().catch(() => {}); reader.releaseLock(); }
    const input = JSON.parse(new TextDecoder().decode(new Uint8Array(bytes)));
    if (!input || typeof input !== "object" || Array.isArray(input) ||
      Object.keys(input).some(k => !["job_id", "lease_id", "fence", "provider"].includes(k)) ||
      !uuid.test(input.job_id) || !uuid.test(input.lease_id) || !Number.isInteger(input.fence) || input.fence < 1 ||
      !["groq", "tavily"].includes(input.provider)) throw Error();
    const data = await deps.rpc({ p_worker_id: worker.worker_id, p_workspace_id: worker.workspace_id, p_input: input });
    return new Response(JSON.stringify(data), { headers });
  } catch {
    // Never echo the request, credential, SQL details or provider response.
    return new Response(JSON.stringify({ error: "Personal provider access unavailable. No shared fallback was used." }), { status, headers });
  }
}
