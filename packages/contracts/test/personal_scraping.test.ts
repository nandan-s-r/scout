import test from "node:test";
import assert from "node:assert/strict";
import { handlePersonalScraping, publicPage } from "../../../supabase/functions/personal-scraping/handler.ts";
import { scrape } from "../../../supabase/functions/personal-scraping/mcp.ts";
const ws = "11111111-1111-4111-8111-111111111111", user = "22222222-2222-4222-8222-222222222222";
const input = { op: "scrape", provider: "tavily", url: "https://example.com/", idempotency_key: ws };
const request = (body: unknown) => new Request("https://scout.test", { method: "POST", headers: { authorization: "Bearer authorized", "x-workspace-id": ws }, body: JSON.stringify(body) });
test("personal scraping authenticates before reading credentials", async () => {
  let calls = 0;
  const response = await handlePersonalScraping(request({ op: "connect", api_key: "secret" }), { user: async () => null, rpc: async () => { calls++; } });
  assert.equal(response.status, 401); assert.equal(calls, 0);
});
test("personal scraping rejects arbitrary endpoints, identity overrides, private URLs and inPASS", async () => {
  for (const url of ["http://example.com", "https://127.0.0.1/", "https://user:key@example.com/", "https://x.internal/", "https://[::1]/", "https://example.com:8443/", "https://iprsearch.ipindia.gov.in/PublicSearch/"]) assert.equal(publicPage(url), false, url);
  for (const body of [{ ...input, user_id: ws }, { ...input, endpoint: "https://evil.com" }, { ...input, provider: "custom" }, { op: "finish" }]) {
    const response = await handlePersonalScraping(request(body), { user: async () => user, rpc: async () => { throw Error("unreachable"); } });
    assert.equal(response.status, 400);
  }
});
test("replayed personal requests never call the provider or return the key", async () => {
  const response = await handlePersonalScraping(request(input), { user: async () => user,
    rpc: async a => { assert.equal(a.p_user_id, user); assert.equal(a.p_workspace_id, ws); assert.equal(a.p_op, "start"); return { execute: false, api_key: "never expose", request: { state: "completed" } }; },
    scrape: async () => { throw Error("must not charge twice"); } });
  assert.deepEqual(await response.json(), { request: { state: "completed" } });
});
test("personal scrape failures are recorded without fallback or leaking provider errors", async () => {
  const ops: string[] = [];
  const response = await handlePersonalScraping(request(input), { user: async () => user,
    rpc: async a => { ops.push(a.p_op as string); return a.p_op === "start" ? { execute: true, api_key: "private-key", request: { id: ws } } : { request: { state: "failed" } }; },
    scrape: async () => { throw Error("private-key URL and provider diagnostic"); } });
  assert.deepEqual(ops, ["start", "finish"]); assert.equal(response.status, 200); assert.equal((await response.text()).includes("private-key"), false);
});
function fakeMcp(provider: string, sse: boolean, failed = false) {
  const calls: any[] = [];
  const send = (async (url: string, init: RequestInit) => {
    assert.equal(url, provider === "firecrawl" ? "https://mcp.firecrawl.dev/v2/mcp" : "https://mcp.tavily.com/mcp/");
    assert.equal(init.redirect, "error"); assert.equal((init.headers as any).authorization, "Bearer private-key");
    if (init.method === "DELETE") return new Response(null, { status: 204 });
    const body = JSON.parse(init.body as string); calls.push(body);
    if (body.method === "notifications/initialized") return new Response(null, { status: 202 });
    const name = provider === "firecrawl" ? "firecrawl_scrape" : "tavily_extract";
    const result = body.method === "initialize" ? { protocolVersion: "2025-06-18" } : body.method === "tools/list" ? { tools: [{ name }] }
      : { isError: failed, structuredContent: provider === "firecrawl" ? { markdown: "Page private-key " + "x".repeat(16000) } : { results: [{ raw_content: "Public page evidence" }] } };
    const message = JSON.stringify({ jsonrpc: "2.0", id: body.id, result });
    return new Response(sse ? `event: message\ndata: ${message}\n\n` : message,
      { headers: { "content-type": sse ? "text/event-stream" : "application/json", "mcp-session-id": "test-session" } });
  }) as typeof fetch;
  return { send, calls };
}
test("Firecrawl MCP initializes, discovers, calls only one bounded scrape, and redacts echoed keys", async () => {
  const { send, calls } = fakeMcp("firecrawl", true);
  const result = await scrape("firecrawl", "private-key", input.url, send);
  assert.equal(result.text.includes("private-key"), false); assert.equal(result.text.length, 16000); assert.equal(result.truncated, true);
  assert.deepEqual(calls.map(c => c.method), ["initialize", "notifications/initialized", "tools/list", "tools/call"]);
  assert.deepEqual(calls[3].params, { name: "firecrawl_scrape", arguments: { url: input.url, formats: ["markdown"], onlyMainContent: true } });
});
test("Tavily MCP uses basic extract for exactly one URL", async () => {
  const { send, calls } = fakeMcp("tavily", false);
  const result = await scrape("tavily", "private-key", input.url, send);
  assert.equal(result.text, "Public page evidence");
  assert.deepEqual(calls[3].params, { name: "tavily_extract", arguments: { urls: [input.url], extract_depth: "basic", format: "markdown", include_images: false } });
});
test("MCP tool errors never become completed captures and are not retried", async () => {
  const { send, calls } = fakeMcp("tavily", true, true);
  await assert.rejects(scrape("tavily", "private-key", input.url, send), /could not scrape/);
  assert.equal(calls.filter(c => c.method === "tools/call").length, 1);
});
test("provider authentication failures stop immediately without shared credit fallback", async () => {
  let calls = 0;
  const send = (async () => { calls++; return new Response("private diagnostics", { status: 401 }); }) as typeof fetch;
  await assert.rejects(scrape("tavily", "private-key", input.url, send), /rejected your key/);
  assert.equal(calls, 1);
});
