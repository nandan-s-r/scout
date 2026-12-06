import { createClient } from "@supabase/supabase-js";
import { useCallback, useEffect, useRef, useState } from "react";
import { authCallbackFragment } from "./auth-links";

const url = import.meta.env.VITE_SUPABASE_URL?.trim();
const publicKey = (
  import.meta.env.VITE_SUPABASE_PUBLISHABLE_KEY ||
  import.meta.env.VITE_SUPABASE_ANON_KEY
)?.trim();
export const configured = Boolean(url && publicKey);
const callbackFragment = authCallbackFragment(location.hash);
if (callbackFragment !== location.hash) {
  history.replaceState(null, "", location.pathname + location.search + callbackFragment);
}
// Supabase consumes the auth fragment while initializing. Retain only the flow type.
export const passwordLink = (() => {
  const fragment = new URLSearchParams(location.hash.slice(1));
  return fragment.has("access_token") && ["invite", "recovery"].includes(fragment.get("type") ?? "");
})();
export const db = createClient(
  url || "http://127.0.0.1:54321",
  publicKey || "unconfigured",
);
export const size = 20;
export interface Context {
  workspace: string;
  role: string;
  user: string;
}
export interface Company {
  id: string;
  display_name: string;
  primary_domain: string | null;
  updated_at: string;
}
export interface Claim {
  grounding_checked_by: "worker" | "server" | "analyst";
  job_id: string | null;
  id: string;
  field_path: string;
  value: unknown;
  subject_type: string;
  subject_id: string;
  source_role: string;
  status: string;
  event_date: string | null;
  review_reason: string | null;
}
export interface List {
  id: string;
  name: string;
  visibility: string;
  owner_id: string;
}
export interface Person {
  id: string;
  display_name: string;
}
export interface Job {
  companyName?: string;
  id: string;
  parent_job_id: string | null;
  kind: string;
  state: string;
  depth: string;
  owner_id: string | null;
  company_id: string | null;
  created_at: string;
  updated_at: string;
  cancel_requested: boolean;
  outcome_summary: string | null;
  error_code: string | null;
  missing_work: string[] | null;
  research_requests: { query: string; author_id: string; sector: string | null; subtheme: string | null } | null;
}
export interface Draft {
  id: string;
  recipient_person_id: string;
  goal: string;
  format: string;
  state: string;
  current_revision: number;
  created_at: string;
}
export interface Dimension {
  state: string;
  reasons: string[];
}
export interface Assessment {
  id: string;
  company_id: string;
  assessed_at: string;
  research_as_of: string;
  dimensions: Record<string, Dimension>;
}
export const companyFields = "id,display_name,primary_domain,updated_at";
export const claimFields =
  "id,job_id,grounding_checked_by,field_path,value,subject_type,subject_id,source_role,status,event_date,review_reason";
export const jobFields =
  "id,parent_job_id,kind,state,depth,owner_id,company_id,created_at,updated_at,cancel_requested,outcome_summary,error_code,missing_work,research_requests(query,author_id,sector,subtheme)";
export const human = (s: string) => s.replace(/[_\.]/g, " ");
export const when = (s: string | null | undefined) =>
  s
    ? new Intl.DateTimeFormat(undefined, {
        dateStyle: "medium",
        timeStyle: "short",
      }).format(new Date(s))
    : "—";
export function showValue(v: unknown): string {
  if (v == null) return "Unknown";
  if (typeof v === "object" && "kind" in v) {
    const c = v as Record<string, unknown>;
    if (c.kind === "text" && typeof c.text === "string") return c.text;
    if (c.kind === "money" && c.amount != null)
      return [c.currency, c.amount].filter(Boolean).join(" ");
  }
  if (typeof v === "object")
    return Array.isArray(v)
      ? v.map(showValue).join(", ")
      : Object.entries(v)
          .map(([k, x]) => human(k) + " · " + showValue(x))
          .join(" / ");
  return String(v);
}
export const message = (e: unknown) =>
  e instanceof Error ? e.message : "The request could not be completed.";
type Result = {
  data: unknown;
  error: { message: string } | null;
  count?: number | null;
};
export function table(ctx: Context, name: string, fields: string) {
  return db.from(name).select(fields).eq("workspace_id", ctx.workspace);
}
export async function rows<T>(q: PromiseLike<Result>): Promise<T[]> {
  const { data, error } = await q;
  if (error) throw new Error(error.message);
  return (data || []) as T[];
}
export async function jobRows(ctx: Context, query: PromiseLike<Result>): Promise<Job[]> {
  const jobs = await rows<Job>(query);
  const ids = [...new Set(jobs.flatMap(j => j.company_id ? [j.company_id] : []))];
  if (!ids.length) return jobs;
  const companies = await rows<Pick<Company, "id" | "display_name">>(
    table(ctx, "companies", "id,display_name").in("id", ids),
  );
  const names = new Map(companies.map(c => [c.id, c.display_name]));
  return jobs.map(j => ({ ...j, companyName: j.company_id ? names.get(j.company_id) : undefined }));
}
export async function count(ctx: Context, name: string, column = "id") {
  const r = await db
    .from(name)
    .select(column, { head: true, count: "exact" })
    .eq("workspace_id", ctx.workspace);
  if (r.error) throw new Error(r.error.message);
  return r.count ?? 0;
}
export function useLoad<T>(load: () => Promise<T>, deps: React.DependencyList) {
  const [version, bump] = useState(0);
  const [state, set] = useState<{ data?: T; error?: string }>({});
  const previousScope = useRef(deps);
  useEffect(() => {
    let current = true;
    const sameScope = deps.length === previousScope.current.length &&
      deps.every((value, index) => Object.is(value, previousScope.current[index]));
    previousScope.current = deps;
    set(previous => sameScope && previous.data !== undefined ? { data: previous.data } : {});
    load().then(
      (data) => {
        if (current) set({ data });
      },
      (e) => {
        if (current) set({ error: message(e) });
      },
    );
    return () => {
      current = false;
    };
  }, [...deps, version]);
  return { ...state, refresh: useCallback(() => bump((x) => x + 1), []) };
}
export class AnalystRequestError extends Error {
  constructor(message: string, readonly code?: string) {
    super(message);
  }
}
export async function invoke<T>(
  ctx: Context,
  name: string,
  body: Record<string, unknown>,
): Promise<T> {
  const { data, error } = await db.functions.invoke(name, {
    body,
    headers: { "x-workspace-id": ctx.workspace },
  });
  if (error) {
    let detail: string | undefined;
    let code: string | undefined;
    try {
      const json = await error.context?.json();
      detail = json?.error?.safe_message;
      code = json?.error?.code;
    } catch {
      /* no JSON response */
    }
    throw new AnalystRequestError(detail || error.message, code);
  }
  return data as T;
}
export function useAction() {
  const [busy, setBusy] = useState(false),
    [error, setError] = useState(""),
    [notice, setNotice] = useState("");
  const lock = useRef(false);
  async function run(fn: () => Promise<void>, ok = "") {
    if (lock.current) return;
    lock.current = true;
    setBusy(true);
    setError("");
    setNotice("");
    try {
      await fn();
      setNotice(ok);
    } catch (e) {
      setError(message(e));
    } finally {
      setBusy(false);
      lock.current = false;
    }
  }
  return { busy, error, notice, run };
}
// Keep the key across network retries. A changed request starts a new operation.
export function useRequestKey() {
  const ref = useRef({ body: "", key: "" });
  return (body: object) => {
    const value = JSON.stringify(body);
    if (ref.current.body !== value)
      ref.current = { body: value, key: crypto.randomUUID() };
    return ref.current.key;
  };
}
export const link = (page: string, id?: string) =>
  "#/" + page + (id ? "/" + encodeURIComponent(id) : "");
export function go(page: string, id?: string) {
  location.hash = link(page, id);
}
export function safeUrl(raw: string) {
  try {
    const uri = new URL(raw);
    if (["https:", "http:"].includes(uri.protocol)) return uri.href;
  } catch {
    /* unusable source */
  }
  return undefined;
}
