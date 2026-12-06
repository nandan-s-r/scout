// Optional operator smoke test. Receives an existing Tavily key only via the environment.
// Does not save it as a personal connection or print any provider content/credentials.
import { scrape } from "../supabase/functions/personal-scraping/mcp.ts";
if (!process.env.SCOUT_MCP_TEST_KEY) throw Error("Set SCOUT_MCP_TEST_KEY in the invoking process only.");
try {
  const result = await scrape("tavily", process.env.SCOUT_MCP_TEST_KEY, "https://example.com/");
  console.log(JSON.stringify({ provider: "tavily", transport: "MCP", completed: true, characters: result.text.length,
    tool: result.tool, truncated: result.truncated, source_url: result.source_url }));
} catch {
  console.log(JSON.stringify({ provider: "tavily", completed: false, message: "MCP smoke test failed; no credential or provider diagnostic was printed." }));
  process.exitCode = 1;
}
