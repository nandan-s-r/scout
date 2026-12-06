import { useEffect, useState } from "react";
import { ArrowUpRight, BookOpen, Fingerprint, RefreshCw } from "lucide-react";
import { human, invoke, link, safeUrl, useAction, useLoad, useRequestKey, when, type Context } from "./data";
import { Badge, Empty, Feedback, Load, Panel } from "./ui";

const inpass = "https://iprsearch.ipindia.gov.in/PublicSearch/PublicationSearch";
interface Patent { id: string; application_number: string; title: string; applicants: string; patent_status: string;
  source_url: string; excerpt: string; observed_on: string; }
interface Citation { label: string; title: string; url: string; quote: string; retrieved_at: string; truncated: boolean; kind?: string; }
interface Review { id: string; company_id: string; question: string; state: string; model: string | null; created_at: string; safe_error: string | null;
  result: { answer: string; citations: Citation[]; warnings: string[]; has_successful_answer: boolean; sources_read: number } | null; }
interface ResearchStatus { integration: { ready: boolean; model?: string; last_seen_at?: string }; reviews: Review[]; patents: Patent[]; }

function ModelState({ state, setupLink = true }: { state: ResearchStatus["integration"]; setupLink?: boolean }) {
  return <p className="source-note"><BookOpen size={15} aria-hidden="true" /><span>
    {state.ready ? <>PaperQA ready · {state.model} · worker checked in {when(state.last_seen_at)}</> :
      <>PaperQA setup pending. {setupLink ? <a href={link("keys")}>Connect your Gemini API key</a> : <a href={link("keys")}>Manage your API keys</a>}</>}
  </span></p>;
}
export function LiteratureIntegration({ ctx }: { ctx: Context }) {
  const status = useLoad(() => invoke<ResearchStatus>(ctx, "literature-review", { op: "status" }), [ctx.workspace]);
  return <Panel title="Patent and literature integrations" aside={<button className="subtle" onClick={status.refresh}><RefreshCw size={14} /> Refresh</button>}>
    <Load state={status}>{value => <div className="padded small-form">
      <ModelState state={value.integration} setupLink={false} />
      <p className="muted">inPASS records and PaperQA reviews are available under each company’s Technical proof tab.</p>
      <p><a className="text-link" href={link("keys")}>Connect your personal Gemini key <ArrowUpRight size={14} /></a></p>
      {ctx.role === "admin" && <details><summary>Configure Gemini on the worker computer</summary>
        <p>Open <strong>Configure PaperQA.cmd</strong> in the Scout folder. Enter your Gemini API key in the masked prompt. Setup verifies the model and restarts the worker.</p>
        <p>The key is encrypted for your Windows account. PaperQA uses your Gemini project’s quota and billing, with up to 10 reviews a day, six sources per review and five retrieved evidence passages. No model key is sent to this browser.</p>
      </details>}
      <a className="text-link" href={inpass} target="_blank" rel="noopener noreferrer">Open official inPASS patent search <ArrowUpRight size={14} /></a>
    </div>}</Load>
  </Panel>;
}
function PatentCapture({ ctx, company, saved }: { ctx: Context; company: string; saved: () => void }) {
  const action = useAction(), key = useRequestKey();
  return <details className="panel"><summary className="padded"><Fingerprint size={16} aria-hidden="true" /> Capture an inPASS patent record</summary>
    <div className="padded"><p className="muted">Search the legal name, applicant, inventor or application number. Complete the official site’s CAPTCHA, then record the source exactly as shown.</p>
      <a className="text-link" href={inpass} target="_blank" rel="noopener noreferrer">Search inPASS <ArrowUpRight size={14} /></a></div>
    <form className="form-pad" onSubmit={e => { e.preventDefault(); const form = e.currentTarget; const f = new FormData(form);
      const body = { op: "patent_capture", company_id: company, ...Object.fromEntries(f.entries()) };
      void action.run(async () => { await invoke(ctx, "literature-review", { ...body, idempotency_key: key(body) }); form.reset(); saved(); }, "Patent source captured. It remains an analyst-entered record."); }}>
      <div className="fields"><label>Application number<input name="application_number" required minLength={3} maxLength={80} /></label>
        <label>Status as recorded<select name="patent_status"><option value="unknown">Unknown</option><option value="published_application">Published application</option>
          <option value="granted">Granted</option><option value="refused">Refused</option><option value="withdrawn">Withdrawn</option><option value="expired">Expired</option></select></label></div>
      <label>Invention title<input name="title" required minLength={3} maxLength={500} /></label>
      <label>Applicants as listed<input name="applicants" required minLength={2} maxLength={1500} /></label>
      <div className="fields"><label>Official source URL<input name="source_url" required type="url" maxLength={2048} defaultValue={inpass} /></label>
        <label>Observed on<input name="observed_on" required type="date" defaultValue={new Date().toLocaleDateString("en-CA", { timeZone: "Asia/Kolkata" })} /></label></div>
      <label>Verbatim source excerpt<textarea name="excerpt" required minLength={40} maxLength={8000} rows={5} placeholder="Copy relevant bibliographic details or claims. Keep the original wording." /></label>
      <small>An application is distinct from a grant. An applicant name alone does not establish ownership or operating rights.</small>
      <Feedback {...action} /><button className="primary" disabled={action.busy}>Save patent record</button>
    </form>
  </details>;
}
function ReviewResult({ review, ctx, refresh }: { review: Review; ctx: Context; refresh: () => void }) {
  const action = useAction();
  return <article className="literature-result padded">
    <div className="line"><h3>{review.question}</h3><Badge value={review.state} /></div>
    <p className="source-note">{when(review.created_at)}{review.model && <> · {review.model}</>}</p>
    {review.state === "queued" && <p className="muted">Waiting for the next available worker check-in.</p>}
    {review.state === "running" && <p className="muted">Reading sources and evaluating evidence. This can take several minutes.</p>}
    {review.safe_error && <p className="error">{review.safe_error}</p>}
    {review.result && <>
      <p className="review-disclaimer">Generated literature analysis · requires analyst review</p>
      {!review.result.has_successful_answer && <p className="error">PaperQA did not produce a supported answer. Review the source excerpts and gaps.</p>}
      <div className="draft-text">{review.result.answer}</div>
      {!!review.result.warnings.length && <ul className="source-warnings">{review.result.warnings.map((w, i) => <li key={i}>{w}</li>)}</ul>}
      <h3 className="citation-heading">Source passages</h3>
      {review.result.citations.length ? review.result.citations.map((citation, i) => <details className="review-citation" key={i}>
        <summary>{citation.label} · {citation.title}</summary>
        {citation.kind === "captured_patent" && <p className="muted">Analyst-captured patent record. Metadata preceding the verbatim excerpt was entered in Scout.</p>}
        <blockquote>{citation.quote}</blockquote>
        {safeUrl(citation.url) && <a className="text-link" href={safeUrl(citation.url)!} target="_blank" rel="noopener noreferrer">Open original document <ArrowUpRight size={14} /></a>}
        <small> {citation.kind === "captured_patent" ? "Analyzed" : "Retrieved"} {when(citation.retrieved_at)}{citation.truncated && " · partial document coverage"}</small>
      </details>) : <p className="muted">No supporting passages were returned. Treat this answer as unsupported.</p>}
      {ctx.role !== "viewer" && <button type="button" className="subtle" disabled={action.busy} onClick={() => void action.run(async () => {
        const sources = [...new Set(review.result!.citations.map(c => c.url))].join("\n");
        const footer = "\n\nSources:\n" + sources;
        const prefix = "Unreviewed PaperQA literature analysis\nQuestion: " + review.question + "\n\n";
        if (prefix.length + footer.length > 4500) throw new Error("Source links exceed the note limit. Save a shorter note manually.");
        await invoke(ctx, "analyst-mutate", { op: "add_note", company_id: review.company_id,
          visibility: "private", body: prefix + review.result!.answer.slice(0, 5000 - prefix.length - footer.length) + footer });
      }, "Saved to your private company notes.")}>Save analysis to private notes</button>}
    </>}
    {review.state === "queued" && ctx.role !== "viewer" && <button className="subtle" disabled={action.busy} onClick={() => void action.run(async () => {
      await invoke(ctx, "literature-review", { op: "cancel", review_id: review.id }); refresh();
    })}>Cancel queued review</button>}
    <Feedback {...action} />
  </article>;
}
export function LiteratureResearch({ ctx, company }: { ctx: Context; company: string }) {
  const data = useLoad(() => invoke<ResearchStatus>(ctx, "literature-review", { op: "status", company_id: company }), [ctx.workspace, company]);
  const [patents, setPatents] = useState<string[]>([]), action = useAction(), key = useRequestKey();
  const refresh = data.refresh;
  useEffect(() => { const timer = window.setInterval(() => { if (document.visibilityState === "visible") refresh(); }, 15000);
    return () => window.clearInterval(timer); }, [refresh]);
  return <>
    {ctx.role !== "viewer" && <PatentCapture ctx={ctx} company={company} saved={refresh} />}
    <Load state={data}>{value => <>
      <Panel title="Patent source records"><div className="padded"><p className="source-note">Analyst-captured inPASS observations. Status is recorded as of the observation date; ownership needs separate evidence.</p></div>
        {value.patents.length ? value.patents.map(p => <details className="padded patent-record" key={p.id}><summary><strong>{p.title}</strong> · {p.application_number}</summary>
          <dl className="details"><dt>Applicants</dt><dd>{p.applicants}</dd><dt>Recorded status</dt><dd>{human(p.patent_status)}</dd><dt>Observed on</dt><dd>{p.observed_on}</dd></dl>
          <blockquote>{p.excerpt}</blockquote><a className="text-link" href={safeUrl(p.source_url) || inpass} target="_blank" rel="noopener noreferrer">Official source <ArrowUpRight size={14} /></a>
        </details>) : <Empty>No patent source records captured for this company.</Empty>}
      </Panel>
      <Panel title="PaperQA literature evaluation"><div className="padded"><ModelState state={value.integration} /></div>
        {ctx.role !== "viewer" && <form className="form-pad" onSubmit={e => { e.preventDefault(); const f = new FormData(e.currentTarget);
          const urls = String(f.get("urls") || "").split(/\r?\n/).map(s => s.trim()).filter(Boolean);
          const documents = [...new Set(urls)].map(url => ({ url } as { url: string; patent_id?: string }));
          for (const id of patents) { const p = value.patents.find(p => p.id === id); if (p) documents.push({ url: p.source_url, patent_id: p.id }); }
          const body = { op: "enqueue", company_id: company, question: String(f.get("question")).trim(), documents };
          void action.run(async () => { if (!documents.length || documents.length > 6) throw new Error("Choose one to six paper links or captured patent records.");
            await invoke(ctx, "literature-review", { ...body, idempotency_key: key(body) }); refresh(); }, "Review requested. Its progress and cited result appear below."); }}>
          <label>Technical evaluation question<textarea name="question" required minLength={8} maxLength={2000} rows={3} placeholder="What independent evidence supports the claimed performance, and which experiments would resolve the gaps?" /></label>
          <label>Paper or public PDF URLs <span className="optional">one per line</span><textarea name="urls" maxLength={13000} rows={4} placeholder="https://arxiv.org/pdf/…" /></label>
          {!!value.patents.length && <fieldset><legend>Include captured patent excerpts</legend><div className="small-form">{value.patents.map(p => <label className="checkline" key={p.id}>
            <input type="checkbox" checked={patents.includes(p.id)} onChange={e => setPatents(previous => e.target.checked ? [...previous, p.id] : previous.filter(id => id !== p.id))} />{p.application_number} · {p.title}
          </label>)}</div></fieldset>}
          <small>Up to six sources. Accessible PDF text only, up to 3 MiB, 12 pages or 24,000 characters per document. Your question and source passages are sent to Gemini. Review findings before using them in an investment decision.</small>
          <Feedback {...action} /><button className="primary" disabled={action.busy || !value.integration.ready}><BookOpen size={15} aria-hidden="true" /> Run PaperQA review</button>
        </form>}
      </Panel>
      <Panel title="Literature review history" aside={<button className="subtle" onClick={refresh}><RefreshCw size={14} /> Refresh</button>}>
        {value.reviews.length ? value.reviews.map(review => <ReviewResult key={review.id} review={review} ctx={ctx} refresh={refresh} />) : <Empty>No PaperQA evaluations for this company yet.</Empty>}
      </Panel>
    </>}</Load>
  </>;
}
