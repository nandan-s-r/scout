export type SetupToken = { token: string; type: "invite" | "recovery" };
// Previously issued links can contain a route followed by GoTrue's auth fragment.
// Put that fragment where the SDK expects it before it initializes.
export function authCallbackFragment(hash: string): string {
  const legacy = /^#\/(?:desk|set-password|join)#(access_token=[^#]+)$/.exec(hash);
  return legacy ? `#${legacy[1]}` : hash;
}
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
