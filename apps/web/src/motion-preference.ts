import { useSyncExternalStore } from "react";

const media = matchMedia("(prefers-reduced-motion: reduce)");
let chosen = true;
try { chosen = localStorage.getItem("scout-motion-v1") !== "off"; } catch { /* In-memory fallback. */ }
const listeners = new Set<() => void>();
const snapshot = () => chosen && !media.matches;
function publish() {
  document.documentElement.dataset.motion = snapshot() ? "on" : "off";
  listeners.forEach(fn => fn());
}
const storageChanged = (e: StorageEvent) => { if (e.key === "scout-motion-v1") { chosen = e.newValue !== "off"; publish(); } };
media.addEventListener("change", publish);
window.addEventListener("storage", storageChanged);
if (import.meta.hot) import.meta.hot.dispose(() => {
  media.removeEventListener("change", publish);
  window.removeEventListener("storage", storageChanged);
});
publish();
export function setMotionEnabled(enabled: boolean) {
  chosen = enabled;
  try { localStorage.setItem("scout-motion-v1", enabled ? "on" : "off"); } catch { /* Optional preference only. */ }
  publish();
}
const subscribe = (fn: () => void) => { listeners.add(fn); return () => { listeners.delete(fn); }; };
export function useMotionEnabled() { return useSyncExternalStore(subscribe, snapshot, () => false); }
export function systemReducesMotion() { return media.matches; }
