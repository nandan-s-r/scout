import { createClient } from "npm:@supabase/supabase-js@2.86.0";
import { projectSecret } from "../_shared/project_secret.ts";
import { handleCredentials } from "./handler.ts";
const db = createClient(Deno.env.get("SUPABASE_URL")!, projectSecret(k => Deno.env.get(k)), { auth: { persistSession: false, autoRefreshToken: false } });
Deno.serve(request => handleCredentials(request, {
  worker: async token => {
    const hash = [...new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(token)))].map(x => x.toString(16).padStart(2, "0")).join("");
    const { data, error } = await db.rpc("worker_authenticate", { p_token_hash: hash });
    if (error) throw Error(); return data?.[0] ?? null;
  },
  rpc: async args => { const { data, error } = await db.rpc("worker_provider_credential", args); if (error) throw Error(); return data; },
}));
