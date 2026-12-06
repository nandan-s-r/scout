export type SetupToken = { token: string; type: "invite" | "recovery" };
export function setupTokenFromLink(value: string): SetupToken | null {
  try {
    const url = new URL(value, "https://scout.invalid");
    const fragment = url.hash.replace(/^#\/?/, "");
    const params = new URLSearchParams(fragment.includes("?") ? fragment.slice(fragment.indexOf("?") + 1) : "");
    const token = params.get("token_hash");
    const type = params.get("type") ?? "invite";
    if ((fragment.startsWith("join?") || fragment.startsWith("set-password?")) && token && /^[A-Za-z0-9_-]{32,512}$/.test(token) && ["invite", "recovery"].includes(type)) return { token, type: type as SetupToken["type"] };
    return null;
  } catch { return null; }
}
