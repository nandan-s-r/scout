// Runs the worker-control Edge Function core under Node (node --experimental-strip-types).
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { createHash } from "node:crypto";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import Ajv2020 from "ajv/dist/2020.js";
import addFormats from "ajv-formats";
import { handleWorkerControl, type WorkerDeps } from "../../../supabase/functions/_shared/worker.ts";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const BASE = "https://scout.247vc.internal/contracts/";
const ajv = new (Ajv2020 as any)({ allErrors: true, strict: false });
(addFormats as any)(ajv);
for (const f of readdirSync(join(root, "schemas"))) ajv.addSchema(JSON.parse(readFileSync(join(root, "schemas", f), "utf8")));
const vReq = ajv.getSchema(BASE + "worker_control.schema.json#/$defs/request");
const vRes = ajv.getSchema(BASE + "worker_control.schema.json#/$defs/response");
const fx = (n: string) => JSON.parse(readFileSync(join(root, "fixtures", "valid", n + ".json"), "utf8")).data;

const TOKEN = "scout_wk_" + "a".repeat(40);
const TOKEN_HASH = createHash("sha256").update(TOKEN).digest("hex");

function deps(rpcImpl?: (name: string, args: any) => any) {
  const calls: { name: string; args: any }[] = [];
  const d: WorkerDeps = {
    authenticate: async (h) => (h === TOKEN_HASH ? { worker_id: "w-1", workspace_id: "ws-1" } : null),
    rpc: async (name, args) => { calls.push({ name, args }); return rpcImpl ? rpcImpl(name, args) : defaultEnv(name); },
    validate: (b) => (vReq(b) ? [] : (vReq.errors ?? []).map((e: any) => ({ path: e.instancePath || "/", message: e.message }))),
    sha256Hex: async (s) => createHash("sha256").update(s).digest("hex"),
    now: () => "2026-11-28T10:00:00Z",
    requestId: () => "req_test",
  };
  return { d, calls };
}
function defaultEnv(name: string) {
  const map: Record<string, string> = { worker_claim: "wc_claim_response_job", worker_heartbeat: "wc_heartbeat_response",
    worker_commit_batch: "wc_commit_batch_response" };
  const r = fx(map[name] ?? "wc_heartbeat_response");
  const kind = name.replace("worker_", "");
  return { lease_expires_at: r.lease_expires_at, cancel_requested: r.cancel_requested, budgets: r.budgets,
           result: map[name] ? r.result : { kind } };
}
const call = (body: unknown, d: WorkerDeps, auth: string | null = `Bearer ${TOKEN}`, method = "POST") =>
  handleWorkerControl(method, auth, typeof body === "string" ? body : JSON.stringify(body), d);

for (const [fixture, rpc] of [["wc_claim_request", "worker_claim"], ["wc_heartbeat_request", "worker_heartbeat"],
  ["wc_checkpoint_request", "worker_checkpoint"], ["wc_commit_batch_request", "worker_commit_batch"],
  ["wc_complete_request", "worker_complete"], ["wc_fail_request", "worker_fail"]] as const) {
  test(`${fixture} -> ${rpc}, response matches contract`, async () => {
    const { d, calls } = deps();
    const res = await call(fx(fixture), d);
    assert.equal(res.status, 200, JSON.stringify(res.body));
    assert.equal(calls[0].name, rpc);
    assert.equal(calls[0].args.p_worker_id, "w-1", "worker id comes from the token, not the body");
    assert.ok(vRes(res.body), JSON.stringify(vRes.errors));
  });
}

test("missing / wrong / revoked token -> 401 and no RPC", async () => {
  for (const auth of [null, "Bearer short", `Bearer ${"b".repeat(40)}`, `Basic ${TOKEN}`]) {
    const { d, calls } = deps();
    const res = await call(fx("wc_claim_request"), d, auth);
    assert.equal(res.status, 401);
    assert.equal(calls.length, 0);
    assert.ok(vRes(res.body), JSON.stringify(vRes.errors));
  }
});

test("oversized body -> 413 before auth lookup", async () => {
  const { d, calls } = deps();
  const res = await call("x".repeat(256 * 1024 + 1), d);
  assert.equal(res.status, 413);
  assert.equal(calls.length, 0);
});

test("unknown op, bad JSON, contract violation, GET -> 400", async () => {
  for (const b of [{ op: "drop_table", schema_version: "1.0" }, "{not json",
                   { op: "heartbeat", schema_version: "1.0", job_id: "x" }]) {
    const { d, calls } = deps();
    const res = await call(b, d);
    assert.equal(res.status, 400, JSON.stringify(res.body));
    assert.equal(calls.length, 0);
  }
  const { d } = deps();
  assert.equal((await call(fx("wc_claim_request"), d, `Bearer ${TOKEN}`, "GET")).status, 400);
});

test("DB contract errors map to HTTP codes; unknown DB errors are not leaked", async () => {
  for (const [code, status] of [["stale_lease", 409], ["idempotency_conflict", 409], ["cancelled", 409],
                                ["not_found", 404], ["forbidden", 403]] as const) {
    const { d } = deps(() => { throw { message: code, details: code }; });
    const res: any = await call(fx("wc_commit_batch_request"), d);
    assert.equal(res.status, status);
    assert.equal(res.body.error.code, code);
    assert.equal(res.body.cancel_requested, code === "cancelled");
    assert.ok(vRes(res.body), JSON.stringify(vRes.errors));
  }
  const { d } = deps(() => { throw { message: 'relation "secret_table" does not exist' }; });
  const res: any = await call(fx("wc_claim_request"), d);
  assert.equal(res.status, 503);
  assert.ok(!JSON.stringify(res.body).includes("secret_table"));
});
