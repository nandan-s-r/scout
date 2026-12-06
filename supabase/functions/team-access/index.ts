import { createClient } from "npm:@supabase/supabase-js@2.86.0";
import { projectSecret } from "../_shared/project_secret.ts";
import { handleTeamAccess } from "./handler.ts";
const db = createClient(Deno.env.get("SUPABASE_URL")!, projectSecret(k => Deno.env.get(k)), { auth: { persistSession: false, autoRefreshToken: false } });
Deno.serve(request => handleTeamAccess(request, {
  user: async token => { const { data, error } = await db.auth.getUser(token); return error || data.user?.is_anonymous ? null : data.user?.id ?? null; },
  rpc: async args => { const { data, error } = await db.rpc("team_access_control", args);
    if (error) throw Error(error.message.startsWith("SCOUT:") ? error.message : "Team access is temporarily unavailable."); return data; },
  invite: async email => {
    // generateLink sends no email. The administrator shares the setup link directly with the named colleague.
    const { data, error } = await db.auth.admin.generateLink({ type: "invite", email });
    if (error || !data.user?.id || !data.properties?.hashed_token) throw Error();
    return { user_id: data.user.id, token_hash: data.properties.hashed_token };
  },
}));
