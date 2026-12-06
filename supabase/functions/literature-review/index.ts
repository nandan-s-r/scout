import { createClient } from "npm:@supabase/supabase-js@2.86.0";
import { projectSecret } from "../_shared/project_secret.ts";
import { handleLiterature } from "./handler.ts";

const db = createClient(Deno.env.get("SUPABASE_URL")!, projectSecret(k => Deno.env.get(k)),
  { auth: { persistSession: false, autoRefreshToken: false } });
Deno.serve(request => handleLiterature(request, {
  user: async token => { const { data, error } = await db.auth.getUser(token); return error || data.user?.is_anonymous ? null : data.user?.id ?? null; },
  worker: async token => {
    if (!/^[A-Za-z0-9_\-.]{32,512}$/.test(token)) return null;
    const digest = [...new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(token)))].map(x => x.toString(16).padStart(2, "0")).join("");
    const { data, error } = await db.rpc("worker_authenticate", { p_token_hash: digest });
    if (error) throw new Error("Worker authentication is temporarily unavailable.");
    return data?.[0] ?? null;
  },
  rpc: async args => { const { data, error } = await db.rpc("literature_control", args);
    if (error) throw new Error(error.message.startsWith("SCOUT:") ? error.message : "Research integration is temporarily unavailable."); return data; },
}));
