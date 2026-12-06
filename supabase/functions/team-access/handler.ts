const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const headers = { "content-type": "application/json", "cache-control": "no-store", "access-control-allow-origin": "*",
  "access-control-allow-methods": "POST, OPTIONS", "access-control-allow-headers": "authorization, apikey, content-type, x-client-info, x-workspace-id" };
export interface TeamDeps {
  user(token: string): Promise<string | null>;
  rpc(args: Record<string, unknown>): Promise<any>;
  invite(email: string): Promise<{ user_id: string; token_hash: string }>;
}
export async function handleTeamAccess(request: Request, deps: TeamDeps): Promise<Response> {
  if (request.method === "OPTIONS") return new Response(null, { status: 204, headers });
  let status = 400;
  try {
    if (request.method !== "POST") throw Error("SCOUT:POST required.");
    const token = /^Bearer (\S+)$/i.exec(request.headers.get("authorization") ?? "")?.[1];
    const user = token ? await deps.user(token) : null;
    if (!user) { status = 401; throw Error("SCOUT:Sign in to Scout."); }
    const reader = request.body?.getReader(); if (!reader) throw Error("SCOUT:JSON required.");
    const chunks: Uint8Array[] = []; let length = 0;
    try { while (true) { const { done, value } = await reader.read(); if (done) break;
      length += value.length; if (length > 4096) throw Error("SCOUT:Request too large."); chunks.push(value); }
    } finally { await reader.cancel().catch(() => {}); reader.releaseLock(); }
    const bytes = new Uint8Array(length); let at = 0;
    for (const chunk of chunks) { bytes.set(chunk, at); at += chunk.length; }
    const input = JSON.parse(new TextDecoder().decode(bytes));
    if (!input || Array.isArray(input) || typeof input !== "object" || !["status", "invite", "accept", "revoke"].includes(input.op)) throw Error("SCOUT:Unknown team operation.");
    const allowed = input.op === "invite" ? ["op", "email", "role", "request_id"] : input.op === "revoke" ? ["op", "invitation_id"] : ["op"];
    if (Object.keys(input).some(k => !allowed.includes(k))) throw Error("SCOUT:Unexpected request fields.");
    const workspace = input.op === "accept" ? null : request.headers.get("x-workspace-id");
    if (input.op !== "accept" && (!workspace || !uuid.test(workspace))) throw Error("SCOUT:Select a workspace.");
    const rpc = (op: string, payload: unknown) => deps.rpc({ p_user_id: user, p_workspace_id: workspace, p_op: op, p_input: payload });
    if (input.op === "accept" || input.op === "status") return new Response(JSON.stringify(await rpc(input.op, {})), { headers });
    if (input.op === "revoke") {
      if (!uuid.test(input.invitation_id)) throw Error("SCOUT:Invalid invitation.");
      return new Response(JSON.stringify(await rpc("revoke", input)), { headers });
    }
    if (typeof input.email !== "string" || input.email.length > 254 || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(input.email.trim()) ||
      !["analyst", "viewer"].includes(input.role) || !uuid.test(input.request_id)) throw Error("SCOUT:Enter a valid email and team role.");
    input.email = input.email.trim().toLowerCase();
    const reserved = await rpc("reserve", input); // Admin check and rate limit happen before generating credentials.
    if (!reserved.needs_setup) return new Response(JSON.stringify({ invitation_id: reserved.invitation_id, needs_setup: false }), { headers });
    try {
      const issued = await deps.invite(input.email);
      if (!uuid.test(issued.user_id) || !/^[A-Za-z0-9_-]{32,512}$/.test(issued.token_hash)) throw Error();
      await rpc("issued", { invitation_id: reserved.invitation_id, auth_user_id: issued.user_id });
      // Only this authorized administrator receives this single-use setup token. Never stored in the invitation table.
      return new Response(JSON.stringify({ invitation_id: reserved.invitation_id, needs_setup: true, token_hash: issued.token_hash }), { headers });
    } catch {
      await rpc("failed", { invitation_id: reserved.invitation_id });
      throw Error("SCOUT:Could not create a setup link. Check the address and generate a new invitation.");
    }
  } catch (e) {
    const safe = e instanceof Error && e.message.startsWith("SCOUT:") ? e.message.slice(6) : "Team access is temporarily unavailable. Try again later.";
    return new Response(JSON.stringify({ error: { code: status === 401 ? "invalid_credential" : "invalid_request", safe_message: safe } }), { status, headers });
  }
}
