// A deliberately small, bounded Streamable HTTP client. No arbitrary endpoints,
// tool execution, provider redirects, model prompts, or automatic retries.
export type Provider = "firecrawl" | "tavily";
const endpoints = { firecrawl: "https://mcp.firecrawl.dev/v2/mcp", tavily: "https://mcp.tavily.com/mcp/" };
export class ScrapingError extends Error {}
const fail = (message: string): never => { throw new ScrapingError(message); };

export async function scrape(provider: Provider, key: string, url: string, send: typeof fetch = fetch) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 70_000);
  let session = "", version = "2025-06-18", id = 0;
  async function rpc(method: string, params: unknown, notification = false): Promise<any> {
    const requestId = notification ? undefined : ++id;
    const response = await send(endpoints[provider], { method: "POST", redirect: "error", signal: controller.signal,
      headers: { authorization: `Bearer ${key}`, accept: "application/json, text/event-stream", "content-type": "application/json",
        "MCP-Protocol-Version": version, ...(session ? { "Mcp-Session-Id": session } : {}) },
      body: JSON.stringify({ jsonrpc: "2.0", ...(notification ? {} : { id: requestId }), method, params }) });
    if (!response.ok) { await response.body?.cancel(); fail(response.status === 401 || response.status === 403
      ? "Provider rejected your key. Update your personal connection."
      : response.status === 429 ? "Your provider account is out of credits or rate limited. Check its dashboard."
      : "Provider request failed. Check provider usage before trying a new request."); }
    session = response.headers.get("mcp-session-id") || session;
    if (session.length > 512 || /[\r\n]/.test(session)) fail("Invalid provider session.");
    if (notification) { await response.body?.cancel(); return; }
    const reader = response.body?.getReader();
    if (!reader) fail("Provider returned an empty response.");
    const decoder = new TextDecoder(); let text = "", total = 0;
    const sse = response.headers.get("content-type")?.includes("text/event-stream");
    function answer(value: any) {
      if (value?.jsonrpc !== "2.0" || value.id !== requestId) return undefined;
      if (value.error) fail("Provider could not complete this request. Check provider usage before trying again.");
      return value.result;
    }
    try {
      while (true) {
        const { value, done } = await reader!.read();
        if (value) { total += value.length; if (total > 1_048_576) fail("Provider response exceeded 1 MiB. Check usage before retrying."); text += decoder.decode(value, { stream: true }); }
        if (sse) {
          text = text.replace(/\r\n/g, "\n");
          let boundary;
          while ((boundary = text.indexOf("\n\n")) >= 0) {
            const event = text.slice(0, boundary); text = text.slice(boundary + 2);
            const data = event.split("\n").filter(line => line.startsWith("data:")).map(line => line.slice(5).trimStart()).join("\n");
            if (data) { const result = answer(JSON.parse(data)); if (result !== undefined) return result; }
          }
        }
        if (done) break;
      }
      if (!sse) { const result = answer(JSON.parse(text)); if (result !== undefined) return result; }
      fail("Provider did not return a completed response. Check usage before retrying.");
    } finally { await reader!.cancel().catch(() => {}); reader!.releaseLock(); }
  }
  try {
    const init = await rpc("initialize", { protocolVersion: version, capabilities: {}, clientInfo: { name: "scout-personal-scraping", version: "1.0.0" } });
    if (!["2025-06-18", "2025-03-26", "2024-11-05", "2025-11-25"].includes(init?.protocolVersion)) fail("Provider MCP version is not supported.");
    version = init.protocolVersion;
    await rpc("notifications/initialized", {}, true);
    const tools = await rpc("tools/list", {});
    const name = provider === "firecrawl" ? "firecrawl_scrape" : "tavily_extract";
    if (!Array.isArray(tools?.tools) || !tools.tools.some((t: any) => t.name === name)) fail("Provider does not expose the required scraping tool.");
    const result = await rpc("tools/call", { name, arguments: provider === "firecrawl"
      ? { url, formats: ["markdown"], onlyMainContent: true }
      : { urls: [url], extract_depth: "basic", format: "markdown", include_images: false } });
    if (result?.isError) fail("Provider could not scrape this page. Check your key, credits and page access in its dashboard.");
    const structured = result?.structuredContent;
    const blocks = Array.isArray(result?.content) ? result.content.filter((b: any) => b.type === "text" && typeof b.text === "string").map((b: any) => b.text) : [];
    let data: any = structured;
    if (!data && blocks.length === 1) { try { data = JSON.parse(blocks[0]); } catch { /* Some MCP servers return formatted text. */ } }
    if (data?.success === false || (provider === "tavily" && Array.isArray(data?.results) && !data.results.length)) fail("Provider returned no readable page content.");
    const raw = data?.data?.markdown ?? data?.markdown ?? data?.results?.[0]?.raw_content ?? blocks.join("\n\n");
    if (typeof raw !== "string" || !raw.trim()) fail("Provider returned no readable page content.");
    // Defensively remove an echoed credential before any persistence or browser response.
    const clean = raw.replaceAll(key, "[credential removed]");
    return { text: clean.slice(0, 16000), truncated: clean.length > 16000, source_url: url,
      retrieved_at: new Date().toISOString(), tool: name, credit_usage: "Check your provider dashboard for billed credits." };
  } catch (error) {
    if (error instanceof ScrapingError) throw error;
    fail("Provider connection interrupted or returned invalid data. Check usage before submitting a new request.");
  } finally {
    clearTimeout(timer); controller.abort();
    // Explicitly release an established session; never retry a charged tools/call.
    if (session) await send(endpoints[provider], { method: "DELETE", redirect: "error", signal: AbortSignal.timeout(2000),
      headers: { authorization: `Bearer ${key}`, "Mcp-Session-Id": session, "MCP-Protocol-Version": version } }).then(r => r.body?.cancel()).catch(() => {});
  }
}
