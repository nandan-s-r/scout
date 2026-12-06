// Local worker-control server for integration tests. Uses the SAME handleWorkerControl as the Edge Function;
// only the transport differs (pg instead of PostgREST). env: SCOUT_TEST_DB (postgres DSN), PORT (default 54480)
import { createServer } from "node:http";
import { createHash, randomUUID } from "node:crypto";
import { readFileSync, readdirSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import pg from "pg";
import Ajv2020 from "ajv/dist/2020.js";
import addFormats from "ajv-formats";
import { handleWorkerControl } from "../../supabase/functions/_shared/worker.ts";

const here = dirname(fileURLToPath(import.meta.url));
const schemas = join(here, "../../packages/contracts/schemas");
const ajv = new (Ajv2020 as any)({ allErrors: true, strict: false });
(addFormats as any)(ajv);
for (const f of readdirSync(schemas)) ajv.addSchema(JSON.parse(readFileSync(join(schemas, f), "utf8")));
const vReq = ajv.getSchema("https://scout.247vc.internal/contracts/worker_control.schema.json#/$defs/request");

const pool = new pg.Pool({ connectionString: process.env.SCOUT_TEST_DB });
const ARGS: Record<string, string[]> = {
  worker_claim: ["p_worker_id"],
  worker_claim_with_sources: ["p_worker_id","p_sources"],
  worker_heartbeat: ["p_worker_id", "p_job_id", "p_lease_id", "p_fence", "p_progress"],
  worker_discovery_plan: ["p_worker_id", "p_job_id", "p_lease_id", "p_fence", "p_plan"],
  worker_checkpoint: ["p_worker_id", "p_job_id", "p_lease_id", "p_fence", "p_step"],
  worker_reserve_usage: ["p_worker_id", "p_body"],
  worker_commit_batch: ["p_worker_id", "p_body"],
  worker_complete: ["p_worker_id", "p_job_id", "p_lease_id", "p_fence", "p_outcome", "p_summary", "p_missing"],
  worker_fail: ["p_worker_id", "p_job_id", "p_lease_id", "p_fence", "p_error_code", "p_safe_message", "p_retryable"],
};
const CAST: Record<string, string> = { p_plan: "::jsonb", p_sources: "::jsonb", p_progress: "::jsonb", p_step: "::jsonb", p_body: "::jsonb", p_missing: "::text[]" };

async function rpc(name: string, args: Record<string, unknown>) {
  const names = ARGS[name];
  const vals = names.map((n) => (CAST[n] === "::jsonb" && args[n] != null ? JSON.stringify(args[n]) : args[n]));
  const ph = names.map((n, i) => `${n} => $${i + 1}${CAST[n] ?? ""}`);
  try {
    const r = await pool.query(`select public.${name}(${ph.join(", ")}) as v`, vals);
    return r.rows[0].v;
  } catch (e: any) {
    throw { message: e.message, details: e.detail }; // same shape PostgREST gives the Edge Function
  }
}

const port = Number(process.env.PORT ?? 54480);
createServer(async (req, res) => {
  let raw = "";
  for await (const c of req) raw += c;
  const out = await handleWorkerControl(req.method ?? "GET", req.headers.authorization ?? null, raw, {
    authenticate: async (h) => (await pool.query("select * from public.worker_authenticate($1)", [h])).rows[0] ?? null,
    rpc,
    validate: (b) => (vReq(b) ? [] : (vReq.errors ?? []).map((e: any) => ({ path: e.instancePath || "/", message: e.message }))),
    sha256Hex: async (s) => createHash("sha256").update(s).digest("hex"),
    now: () => new Date().toISOString(),
    requestId: () => randomUUID(),
  });
  console.log(`${new Date().toISOString()} ${JSON.parse(raw || "{}").op ?? "?"} -> ${out.status}`);
  res.writeHead(out.status, { "content-type": "application/json", ...(out.headers ?? {}) });
  res.end(JSON.stringify(out.body));
}).listen(port, "127.0.0.1", () => console.log(`worker-control local on http://127.0.0.1:${port}/functions/v1/worker-control`));
