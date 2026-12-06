import { ArrowUpRight, BrainCircuit, Flame, KeyRound, Search, ShieldCheck, Zap } from "lucide-react";
import { invoke, link, useAction, useLoad, when, type Context } from "./data";
import { Feedback, Load, Panel } from "./ui";

const providers = [
  { id: "gemini", name: "Google Gemini", icon: BrainCircuit, description: "Read the literature. Question the claims.", purpose: "Powers PaperQA answers under a company’s Technical proof tab.", url: "https://aistudio.google.com/apikey", placeholder: "Your Gemini API key", unit: "reviews", destination: "companies", action: "Explore companies" },
  { id: "groq", name: "Groq", icon: Zap, description: "Fast extraction, grounded in the source.", purpose: "Extracts candidate quotes from approved public sources during researched-profile jobs. Every quote still needs review.", url: "https://console.groq.com/keys", placeholder: "gsk_…", unit: "research jobs", destination: "companies", action: "Research a company" },
  { id: "firecrawl", name: "Firecrawl", icon: Flame, description: "Turn a public page into readable evidence.", purpose: "Scrapes individual pages with your own Firecrawl account in My scraping credits.", url: "https://www.firecrawl.dev/app/api-keys", placeholder: "fc-…", unit: "scrapes", destination: "desk", action: "Scrape a page" },
  { id: "tavily", name: "Tavily", icon: Search, description: "Follow your next research lead.", purpose: "Uses your account for web searches in your discovery jobs and for personal page extraction.", url: "https://app.tavily.com/", placeholder: "tvly-…", unit: "requests", destination: "desk", action: "Start discovery" },
] as const;
type Provider = typeof providers[number];
type Connection = { provider: string; daily_limit: number; used_today: number; updated_at: string };

export function ApiKeys({ ctx }: { ctx: Context }) {
  const state = useLoad(() => invoke<{ connections: Connection[] }>(ctx, "personal-scraping", { op: "status" }), [ctx.workspace, ctx.user]);
  return <section className="api-keys-page">
    <header className="keys-intro"><span className="eyebrow"><KeyRound size={14} aria-hidden="true" /> YOUR CONNECTIONS</span>
      <h1>Your tools.<br /><span>Your research credits.</span></h1>
      <p>Connect the accounts you use. Scout takes care of the research.</p>
    </header>
    <div className="keys-privacy"><ShieldCheck size={20} aria-hidden="true" /><p><strong>Private to your account.</strong> Keys are encrypted, never displayed again, and used for the requests you start. Provider usage is billed to your account.</p></div>
    <Load state={state}>{({ connections }) => <>
      <div className="line keys-heading"><h2>API keys</h2><button className="subtle" onClick={state.refresh}>Refresh connections</button></div>
      <div className="provider-grid">{providers.map(provider => <ProviderCard key={ctx.workspace + ctx.user + provider.id} ctx={ctx} provider={provider} connection={connections.find(c => c.provider === provider.id)} refresh={state.refresh} />)}</div>
    </>}</Load>
    <p className="source-note keys-footnote">Saving a key does not validate its quota or permissions. Scout checks access when you run a request. Disconnecting stops future use; a request already running may finish. Daily limits count attempts and reset at 00:00 UTC.</p>
    <p className="source-note keys-footnote">Without a personal key, configured workspace providers remain available for research jobs. A failing saved key never switches to shared credits. Groq limits count jobs; a job may make several extraction calls. PaperQA also has a workspace limit of 10 reviews per day.</p>
  </section>;
}

function ProviderCard({ ctx, provider: p, connection, refresh }: { ctx: Context; provider: Provider; connection?: Connection; refresh: () => void }) {
  const action = useAction(), Icon = p.icon;
  return <Panel title={p.name} aside={<Icon size={21} strokeWidth={1.5} aria-hidden="true" />}>
    <div className="provider-card padded">
      <span className={connection ? "connection-state saved" : "connection-state"}><span />{connection ? "Key saved" : "Not connected"}</span>
      <h3>{p.description}</h3><p>{p.purpose}</p>
      <a className="text-link" href={p.url} target="_blank" rel="noopener noreferrer">Get a {p.name} API key <ArrowUpRight size={14} aria-hidden="true" /></a>
      {connection && <p className="source-note">{connection.used_today} / {connection.daily_limit} {p.unit} today · updated {when(connection.updated_at)}</p>}
      {ctx.role !== "viewer" ? <form className="stack" onSubmit={event => {
        event.preventDefault(); const form = event.currentTarget, data = new FormData(form);
        const apiKey = String(data.get("api_key") || "").trim();
        (form.elements.namedItem("api_key") as HTMLInputElement).value = "";
        void action.run(async () => { await invoke(ctx, "personal-scraping", { op: "connect", provider: p.id, api_key: apiKey, daily_limit: Number(data.get("daily_limit")) }); form.reset(); refresh(); }, `${p.name} key saved for your requests.`);
      }}>
        <label>{connection ? `Replace ${p.name} key` : `${p.name} API key`}<input name="api_key" type="password" required autoComplete="new-password" spellCheck={false} maxLength={255} placeholder={p.placeholder} disabled={action.busy} /></label>
        <label>Daily {p.unit} limit<input name="daily_limit" type="number" required min={1} max={p.id === "gemini" ? 10 : 100} defaultValue={connection?.daily_limit ?? (p.id === "gemini" ? 5 : 20)} disabled={action.busy} /></label>
        <label className="personal-consent"><input name="consent" type="checkbox" required disabled={action.busy} /> Use this account’s credits for my {p.name} requests.</label>
        <div className="line"><button className="primary" disabled={action.busy}>{action.busy ? "Updating…" : connection ? "Replace key" : "Save key"}</button>
          {connection && <button type="button" className="subtle" disabled={action.busy} onClick={() => void action.run(async () => { await invoke(ctx, "personal-scraping", { op: "disconnect", provider: p.id }); refresh(); }, `${p.name} disconnected.`)}>Disconnect</button>}</div>
      </form> : <p className="muted">Analyst access is required to connect provider accounts.</p>}
      <Feedback {...action} />
      {connection && <a className="text-link provider-next" href={link(p.destination)}>{p.action} <ArrowUpRight size={14} aria-hidden="true" /></a>}
    </div>
  </Panel>;
}
