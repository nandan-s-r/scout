// POST /functions/v1/worker-control — platform JWT verification is disabled
// (supabase/config.toml [functions.worker-control] verify_jwt = false). It authenticates the separate,
// revocable Scout worker token itself before any job/data action.
import { projectSecret } from "../_shared/project_secret.ts";
import { createClient } from "npm:@supabase/supabase-js@2.86.0";
import Ajv2020 from "npm:ajv@8.17.1/dist/2020.js";
import addFormats from "npm:ajv-formats@3.0.1";
import { handleWorkerControl } from "../_shared/worker.ts";

import common from "../../../packages/contracts/schemas/common.schema.json" with { type: "json" };
import job from "../../../packages/contracts/schemas/job.schema.json" with { type: "json" };
import snap from "../../../packages/contracts/schemas/source_snapshot.schema.json" with { type: "json" };
import claim from "../../../packages/contracts/schemas/claim.schema.json" with { type: "json" };
import qa from "../../../packages/contracts/schemas/qualification_assessment.schema.json" with { type: "json" };
import wc from "../../../packages/contracts/schemas/worker_control.schema.json" with { type: "json" };

const ajv = new (Ajv2020 as any)({ allErrors: true, strict: false });
(addFormats as any)(ajv);
for (const s of [common, job, snap, claim, qa, wc]) ajv.addSchema(s);
const validateRequest = ajv.getSchema("https://scout.247vc.internal/contracts/worker_control.schema.json#/$defs/request");

const db = createClient(Deno.env.get("SUPABASE_URL")!, projectSecret(name => Deno.env.get(name)), {
  auth: { persistSession: false, autoRefreshToken: false },
});

Deno.serve(async (req) => {
  const raw = await req.text();
  const res = await handleWorkerControl(req.method, req.headers.get("authorization"), raw, {
    authenticate: async (h) => {
      const { data, error } = await db.rpc("worker_authenticate", { p_token_hash: h });
      if (error) throw error;
      return data?.[0] ?? null;
    },
    rpc: async (name, args) => {
      const { data, error } = await db.rpc(name, args);
      if (error) throw error;
      return data;
    },
    validate: (body) => validateRequest!(body) ? [] :
      (validateRequest!.errors ?? []).map((e: any) => ({ path: e.instancePath || "/", message: e.message ?? "invalid" })),
    sha256Hex: async (s) => [...new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s)))]
      .map((b) => b.toString(16).padStart(2, "0")).join(""),
    now: () => new Date().toISOString(),
    requestId: () => crypto.randomUUID(),
  });
  return new Response(JSON.stringify(res.body), {
    status: res.status, headers: { "content-type": "application/json", ...(res.headers ?? {}) },
  });
});
