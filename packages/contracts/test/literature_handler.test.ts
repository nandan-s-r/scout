import test from "node:test";
import assert from "node:assert/strict";
import { handleLiterature, publicReference, validateInput } from "../../../supabase/functions/literature-review/handler.ts";
const ws = "11111111-1111-4111-8111-111111111111", user = "22222222-2222-4222-8222-222222222222";
const review = { op: "enqueue", company_id: ws, idempotency_key: user, question: "What measured evidence supports this claim?", documents: [{ url: "https://arxiv.org/pdf/2409.13740" }] };
function request(body: unknown, worker = false, token = "authorized") {
  return new Request("https://example.com/literature-review", { method: "POST", headers: {
    authorization: "Bearer " + token, "x-workspace-id": ws, ...(worker ? { "x-scout-worker": "1" } : {}),
  }, body: JSON.stringify(body) });
}
test("literature credentials are checked before parsing or RPC", async () => {
  let calls = 0;
  const r = await handleLiterature(request(review, false, "wrong"), { user: async () => null, worker: async () => null, rpc: async () => { calls++; } });
  assert.equal(r.status, 401); assert.equal(calls, 0);
});
test("literature worker scope comes from identity, never the workspace header", async () => {
  let args: any;
  const r = await handleLiterature(request({ op: "worker_claim", ready: false, model: "gemini/test" }, true), {
    user: async () => null, worker: async () => ({ worker_id: user, workspace_id: user }), rpc: async a => { args = a; return { review: null }; },
  });
  assert.equal(r.status, 200); assert.equal(args.p_workspace_id, user); assert.equal(args.p_user_id, null);
});
test("user JWT cannot invoke literature worker completion", async () => {
  const r = await handleLiterature(request({ op: "worker_complete" }), { user: async () => user, worker: async () => null, rpc: async () => { throw Error("must not call"); } });
  assert.equal(r.status, 400);
});
test("paper sources cannot smuggle text, credentials or local endpoints", () => {
  for (const url of ["http://arxiv.org/x", "https://127.0.0.1/x", "https://x.local/x", "https://user:secret@arxiv.org/x", "https://arxiv.org:8443/x"]) assert.equal(publicReference(url), false);
  assert.throws(() => validateInput("enqueue", { ...review, documents: [{ url: review.documents[0].url, text: "private injected payload" }] }, false));
  assert.throws(() => validateInput("enqueue", { ...review, documents: new Array(7).fill(review.documents[0]) }, false));
  assert.doesNotThrow(() => validateInput("enqueue", review, false));
});
test("patent capture requires an official source and a recorded publication status", () => {
  const patent = { op: "patent_capture", company_id: ws, idempotency_key: user, application_number: "TEST-APPLICATION", title: "Integration fixture", applicants: "Fixture applicant", patent_status: "published_application", source_url: "https://iprsearch.ipindia.gov.in/PublicSearch/PublicationSearch", observed_on: "2026-12-06", excerpt: "This is a validation test excerpt, never a real patent record." };
  assert.doesNotThrow(() => validateInput(patent.op, patent, false));
  assert.throws(() => validateInput(patent.op, { ...patent, source_url: "https://example.com/fake" }, false));
});
