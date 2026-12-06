import { projectSecret } from "./project_secret.ts";
import { createClient } from "npm:@supabase/supabase-js@2.86.0";
import Ajv2020 from "npm:ajv@8.17.1/dist/2020.js";
import addFormats from "npm:ajv-formats@3.0.1";
import common from "../../../packages/contracts/schemas/common.schema.json" with {type: "json"};
import research from "../../../packages/contracts/schemas/research_request.schema.json" with {type: "json"};
import draft from "../../../packages/contracts/schemas/draft.schema.json" with {type: "json"};
import { analystSchemas } from "./analyst_schemas.ts";
import { handleAnalyst, type Endpoint } from "./analyst.ts";
import { ScoutError } from "./errors.ts";

export function serveAnalyst(endpoint: Endpoint) {
  const db = createClient(Deno.env.get("SUPABASE_URL")!, projectSecret(name => Deno.env.get(name)),
    {auth: {persistSession: false, autoRefreshToken: false}});
  const ajv = new (Ajv2020 as any)({strict: false});
  (addFormats as any)(ajv);
  ajv.addSchema(common);
  const schemas = {"research-submit": research, "draft-request": draft, ...analystSchemas};
  const validate = ajv.compile(schemas[endpoint]);
  Deno.serve(req => handleAnalyst(endpoint, req, {
    authenticate: async token => {
      const {data, error} = await db.auth.getUser(token);
      if (error && (error.status === undefined || error.status >= 500)) throw new ScoutError("unavailable", "Authentication service unavailable");
      return error || data.user?.is_anonymous ? null : data.user?.id ?? null;
    },
    validate: (_, payload) => validate(payload) ? [] : (validate.errors ?? []).slice(-4)
      .map((e: {instancePath: string; message?: string}) => ({path: e.instancePath || "/", message: e.message ?? "invalid"})),
    rpc: async (name,args) => {
      const {data, error} = await db.rpc(name,args);
      if (error) throw error;
      return data;
    },
  }));
}
