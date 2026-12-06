import { defineConfig, loadEnv } from "vite";

function browserKey(value: string): boolean {
  if (/^sb_publishable_[A-Za-z0-9_-]+$/.test(value)) return true;
  const parts = value.split(".");
  if (parts.length !== 3) return false;
  try {
    return JSON.parse(Buffer.from(parts[1], "base64url").toString("utf8")).role === "anon";
  } catch {
    return false;
  }
}

export default defineConfig(({ mode }) => {
  const env = loadEnv(mode, process.cwd(), "VITE_");
  for (const name of ["VITE_SUPABASE_PUBLISHABLE_KEY", "VITE_SUPABASE_ANON_KEY"]) {
    const key = env[name]?.trim();
    if (key && !browserKey(key)) throw new Error(`${name} requires a Supabase publishable or legacy anon key.`);
  }
  if (mode === "pilot") {
    const url = new URL(env.VITE_SUPABASE_URL || "about:blank");
    if (url.protocol !== "https:" || !url.hostname || url.username || url.password || url.search || url.hash) {
      throw new Error("Set VITE_SUPABASE_URL to the hosted project's HTTPS endpoint.");
    }
    if (!(env.VITE_SUPABASE_PUBLISHABLE_KEY?.trim() || env.VITE_SUPABASE_ANON_KEY?.trim())) {
      throw new Error("Set VITE_SUPABASE_PUBLISHABLE_KEY before building the hosted pilot.");
    }
  }
  return {};
});
