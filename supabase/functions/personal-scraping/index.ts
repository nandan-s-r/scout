import { createClient } from "npm:@supabase/supabase-js@2.86.0";
import { projectSecret } from "../_shared/project_secret.ts";
import { handlePersonalScraping } from "./handler.ts";
const db = createClient(Deno.env.get("SUPABASE_URL")!, projectSecret(k => Deno.env.get(k)), { auth: { persistSession: false, autoRefreshToken: false } });
Deno.serve(request => handlePersonalScraping(request, {
  user: async token => { const { data, error } = await db.auth.getUser(token); return error || data.user?.is_anonymous ? null : data.user?.id ?? null; },
  rpc: async args => { const { data, error } = await db.rpc("personal_scraping_control", args);
    if (error) throw new Error(error.message.startsWith("SCOUT:") ? error.message : "Personal scraping is temporarily unavailable."); return data; },
}));
