import { scrape, ScrapingError, type Provider } from "./mcp.ts";
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const headers = { "access-control-allow-origin": "*", "access-control-allow-methods": "POST, OPTIONS",
  "access-control-allow-headers": "authorization, apikey, content-type, x-client-info, x-workspace-id", "content-type": "application/json", "cache-control": "no-store" };
export function publicPage(value: unknown): value is string {
  if (typeof value !== "string" || value.length > 2048 || /[\s\\\x00-\x1f]/.test(value)) return false;
  try {
    const u = new URL(value);
    return u.protocol === "https:" && !u.username && !u.password && !u.hash && (!u.port || u.port === "443") &&
      /^(?:[a-z0-9-]+\.)+[a-z][a-z0-9-]*$/i.test(u.hostname) && !/\.(local|internal|localhost|test|invalid)$/i.test(u.hostname) &&
      !["iprsearch.ipindia.gov.in", "ipindiaservices.gov.in"].includes(u.hostname);
  } catch { return false; }
}
export interface Dependencies {
  user(token: string): Promise<string | null>;
  rpc(args: Record<string, unknown>): Promise<any>;
  scrape?: typeof scrape;
}
export async function handlePersonalScraping(request: Request, deps: Dependencies) {
  if (request.method === "OPTIONS") return new Response(null, { status: 204, headers });
  let status = 400;
  try {
    if (request.method !== "POST") throw new ScrapingError("POST required.");
    const token = /^Bearer (\S+)$/i.exec(request.headers.get("authorization") ?? "")?.[1];
    const user = token ? await deps.user(token) : null;
    if (!user) { status = 401; throw new ScrapingError("Sign in to Scout."); }
    const workspace = request.headers.get("x-workspace-id");
    if (!workspace || !uuid.test(workspace)) throw new ScrapingError("Select a workspace.");
    const reader = request.body?.getReader(); if (!reader) throw new ScrapingError("JSON required.");
    let body = "", size = 0; const decoder = new TextDecoder();
    try { while (true) { const { value, done } = await reader.read(); if (done) break; size += value.length;
      if (size > 8192) throw new ScrapingError("Request exceeds 8 KiB."); body += decoder.decode(value, { stream: true }); }
    } finally { await reader.cancel().catch(() => {}); reader.releaseLock(); }
    let input; try { input = JSON.parse(body); } catch { throw new ScrapingError("Valid JSON required."); }
    if (!input || Array.isArray(input) || typeof input !== "object" || !["status", "connect", "disconnect", "scrape"].includes(input.op)) throw new ScrapingError("Unknown operation.");
    const allowed = input.op === "status" ? ["op", "company_id"] : input.op === "connect" ? ["op", "provider", "api_key", "daily_limit"]
      : input.op === "disconnect" ? ["op", "provider"] : ["op", "provider", "url", "company_id", "idempotency_key"];
    if (Object.keys(input).some(k => !allowed.includes(k))) throw new ScrapingError("Unexpected request fields.");
    if (input.op !== "status" && !["firecrawl", "tavily", "gemini", "groq"].includes(input.provider)) throw new ScrapingError("Choose a supported provider.");
    if (input.company_id !== undefined && !uuid.test(input.company_id)) throw new ScrapingError("Invalid company.");
    const prefixes: Record<string, string> = { firecrawl: "fc-", tavily: "tvly-", gemini: "", groq: "gsk_" };
    if (input.op === "connect" && (typeof input.api_key !== "string" || !/^[A-Za-z0-9_-]{20,255}$/.test(input.api_key) ||
      !input.api_key.startsWith(prefixes[input.provider]) || !Number.isInteger(input.daily_limit) || input.daily_limit < 1 || input.daily_limit > (input.provider === "gemini" ? 10 : 100))) throw new ScrapingError("Check your provider key and daily limit.");
    if (input.op === "scrape" && !["firecrawl", "tavily"].includes(input.provider)) throw new ScrapingError("Choose Firecrawl or Tavily for scraping.");
    if (input.op === "scrape" && (!publicPage(input.url) || !uuid.test(input.idempotency_key))) throw new ScrapingError("Use a public HTTPS page without credentials. Capture inPASS manually.");
    const rpc = (op: string, payload: unknown) => deps.rpc({ p_workspace_id: workspace, p_user_id: user, p_op: op, p_input: payload });
    if (input.op !== "scrape") return new Response(JSON.stringify(await rpc(input.op, input)), { headers });
    const started = await rpc("start", input);
    if (!started.execute) return new Response(JSON.stringify({ request: started.request }), { headers });
    let result, error;
    try { result = await (deps.scrape ?? scrape)(input.provider as Provider, started.api_key, input.url); }
    catch (e) { error = e instanceof ScrapingError ? e.message : "Provider connection unavailable. Check usage before trying again."; }
    // Completion can be replayed by its immutable request ID without another provider call.
    const completed = await rpc("finish", { request_id: started.request.id, ...(result ? { result } : { safe_error: error }) });
    return new Response(JSON.stringify(completed), { headers });
  } catch (e) {
    const safe = e instanceof ScrapingError ? e.message : e instanceof Error && e.message.startsWith("SCOUT:") ? e.message.slice(6) : "Personal scraping is temporarily unavailable. Refresh history before trying again.";
    return new Response(JSON.stringify({ error: { code: status === 401 ? "invalid_credential" : "invalid_request", safe_message: safe } }), { status, headers });
  }
}
