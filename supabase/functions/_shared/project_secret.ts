// Hosted projects expose the named secret keys as JSON. Older runtimes provide the legacy service JWT.
export function projectSecret(get: (name: string) => string | undefined): string {
  const keys = get("SUPABASE_SECRET_KEYS");
  if (keys) {
    try {
      const key = JSON.parse(keys)?.default;
      if (typeof key === "string" && key.trim()) return key;
    } catch {
      // Avoid parser errors that may include characters from the secret.
      throw new Error("Invalid SUPABASE_SECRET_KEYS configuration");
    }
  }
  const legacy = get("SUPABASE_SERVICE_ROLE_KEY");
  if (legacy) return legacy;
  throw new Error("Configure the project's default secret key for Edge Functions");
}
