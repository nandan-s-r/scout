import { useState } from "react";
import { KeyRound, ArrowUpRight, Globe2 } from "lucide-react";
import { type Context, invoke, useAction, useLoad, useRequestKey, when, safeUrl, link } from "./data";
import { Badge, Empty, Feedback, Load, Panel } from "./ui";

type Provider = "firecrawl" | "tavily";
type Connection = { provider: Provider; daily_limit: number; used_today: number; updated_at: string };
type Capture = { id: string; provider: Provider; source_url: string; state: string; created_at: string; safe_error?: string;
  company_id?: string; result?: { text: string; truncated: boolean; retrieved_at: string; tool: string; credit_usage: string } };
type Status = { connections: Connection[]; requests: Capture[] };
const names = { firecrawl: "Firecrawl", tavily: "Tavily" };
export function PersonalScraping({ ctx, company }: { ctx: Context; company?: string }) {
  const [provider, setProvider] = useState<Provider>("firecrawl");
  const [url, setUrl] = useState("");
  const [generation, setGeneration] = useState(0);
  const [submitted, setSubmitted] = useState("");
  const action = useAction(), key = useRequestKey();
  const state = useLoad(() => invoke<Status>(ctx, "personal-scraping", { op: "status", ...(company ? { company_id: company } : {}) }), [ctx.workspace, ctx.user, company]);
  const connection = state.data?.connections.find(c => c.provider === provider);
  const signature = JSON.stringify({ provider, url: url.trim(), company, generation });
  return <Panel title="My scraping credits" aside={<KeyRound size={19} strokeWidth={1.5} aria-hidden="true" />}>
    <div className="personal-scraping padded">
      <p>Read a public page using your own Firecrawl or Tavily account. Your key and scrape history are private to you.</p>
      <Load state={state}>{({ connections, requests }) => <>
        <div className="personal-connections">{(["firecrawl", "tavily"] as const).map(p => {
          const c = connections.find(c => c.provider === p);
          return <button type="button" key={p} className={provider === p ? "provider-choice selected" : "provider-choice"}
            aria-pressed={provider === p} disabled={action.busy} onClick={() => setProvider(p)}>
            <strong>{names[p]}</strong><span>{c ? `${c.used_today} / ${c.daily_limit} requests today` : "Connect your account"}</span>
          </button>;
        })}</div>
        <p className="source-note"><a className="text-link" href={link("keys")}>Manage API keys <ArrowUpRight size={14} /></a> · Connect or replace your personal provider keys in the API keys section.</p>
        {ctx.role !== "viewer" ? <form className="stack" onSubmit={e => {
          e.preventDefault(); const body = { provider, url: url.trim(), ...(company ? { company_id: company } : {}) };
          void action.run(async () => {
            setSubmitted(signature);
            await invoke(ctx, "personal-scraping", { op: "scrape", ...body, idempotency_key: key({ ...body, generation }) }); state.refresh();
          });
        }}>
          <label>Public page URL<input type="url" required value={url} onChange={e => setUrl(e.target.value)} maxLength={2048} placeholder="https://company.com/technology" /></label>
          <p className="source-note">One page per request · charged to your {names[provider]} account · no fallback to firm credits. Limits count attempts, not provider credits; check billing in your provider dashboard. Daily limits reset at 00:00 UTC.</p>
          <div className="line"><button className="primary" disabled={action.busy || !connection || (connection.used_today >= connection.daily_limit && submitted !== signature) || !url.trim()}>
            <Globe2 size={15} aria-hidden="true" />{action.busy ? "Scraping with my credits…" : submitted === signature ? "Recover this request’s result" : `Scrape with my ${names[provider]} credits`}</button>
            {submitted === signature && <button type="button" className="subtle" disabled={action.busy} onClick={() => setGeneration(g => g + 1)}>Start a new billable request</button>}</div>
        </form> : <p className="muted">Analyst access is required to scrape pages.</p>}
        <Feedback {...action} />
        <div className="line"><h3>My recent captures</h3><button type="button" className="subtle" onClick={state.refresh}>Refresh captures</button></div>
        <p className="source-note">Public content only. Keep inPASS CAPTCHA searches manual. Captures require review before adding them as evidence.</p>
        {requests.length ? requests.map(r => <CaptureResult key={r.id} capture={r} ctx={ctx} />) : <Empty>No personal scrapes yet. Connect a provider and choose a page to start.</Empty>}
      </>}</Load>
    </div>
  </Panel>;
}
function CaptureResult({ capture: r, ctx }: { capture: Capture; ctx: Context }) {
  const action = useAction();
  return <details className="personal-capture">
    <summary><span>{r.source_url}</span><Badge value={r.state} /></summary>
    <p className="source-note">{names[r.provider]} · {when(r.created_at)} · your credits</p>
    {r.state === "running" && <p>Request sent. Refresh captures for its result. If it remains interrupted, check provider usage before creating another request.</p>}
    {r.safe_error && <p className="error">{r.safe_error}</p>}
    {r.result && <>
      <p className="review-disclaimer">Unreviewed public source capture{r.result.truncated ? " · limited to 16,000 characters" : ""}</p>
      <div className="personal-source-text">{r.result.text}</div>
      <p className="source-note">Retrieved {when(r.result.retrieved_at)} · {r.result.credit_usage}</p>
      {safeUrl(r.source_url) && <a className="text-link" href={safeUrl(r.source_url)!} target="_blank" rel="noopener noreferrer">Open original page <ArrowUpRight size={14} /></a>}
      {r.company_id && ctx.role !== "viewer" && <button className="subtle" disabled={action.busy} onClick={() => void action.run(async () => {
        const prefix = `Unreviewed ${names[r.provider]} public source capture\n${r.source_url}\nRetrieved ${r.result!.retrieved_at}\n\n`;
        await invoke(ctx, "analyst-mutate", { op: "add_note", company_id: r.company_id, visibility: "private", body: prefix + r.result!.text.slice(0, 5000 - prefix.length) });
      }, "Capture excerpt saved to your private company notes.")}>Save excerpt to private notes</button>}
      <Feedback {...action} />
    </>}
  </details>;
}
