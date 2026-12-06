import { ExportCompanies } from "./exports";
import { CreateCompany } from "./evidence-intake";
import { PersonalScraping } from "./personal-scraping";
import { MetricNumber, SignalVisual } from "./motion";
import { ActionButton, RevealText } from "./animated-ui";
import { useEffect, useState } from "react";
import {
  ArrowRight,
  ArrowUpRight,
  ChevronRight,
  Compass,
  Globe2,
  Database,
  Layers3,
  ListChecks,
  LockKeyhole,
  Search,
  RefreshCw,
  Radio,
  Target,
} from "lucide-react";
import {
  type Context,
  type Company,
  type Assessment,
  type Job,
  companyFields,
  jobFields,
  jobRows,
  db,
  count,
  go,
  human,
  invoke,
  link,
  rows,
  safeUrl,
  size,
  table,
  useAction,
  useLoad,
  useRequestKey,
  when,
} from "./data";
import {
  Badge,
  Empty,
  Feedback,
  Header,
  Load,
  Pager,
  Panel,
  ResultTable,
} from "./ui";

const stages = ["pre-seed", "seed", "pre-Series A"];
const webSearchAvailable = import.meta.env.VITE_SCOUT_WEB_SEARCH_AVAILABLE === "true";
export function Desk({ ctx }: { ctx: Context }) {
  const [mode, setMode] = useState("live"),
    [selected, setSelected] = useState<string[]>(stages),
    [query, setQuery] = useState(""),
    [publicKeywords, setPublicKeywords] = useState("");
  const a = useAction(),
    key = useRequestKey();
  const stats = useLoad(
    () =>
      Promise.all([
        count(ctx, "companies"),
        count(ctx, "research_jobs"),
        count(ctx, "source_snapshots"),
      ]),
    [ctx.workspace],
  );
  const recent = useLoad(
    () =>
      jobRows(ctx,
        table(ctx, "research_jobs", jobFields)
          .order("created_at", { ascending: false })
          .limit(5),
      ),
    [ctx.workspace],
  );
  const refreshRecent = recent.refresh;
  const refreshStats = stats.refresh;
  useEffect(() => {
    const refresh = () => {
      if (document.visibilityState !== "visible") return;
      refreshRecent();
      refreshStats();
    };
    const timer = window.setInterval(refresh, 10_000);
    document.addEventListener("visibilitychange", refresh);
    return () => {
      window.clearInterval(timer);
      document.removeEventListener("visibilitychange", refresh);
    };
  }, [refreshRecent, refreshStats]);
  return (
    <>
      <section className="desk-hero" aria-labelledby="desk-title">
        <div className="hero-copy">
          <div className="hero-kicker"><span /> THE RESEARCH DESK</div>
          <h1 id="desk-title"><RevealText text="Find the companies." /><RevealText text="Follow the evidence." className="hero-accent" /></h1>
          <p>Discover early-stage Indian companies. Follow the evidence from first source to investment decision.</p>
          <div className="hero-actions"><ActionButton className="primary" onClick={() => document.getElementById("research-query")?.focus()}>Start discovery <ArrowUpRight size={16} aria-hidden="true" /></ActionButton>
            <a href={link("companies")}>Explore companies <ArrowRight size={15} aria-hidden="true" /></a></div>
        </div>
        <SignalVisual />
      </section>
      <div className="metrics desk-metrics">
        <Load state={stats}>
          {(values) =>
            values.map((v, i) => {
              const Icon = [Layers3, ListChecks, Database][i];
              return (
                <div className="metric" key={i}>
                  <span className="metric-icon">
                    <Icon size={21} strokeWidth={1.5} aria-hidden="true" />
                  </span>
                  <div>
                    <small>
                      {
                        [
                          "Companies tracked",
                          "Research jobs",
                          "Source snapshots",
                        ][i]
                      }
                    </small>
                    <MetricNumber value={v} />
                  </div>
                </div>
              );
            })
          }
        </Load>
      </div>
      <div className="desk-grid">
        <section className="panel composer">
          <div className="panel-header">
            <div><div className="section-index">START SOMETHING WORTH RESEARCHING</div><h2>What’s on your radar?</h2><p>A company, a technology, or a question.</p></div>
            <Compass size={22} strokeWidth={1.4} aria-hidden="true" />
          </div>
          <div className="segments" data-mode={mode}>
            {[
              ["live", "Live discovery", Radio],
              ["stored", "Stored search", Database],
            ].map(([id, t, Icon]) => {
              const Symbol = Icon as typeof Radio;
              return (
                <button
                  key={String(id)}
                  className={mode === id ? "selected" : ""}
                  onClick={() => setMode(String(id))}
                  aria-pressed={mode === id}
                >
                  <Symbol size={15} aria-hidden="true" />
                  {String(t)}
                </button>
              );
            })}
          </div>
          <form
            className="form-pad"
            onSubmit={(e) => {
              e.preventDefault();
              if (mode === "stored") {
                location.hash =
                  link("companies") + "?q=" + encodeURIComponent(query.trim());
                return;
              }
              const f = new FormData(e.currentTarget);
              const publicKeywords = String(f.get("publicKeywords") || "").trim();
              const body = {
                ...(publicKeywords ? { public_search_query: publicKeywords } : {}),
                schema_version: "1.0",
                request_type: "live_discovery",
                query: query.trim(),
                depth: String(f.get("depth")),
                sector: String(f.get("sector") || "").trim() || null,
                subtheme: String(f.get("subtheme") || "").trim() || null,
                stages: selected,
                target_results: Number(f.get("target")),
              };
              void a.run(async () => {
                const res = await invoke<{ job_id: string }>(
                  ctx,
                  "research-submit",
                  { ...body, idempotency_key: key(body) },
                );
                go("job", res.job_id);
              });
            }}
          >
            <label>
              {mode === "live" ? "Research query" : "Company name or technology"}
              <textarea
                id="research-query"
                name="query"
                autoComplete="off"
                value={query}
                onChange={(e) => setQuery(e.target.value)}
                required
                minLength={mode === "live" ? 2 : 1}
                maxLength={300}
                rows={2}
                placeholder={
                  mode === "live"
                    ? "e.g. Seed-stage photonics companies in India"
                    : "e.g. Company name or photonics"
                }
              />
            </label>
            {mode === "live" && (
              <>
                <div className="public-search-controls">
                <label>
                  Public search keywords <span className="optional">optional</span>
                  <input name="publicKeywords" minLength={2} maxLength={150}
                    value={publicKeywords} onChange={e => setPublicKeywords(e.target.value)}
                    autoComplete="off" placeholder="e.g. inference optimization, India, seed…" />
                </label>
                {webSearchAvailable && <button type="button" className="copy-query" disabled={query.trim().length < 2}
                  aria-label="Use research query for web search"
                  onClick={() => setPublicKeywords(query.trim().slice(0, 150))}>
                  Use research query
                </button>}
                </div>
                <p className="source-note"><Globe2 size={14} aria-hidden="true" />
                  {webSearchAvailable
                    ? "Web search available. Only public keywords are shared with your search provider."
                    : <>Discovery uses the enabled sources in <a href={link("operations")}>Operations</a>.</>}
                </p>
                <details className="research-options" onInvalidCapture={e => { e.currentTarget.open = true; }}><summary>Refine your research <span>Sector, depth & company stages</span><ChevronRight size={15} aria-hidden="true" /></summary>
                <div className="research-options-body"><div className="fields">
                  <label>
                    Sector <span className="optional">optional</span>
                    <input
                      name="sector"
                      maxLength={100}
                      placeholder="e.g. Photonics"
                    />
                  </label>
                  <label>
                    Subtheme <span className="optional">optional</span>
                    <input name="subtheme" maxLength={150} placeholder="e.g. Optical interconnects" />
                  </label>
                </div>
                <div className="fields">
                  <label>
                    Research depth
                    <select name="depth">
                      <option value="quick_screen">Quick screen</option>
                      <option value="researched_profile">
                        Researched profile
                      </option>
                      <option value="deep_diligence" disabled>Deep diligence · unavailable in this release</option>
                    </select>
                  </label>
                  <label>
                    Companies to screen{" "}
                    <input
                      type="number"
                      name="target"
                      min="1"
                      max="50"
                      defaultValue="25"
                      required
                    />
                  </label>
                </div>
                <fieldset>
                  <legend>Company stages</legend>
                  <div className="pills">
                    {stages.map((s) => (
                      <label key={s}>
                        <input
                          type="checkbox"
                          checked={selected.includes(s)}
                          onChange={(e) =>
                            setSelected(
                              e.target.checked
                                ? [...selected, s]
                                : selected.filter((x) => x !== s),
                            )
                          }
                        />
                        {s}
                      </label>
                    ))}
                  </div>
                  {!selected.length && <small>Select at least one stage to run discovery.</small>}
                </fieldset>
                </div></details>
              </>
            )}
            <Feedback error={a.error} />
            <div className="form-actions">
              <span className="form-safety"><LockKeyhole size={13} aria-hidden="true" /> Private research workspace</span>
              {mode === "live" && ctx.role === "viewer" ? (
                <small>Analyst access is required to run discovery.</small>
              ) : (
                <ActionButton
                  className="primary"
                  disabled={
                    a.busy ||
                    !query.trim() ||
                    (mode === "live" && !selected.length)
                  }
                >
                  {a.busy
                    ? "Submitting…"
                    : mode === "live"
                      ? "Run discovery"
                      : "Search companies"}
                  <ArrowRight size={15} />
                </ActionButton>
              )}
            </div>
          </form>
        </section>
        <aside className="mandate">
          <div className="mandate-body">
            <div className="eyebrow">
              The 247VC mandate
            </div>
            <h2>An India-first lens.</h2>
            <p className="mandate-intro">A focused mandate for the companies worth a closer look.</p>
            <dl>
              <dt>Geography</dt>
              <dd>India</dd>
              <dt>Company age</dt>
              <dd>Up to 10 years</dd>
              <dt>Stage</dt>
              <dd>Pre-seed to pre-Series A</dd>
            </dl>
            <a href={link("operations")}>
              Workspace operations <ArrowUpRight size={14} />
            </a>
          </div>
          <div className="mandate-footer"><Target size={20} strokeWidth={1.5} aria-hidden="true" /><p><strong>Evidence before conviction.</strong><span>Search leads start a conversation. Dated sources support a decision.</span></p></div>
        </aside>
      </div>
      <Panel
        title="Recent research"
        className="recent-research"
        aside={
          <a className="text-link" href={link("queue")}>
            View research queue <ArrowRight size={14} aria-hidden="true" />
          </a>
        }
      >
        <p className="table-note"><span className="dot" /> Updates automatically · queued work starts at the next worker check-in</p>
        <Load state={recent}>{(jobs) => <JobTable jobs={jobs} />}</Load>
      </Panel>
      <details className="scraping-drawer"><summary><span><Globe2 size={19} aria-hidden="true" /><span><strong>Bring your own research credits</strong><small>Scrape a public page with your connected Firecrawl or Tavily account.</small></span></span><span className="drawer-action">Scrape a page <ArrowUpRight size={15} aria-hidden="true" /></span></summary>
        <PersonalScraping key={ctx.workspace + ctx.user} ctx={ctx} />
      </details>
    </>
  );
}
export function JobTable({ jobs }: { jobs: Job[] }) {
  return jobs.length ? (
    <ResultTable head={["Research request", "Depth", "State", "Created"]}>
      {jobs.map((j) => (
        <tr key={j.id}>
          <td>
            <a href={link("job", j.id)}>
              {j.companyName || j.research_requests?.query || human(j.kind)}
            </a>
            <small>
              {human(j.kind)}
              {j.parent_job_id ? " · discovery follow-up" : ""}
            </small>
          </td>
          <td>{human(j.depth)}</td>
          <td>
            <Badge value={j.state} />
          </td>
          <td>{when(j.created_at)}</td>
        </tr>
      ))}
    </ResultTable>
  ) : (
    <Empty>No research jobs match this view.</Empty>
  );
}
export function Queue({ ctx }: { ctx: Context }) {
  const [state, set] = useState(""),
    [page, setPage] = useState(0);
  const jobs = useLoad(() => {
    let q = table(ctx, "research_jobs", jobFields);
    if (state) q = q.eq("state", state);
    return jobRows(ctx,
      q
        .order("created_at", { ascending: false })
        .order("id")
        .range(page * size, (page + 1) * size),
    );
  }, [ctx.workspace, state, page]);
  const availability = useLoad(async () => {
    const [workers, sources] = await Promise.all([
      rows<{ presence: string; last_heartbeat_at: string | null }>(
        table(ctx, "worker_presence", "presence,last_heartbeat_at").eq("status", "active")
          .order("last_heartbeat_at", { ascending: false, nullsFirst: false }).limit(1),
      ),
      rows<{ last_success_at: string }>(
        table(ctx, "sources", "last_success_at").not("last_success_at", "is", null)
          .order("last_success_at", { ascending: false }).limit(1),
      ),
    ]);
    return { worker: workers[0], collection: sources[0]?.last_success_at };
  }, [ctx.workspace]);
  const refreshJobs = jobs.refresh;
  const refreshAvailability = availability.refresh;
  useEffect(() => {
    const timer = window.setInterval(() => { refreshJobs(); refreshAvailability(); }, 30_000);
    return () => window.clearInterval(timer);
  }, [refreshJobs, refreshAvailability]);
  return (
    <>
      <Header
        section="Research operations"
        title="Research queue"
        sub="Track progress, checkpoints and outcomes for workspace research."
      >
        <button onClick={() => { refreshJobs(); refreshAvailability(); }}>
          <RefreshCw size={15} /> Refresh
        </button>
      </Header>
      <Panel title="Worker availability">
        <Load state={availability}>{({ worker, collection }) => (
          <div className="padded">
            <p>{worker?.presence === "Recent heartbeat" ? "A worker checked in within the last six minutes."
              : worker?.presence === "Heartbeat overdue" ? "Worker heartbeat overdue. Queued work waits for the next check-in."
              : "Waiting for a worker to connect. New requests stay queued."}</p>
            <dl className="details">
              <dt>Last worker heartbeat</dt><dd>{worker?.last_heartbeat_at ? when(worker.last_heartbeat_at) : "None recorded"}</dd>
              <dt>Last successful source collection</dt><dd>{collection ? when(collection) : "None recorded"}</dd>
            </dl>
          </div>
        )}</Load>
      </Panel>
      <Panel
        title="Research jobs"
        aside={
          <select
            aria-label="Filter by job state"
            value={state}
            onChange={(e) => {
              set(e.target.value);
              setPage(0);
            }}
          >
            <option value="">All states</option>
            {[
              "queued",
              "leased",
              "running",
              "waiting_quota",
              "waiting_review",
              "completed",
              "partial",
              "failed",
              "cancelled",
            ].map((s) => (
              <option key={s} value={s}>
                {human(s)}
              </option>
            ))}
          </select>
        }
      >
        <Load state={jobs}>
          {(j) => (
            <>
              <JobTable jobs={j.slice(0, size)} />
              <Pager page={page} set={setPage} more={j.length > size} />
            </>
          )}
        </Load>
      </Panel>
    </>
  );
}
interface SavedPlan {
  topic: string;
  phrases: string[];
  source_targets: { source_id: string }[];
  evidence_questions: string[];
  page_limit: number;
  search_limit: number;
}

export function JobDetails({ ctx, id }: { ctx: Context; id: string }) {
  const [p, setP] = useState(0);
  const job = useLoad(async () => {
    const [js, steps, children, childCounts, leads, plans] = await Promise.all([
      jobRows(ctx, table(ctx, "research_jobs", jobFields).eq("id", id).limit(1)),
      rows<{ step_key: string; status: string; updated_at: string }>(
        table(ctx, "job_steps", "step_key,status,updated_at")
          .eq("job_id", id)
          .order("updated_at", { ascending: false })
          .limit(100),
      ),
      jobRows(ctx,
        table(ctx, "research_jobs", jobFields)
          .eq("parent_job_id", id)
          .order("created_at")
          .order("id")
          .range(p * size, (p + 1) * size),
      ),
      rows<{total: number; finished: number; candidates: number; qualified: number}>(
        table(ctx, "research_child_progress", "total,finished,candidates,qualified").eq("parent_job_id", id).limit(1),
      ),
      rows<{ id: string; canonical_url: string; excerpt: string | null }>(
        table(ctx, "source_snapshots", "id,canonical_url,excerpt")
          .eq("job_id", id).eq("source_family", "search_result").order("id").limit(5),
      ),
      rows<{plan: SavedPlan}>(
        table(ctx, "discovery_plans", "plan").eq("job_id", id).limit(1),
      ),
    ]);
    return { j: js[0], plan: plans[0]?.plan, leads, steps, children, childCounts: childCounts[0] ?? {total:0,finished:0,candidates:0,qualified:0} };
  }, [ctx.workspace, id, p]);
  const a = useAction();
  const childrenActive =
    job.data && job.data.childCounts.finished < job.data.childCounts.total;
  const live =
    job.data?.j &&
    (!["completed", "failed", "partial", "cancelled"].includes(
      job.data.j.state,
    ) ||
      childrenActive);
  useEffect(() => {
    if (!live) return;
    const timer = setInterval(job.refresh, 12000);
    return () => clearInterval(timer);
  }, [live, job.refresh]);
  return (
    <>
      <a className="backlink" href={link("queue")}>
        ← Research queue
      </a>
      <Load state={job}>
        {({ j, steps, children, childCounts, leads, plan }) =>
          !j ? (
            <Empty>Job unavailable in this workspace.</Empty>
          ) : (
            <>
              <Header
                section={human(j.kind)}
                title={j.companyName || j.research_requests?.query || "Research job"}
                sub={j.id}
              >
                <Badge value={j.state} />
              </Header>
              <Panel
                title="Job status"
                aside={
                  <button onClick={job.refresh}>
                    <RefreshCw size={14} /> Refresh
                  </button>
                }
              >
                <div className="padded">
                  <dl className="details">
                    {j.parent_job_id && (
                      <>
                        <dt>Discovery job</dt>
                        <dd>
                          <a href={link("job", j.parent_job_id)}>
                            Open parent request
                          </a>
                        </dd>
                      </>
                    )}
                    {childCounts.total > 0 && (
                      <>
                        <dt>Company research</dt>
                        <dd>
                          {childCounts.finished} of {childCounts.total} finished · {childCounts.candidates} distinct companies · {childCounts.qualified} reviewed qualified
                        </dd>
                      </>
                    )}
                    {j.research_requests?.sector && <><dt>Sector</dt><dd>{j.research_requests.sector}</dd></>}
                    {j.research_requests?.subtheme && <><dt>Subtheme</dt><dd>{j.research_requests.subtheme}</dd></>}
                    <dt>Research depth</dt>
                    <dd>{human(j.depth)}</dd>
                    <dt>Updated</dt>
                    <dd>{when(j.updated_at)}</dd>
                    <dt>Outcome</dt>
                    <dd>{j.outcome_summary || "Awaiting a worker outcome."}</dd>
                    {j.error_code && (
                      <>
                        <dt>Error</dt>
                        <dd>{human(j.error_code)}</dd>
                      </>
                    )}
                    {j.missing_work?.length ? (
                      <>
                        <dt>Evidence gaps</dt>
                        <dd>{j.missing_work.join(" · ")}</dd>
                      </>
                    ) : null}
                  </dl>
                  {j.company_id && (
                    <a href={link("company", j.company_id)}>
                      Open company profile <ChevronRight size={13} />
                    </a>
                  )}
                  {live &&
                    (ctx.role === "admin" ||
                      (ctx.role === "analyst" &&
                        j.research_requests?.author_id === ctx.user)) && (
                      <button
                        disabled={a.busy || j.cancel_requested}
                        onClick={() =>
                          a.run(async () => {
                            await invoke(ctx, "research-cancel", {
                              job_id: id,
                            });
                            job.refresh();
                          })
                        }
                      >
                        {j.cancel_requested
                          ? "Cancellation requested"
                          : childrenActive
                            ? "Cancel remaining research"
                            : "Cancel job"}
                      </button>
                    )}
                  <Feedback error={a.error} />
                </div>
              </Panel>
              {plan && (
                <Panel title="Research plan">
                  <dl className="details padded">
                    <dt>Research topic</dt><dd>{plan.topic || (j.kind === "company_research" ? "General company research" : "General discovery")}</dd>
                    {plan.phrases.length > 0 && <><dt>Matching terms</dt><dd>{plan.phrases.join(" · ")}</dd></>}
                    <dt>Planned sources</dt>
                    <dd>{plan.source_targets.length ? plan.source_targets.map(t => human(t.source_id)).join(" · ") : "No eligible source targets"}</dd>
                    <dt>Budget at planning</dt><dd>{plan.page_limit} pages · {plan.search_limit} searches</dd>
                    {plan.evidence_questions.length > 0 && <>
                      <dt>Evidence questions</dt>
                      <dd><ul>{plan.evidence_questions.map((question, i) => <li key={i}>{question}</li>)}</ul></dd>
                    </>}
                  </dl>
                </Panel>
              )}
              {leads.length > 0 && (
                <Panel title="Search leads for review">
                  <p className="table-note">Starting points for your research. Verify the original source before qualifying a company.</p>
                  <ul className="search-leads">{leads.map((lead) => {
                    const url = safeUrl(lead.canonical_url);
                    return <li key={lead.id}>{url
                      ? <a href={url} target="_blank" rel="noreferrer"><span className="lead-icon"><Globe2 size={19} aria-hidden="true" /></span><span><strong>{lead.excerpt || url}</strong><small>{new URL(url).hostname.replace(/^www\./, "")}</small></span><ArrowUpRight size={17} aria-hidden="true" /></a>
                      : lead.excerpt || "Unavailable URL"}</li>;
                  })}</ul>
                </Panel>
              )}
              <Panel title="Checkpoints">
                {steps.length ? (
                  <ResultTable head={["Step", "Status", "Updated"]}>
                    {steps.map((s) => (
                      <tr key={s.step_key}>
                        <td>{human(s.step_key)}</td>
                        <td>
                            <Badge value={s.status === "running" && ["completed", "partial", "failed", "cancelled"].includes(j.state)
                              ? "not_completed" : s.status} />
                        </td>
                        <td>{when(s.updated_at)}</td>
                      </tr>
                    ))}
                  </ResultTable>
                ) : (
                  <Empty>No checkpoints recorded yet.</Empty>
                )}
              </Panel>
              {j.kind === "discovery" && (
                <Panel title="Company research">
                  <JobTable jobs={children.slice(0, size)} />
                  <Pager page={p} set={setP} more={children.length > size} />
                </Panel>
              )}
            </>
          )
        }
      </Load>
    </>
  );
}
const screeningBuckets = ["Discovered", "Unresolved identity", "Possible fit", "Mandate dimensions pass", "Outside mandate", "Reviewed qualified"];
interface CompanyResult extends Company {
  match_field?: string | null;
  match_value?: string | null;
  source_url?: string | null;
  assessment_id: string | null;
  assessed_at: string;
  research_as_of: string;
  dimensions: Assessment["dimensions"];
  bucket: string;
}
export function Companies({ ctx }: { ctx: Context }) {
  const params = new URLSearchParams(location.hash.split("?")[1]);
  const [input, setInput] = useState(params.get("q") || "");
  const [q, setQ] = useState(input);
  const [bucket, setBucket] = useState(screeningBuckets.find(b => b === params.get("bucket")) || "");
  const [page, setPage] = useState(0);
  function filters(term: string, group: string) {
    setPage(0);
    setQ(term);
    setBucket(group);
    const params = new URLSearchParams();
    if (term) params.set("q", term);
    if (group) params.set("bucket", group);
    history.replaceState(null, "", link("companies") + (params.size ? "?" + params.toString() : ""));
  }
  const [comparison, setComparison] = useState<
    { company: Company; assessment?: Assessment }[]
  >([]);
  const qualified = useLoad(async () => {
    const result = await db.from("company_screening_results").select("id", { count: "exact", head: true })
      .eq("workspace_id", ctx.workspace).eq("bucket", "Reviewed qualified");
    if (result.error) throw new Error(result.error.message);
    return result.count ?? 0;
  }, [ctx.workspace, ctx.user]);
  const state = useLoad(async () => {
    const fields = companyFields + ",assessment_id,assessed_at,research_as_of,dimensions,bucket";
    let query = q
      ? db.rpc("search_stored_companies", { p_workspace_id: ctx.workspace, p_term: q })
          .select(fields + ",match_field,match_value,source_url")
      : table(ctx, "company_screening_results", fields);
    if (bucket) query = query.eq("bucket", bucket);
    const companies = await rows<CompanyResult>(
      query.order("display_name").order("id").range(page * size, (page + 1) * size),
    );
    return {companies, scores: companies.map(c => c.assessment_id ?
      {id:c.assessment_id, company_id:c.id, assessed_at:c.assessed_at, research_as_of:c.research_as_of, dimensions:c.dimensions} : undefined)};
  }, [ctx.workspace, q, bucket, page]);
  return (
    <>
      <Header
        section="Research library"
        title="Companies"
        sub="Browse stored records and inspect the evidence behind each assessment."
      />
      <CreateCompany ctx={ctx}/>
      <Panel
        title="Company directory"
        aside={
          <form
            className="searchline"
            onSubmit={(e) => {
              e.preventDefault();
              filters(input.trim(), bucket);
            }}
          >
            <select aria-label="Screening status" value={bucket} onChange={e=>filters(input.trim(),e.target.value)}>
              <option value="">All statuses</option>
              {screeningBuckets.map(group=><option key={group}>{group}</option>)}
            </select>
            <input
              aria-label="Company name or technology"
              maxLength={300}
              value={input}
              onChange={(e) => setInput(e.target.value)}
              placeholder="Name, sector or technology"
            />
            <button aria-label="Search companies">
              <Search size={16} />
            </button>
          </form>
        }
      >
        {qualified.data !== undefined && <p className="padded">{qualified.data} reviewed qualified in this workspace.</p>}
        {qualified.error && <p className="padded" role="status">Reviewed-qualified total unavailable.</p>}
        <Load state={state}>
          {({ companies, scores }) => <>
            {companies.length ? (
              <>
                <ResultTable
                  head={[
                    "Compare",
                    "Company",
                    "Screening status",
                    "Assessment date",
                    "Last updated",
                  ]}
                >
                  {companies.slice(0, size).map((c, i) => (
                    <tr key={c.id}>
                      <td>
                        <input
                          type="checkbox"
                          aria-label={"Compare " + c.display_name}
                          checked={comparison.some(
                            (x) => x.company.id === c.id,
                          )}
                          disabled={
                            comparison.length >= 3 &&
                            !comparison.some((x) => x.company.id === c.id)
                          }
                          onChange={(e) =>
                            setComparison(
                              e.target.checked
                                ? [
                                    ...comparison,
                                    { company: c, assessment: scores[i] },
                                  ]
                                : comparison.filter(
                                    (x) => x.company.id !== c.id,
                                  ),
                            )
                          }
                        />
                      </td>
                      <td>
                        <a href={link("company", c.id)}>{c.display_name}</a>
                        <small>
                          {c.primary_domain || "Domain unconfirmed"}
                        </small>
                        {c.match_field && c.match_value && (
                          <details>
                            <summary>Matched {human(c.match_field)}</summary>
                            <p>{c.match_value}</p>
                            {c.source_url && safeUrl(c.source_url) && (
                              <a href={safeUrl(c.source_url)!} target="_blank" rel="noreferrer">View source</a>
                            )}
                          </details>
                        )}
                      </td>
                      <td>
                        <Badge value={c.bucket} />
                      </td>
                      <td>{scores[i]?.research_as_of || "—"}</td>
                      <td>{when(c.updated_at)}</td>
                    </tr>
                  ))}
                </ResultTable>
                <Pager
                  page={page}
                  set={setPage}
                  more={companies.length > size}
                />
                <ExportCompanies ctx={ctx} companyIds={companies.slice(0,size).map(c=>c.id)} />
              </>
            ) : (
              <>
                <Empty>
                  {bucket ? "No companies match these filters." : q ? "No stored company names or cited technology fields match this search." : "No companies have been collected in this workspace."}
                </Empty>
                <Pager page={page} set={setPage} more={false} />
              </>
            )}
          </>}
        </Load>
      </Panel>
      {comparison.length > 0 && (
        <Panel
          title="Company comparison"
          aside={
            <button onClick={() => setComparison([])}>Clear selection</button>
          }
        >
          <ResultTable
            head={[
              "Dimension",
              ...comparison.map((x) => x.company.display_name),
            ]}
          >
            {[
              "company_identity",
              "india_base",
              "incorporation_age",
              "current_stage",
              "subtheme_relevance",
              "product_startup",
            ].map((k) => (
              <tr key={k}>
                <td>{human(k)}</td>
                {comparison.map((x) => (
                  <td key={x.company.id}>
                    <Badge
                      value={x.assessment?.dimensions[k]?.state || "unknown"}
                    />
                    <small>
                      {x.assessment?.dimensions[k]?.reasons.join(" · ") ||
                        "No recorded assessment"}
                    </small>
                  </td>
                ))}
              </tr>
            ))}
          </ResultTable>
        </Panel>
      )}
    </>
  );
}
