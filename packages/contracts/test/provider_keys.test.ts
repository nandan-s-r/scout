import test from "node:test";
import assert from "node:assert/strict";
import { handleCredentials } from "../../../supabase/functions/provider-credentials/handler.ts";
import { handlePersonalScraping } from "../../../supabase/functions/personal-scraping/handler.ts";
const workspace = "11111111-1111-4111-8111-111111111111", user = "22222222-2222-4222-8222-222222222222";
const input = { job_id: workspace, lease_id: user, fence: 1, provider: "groq" };
const request = (body: unknown) => new Request("https://scout.test", { method: "POST", headers: { authorization: `Bearer ${"w".repeat(40)}`, "x-workspace-id": workspace }, body: JSON.stringify(body) });

test("worker key retrieval authenticates before reading any request body", async () => {
  let calls = 0;
  const response = await handleCredentials(request(input), { worker: async () => null, rpc: async () => { calls++; } });
  assert.equal(response.status, 401); assert.equal(calls, 0);
});
test("worker key retrieval rejects user/workspace overrides, unknown providers and invalid leases", async () => {
  for (const body of [{ ...input, user_id: user }, { ...input, workspace_id: workspace }, { ...input, provider: "gemini" }, { ...input, fence: 0 }, { ...input, lease_id: "invalid" }, { ...input, endpoint: "https://other.test" }]) {
    const response = await handleCredentials(request(body), { worker: async () => ({ worker_id: user, workspace_id: workspace }), rpc: async () => assert.fail("invalid input reached database") });
    assert.equal(response.status, 400);
  }
});
test("worker key retrieval uses authenticated scope and never echoes SQL failures", async () => {
  const response = await handleCredentials(request(input), { worker: async () => ({ worker_id: user, workspace_id: workspace }), rpc: async args => {
    assert.equal(args.p_workspace_id, workspace); assert.equal(args.p_worker_id, user); throw Error("SQL secret provider key diagnostic");
  } });
  assert.equal(response.status, 400); assert.equal((await response.text()).includes("diagnostic"), false);
});
test("provider key management accepts all four providers and returns metadata only", async () => {
  for (const [provider, prefix] of [["gemini", "AIza"], ["groq", "gsk_"], ["firecrawl", "fc-"], ["tavily", "tvly-"]]) {
    const apiKey = prefix + "x".repeat(40);
    const response = await handlePersonalScraping(request({ op: "connect", provider, api_key: apiKey, daily_limit: 5 }), {
      user: async () => user, rpc: async args => { assert.equal(args.p_user_id, user); assert.equal(args.p_op, "connect"); return { saved: true }; },
    });
    assert.equal(response.status, 200); assert.equal((await response.text()).includes(apiKey), false);
  }
});
test("Gemini and Groq keys cannot accidentally call a scraping provider", async () => {
  for (const provider of ["gemini", "groq"]) {
    const response = await handlePersonalScraping(request({ op: "scrape", provider, url: "https://example.com/", idempotency_key: workspace }), {
      user: async () => user, rpc: async () => assert.fail("must reject before reserving"),
    });
    assert.equal(response.status, 400);
  }
});
