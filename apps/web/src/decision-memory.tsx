import { useState } from "react";
import {
  human,
  invoke,
  rows,
  table,
  useAction,
  useLoad,
  when,
  type Context,
} from "./data";
import { Badge, Empty, Feedback, Load, Pager, Panel } from "./ui";
import { EvidenceSelection } from "./evidence-selection";

interface Revision {
  decision_id: string;
  company_id?: string;
  origin_name?: string;
  owner_user_id: string;
  author_user_id: string;
  revision: number;
  label: string;
  rationale: string;
  visibility: string;
  research_as_of: string;
  reason_tags: string[];
  evidence_claim_ids: string[];
  revisit_on: string | null;
  revisit_trigger: string | null;
  created_at: string;
  considered_job_id: string | null;
  profile_as_of: string;
}
const fields =
  "decision_id,author_user_id,revision,label,rationale,visibility,research_as_of,reason_tags,evidence_claim_ids,revisit_on,revisit_trigger,created_at,considered_job_id,profile_as_of";
type Props = { ctx: Context; company: string };
function DecisionForm({
  ctx,
  company,
  decision,
  refresh,
}: { decision?: Revision; refresh: () => void } & Props) {
  const [label, setLabel] = useState(
    decision?.label === "archived" ? "watch" : decision?.label || "watch",
  );
  const [ids, setIds] = useState<string[]>(decision?.evidence_claim_ids || []);
  const [newId] = useState(() => crypto.randomUUID());
  const a = useAction();
  return (
    <form
      className="small-form padded"
      onSubmit={(e) => {
        e.preventDefault();
        const f = new FormData(e.currentTarget);
        void a.run(async () => {
          await invoke(ctx, "analyst-mutate", {
            ...(decision
              ? {
                  op: "decision_revise",
                  decision_id: decision.decision_id,
                  expected_version: decision.revision,
                }
              : {
                  op: "decision_create",
                  company_id: company,
                  decision_id: newId,
                  visibility: f.get("visibility"),
                }),
            label,
            rationale: f.get("rationale"),
            research_as_of: f.get("asof"),
            reason_tags: [
              ...new Set(
                String(f.get("tags"))
                  .split(",")
                  .map((x) => x.trim())
                  .filter(Boolean),
              ),
            ],
            evidence_claim_ids: ids,
            ...(label === "revisit" && f.get("revisit")
              ? { revisit_on: f.get("revisit") }
              : {}),
            ...(label === "revisit" && f.get("trigger")
              ? { revisit_trigger: f.get("trigger") }
              : {}),
            ...(decision?.considered_job_id
              ? { considered_job_id: decision.considered_job_id }
              : {}),
          });
          refresh();
        });
      }}
    >
      <label>
        Decision label
        <select value={label} onChange={(e) => setLabel(e.target.value)}>
          {["pursue", "watch", "pass", "revisit"].map((v) => (
            <option key={v}>{v}</option>
          ))}
        </select>
      </label>
      <label>
        Decision rationale
        <textarea
          name="rationale"
          defaultValue={decision?.rationale}
          maxLength={3000}
          required
        />
      </label>
      <label>
        Research as of
        <input
          type="date"
          name="asof"
          defaultValue={
            decision?.research_as_of || new Date().toLocaleDateString("en-CA")
          }
          required
        />
      </label>
      <label>
        Reason tags
        <input
          name="tags"
          placeholder="Separate tags with commas"
          defaultValue={decision?.reason_tags.join(", ")}
        />
      </label>
      {label === "revisit" && (
        <>
          <label>
            Revisit date
            <input
              type="date"
              name="revisit"
              defaultValue={decision?.revisit_on || ""}
            />
          </label>
          <label>
            Revisit trigger
            <input
              name="trigger"
              maxLength={500}
              defaultValue={decision?.revisit_trigger || ""}
              placeholder="Required if no date is set"
            />
          </label>
        </>
      )}
      {!decision && (
        <label>
          Decision visibility
          <select name="visibility" defaultValue="private">
            <option value="private">Only me</option>
            <option value="team">Workspace team</option>
          </select>
        </label>
      )}
      <EvidenceSelection
        ctx={ctx}
        company={company}
        ids={ids}
        onChange={setIds}
        label="Decision evidence"
      />
      <Feedback {...a} />
      <button className="primary" disabled={a.busy}>
        {decision ? "Save decision revision" : "Record decision"}
      </button>
    </form>
  );
}
function RevisionRecord({ item, ctx, company }: { item: Revision } & Props) {
  return (
    <article className="padded">
      <Badge value={item.label} />{" "}
      <small>
        Revision {item.revision} · {human(item.visibility)} ·{" "}
        {when(item.created_at)} ·{" "}
        {item.author_user_id === ctx.user ? "You" : item.author_user_id}
      </small>
      <p>{item.rationale}</p>
      <p>
        <small>
          Research as of {item.research_as_of} · Profile considered{" "}
          {when(item.profile_as_of)}
          {item.reason_tags.length ? " · " + item.reason_tags.join(", ") : ""}
        </small>
      </p>
      {(item.revisit_on || item.revisit_trigger) && (
        <p>
          Revisit {item.revisit_on} {item.revisit_trigger}
        </p>
      )}
      {!!item.evidence_claim_ids.length && (
        <EvidenceSelection
          ctx={ctx}
          company={company}
          ids={item.evidence_claim_ids}
          label="Cited claims"
        />
      )}
    </article>
  );
}
function History({ decision, ctx, company }: { decision: Revision } & Props) {
  const [p, set] = useState(0);
  const revisions = useLoad(
    () =>
      rows<Revision>(
        table(ctx, "investment_decision_revisions", fields)
          .eq("decision_id", decision.decision_id)
          .lt("revision", decision.revision)
          .order("revision", { ascending: false })
          .range(p * 8, p * 8 + 8),
      ),
    [ctx.workspace, decision.decision_id, decision.revision, p],
  );
  return (
    <Load state={revisions}>
      {(items) => (
        <>
          {items.slice(0, 8).map((i) => (
            <RevisionRecord
              key={i.revision}
              item={i}
              company={company}
              ctx={ctx}
            />
          ))}
          <Pager page={p} set={set} more={items.length > 8} />
        </>
      )}
    </Load>
  );
}
function DecisionCard({
  decision: d,
  ctx,
  company,
  refresh,
}: { decision: Revision; refresh: () => void } & Props) {
  const [edit, setEdit] = useState(false),
    [history, setHistory] = useState(false),
    [archive, setArchive] = useState(false),
    [reason, setReason] = useState("");
  const a = useAction();
  function change(op: string, fields: Record<string, unknown>) {
    void a.run(async () => {
      await invoke(ctx, "analyst-mutate", {
        op,
        decision_id: d.decision_id,
        expected_version: d.revision,
        ...fields,
      });
      refresh();
    });
  }
  return (
    <article className="padded">
      <RevisionRecord item={d} ctx={ctx} company={company} />
      {d.revision > 1 && (
        <button onClick={() => setHistory(!history)}>
          {history ? "Hide" : "Show"} earlier revisions
        </button>
      )}
      {history && <History decision={d} ctx={ctx} company={company} />}
      {d.owner_user_id === ctx.user && ctx.role !== "viewer" && (
        <>
          <div className="actions">
            <button onClick={() => setEdit(!edit)}>
              {edit ? "Close edit" : "Revise decision"}
            </button>
            <button
              disabled={a.busy}
              onClick={() =>
                change("decision_set_visibility", {
                  visibility: d.visibility === "private" ? "team" : "private",
                })
              }
            >
              {d.visibility === "private"
                ? "Share decision history with team"
                : "Make history private"}
            </button>
            {d.label !== "archived" && (
              <button onClick={() => setArchive(!archive)}>
                Archive decision
              </button>
            )}
          </div>
          {edit && (
            <DecisionForm
              ctx={ctx}
              company={company}
              decision={d}
              refresh={refresh}
            />
          )}
          {archive && (
            <form
              className="small-form padded"
              onSubmit={(e) => {
                e.preventDefault();
                change("decision_archive", { rationale: reason });
              }}
            >
              <label>
                Archive reason
                <input
                  required
                  maxLength={3000}
                  value={reason}
                  onChange={(e) => setReason(e.target.value)}
                />
              </label>
              <button disabled={a.busy}>Confirm archive</button>
            </form>
          )}
          <Feedback {...a} />
        </>
      )}
    </article>
  );
}
const noDecisionFilters = { label: "", tag: "", author: "", since: "", until: "" };
type DecisionFilters = typeof noDecisionFilters;

function FilterDecisions({ ctx, company, apply }: Props & { apply: (value: DecisionFilters) => void }) {
  const [expanded, setExpanded] = useState(false);
  const [since, setSince] = useState("");
  const authors = useLoad(
    () => expanded
      ? rows<{ author_user_id: string }>(table(ctx, "company_decision_authors", "author_user_id")
          .eq("profile_id", company).order("author_user_id"))
      : Promise.resolve([]),
    [ctx.workspace, company, expanded],
  );
  return (
    <details className="padded" onToggle={e => setExpanded(e.currentTarget.open)}>
      <summary>Filter decisions</summary>
      <form className="small-form" onSubmit={e => {
        e.preventDefault();
        const data = new FormData(e.currentTarget);
        apply({
          label: String(data.get("label") || ""), author: String(data.get("author") || ""),
          tag: String(data.get("tag") || "").trim(), since, until: String(data.get("until") || ""),
        });
      }} onReset={() => { setSince(""); apply(noDecisionFilters); }}>
        <label>Decision status
          <select name="label">
            <option value="">All decisions</option>
            {["pursue", "watch", "pass", "revisit", "archived"].map(value => <option key={value}>{value}</option>)}
          </select>
        </label>
        <label>Decision author
          <select name="author">
            <option value="">All visible authors</option>
            {authors.data?.map(a => <option key={a.author_user_id} value={a.author_user_id}>
              {a.author_user_id === ctx.user ? "You" : a.author_user_id}
            </option>)}
          </select>
        </label>
        {authors.error && <Feedback error={authors.error} />}
        <label>Exact reason tag<input name="tag" maxLength={100} /></label>
        <label>Research as of, from<input type="date" name="since" value={since}
          onChange={e => setSince(e.target.value)} /></label>
        <label>Research as of, through<input type="date" name="until" min={since || undefined} /></label>
        <div className="actions">
          <button type="submit">Apply filters</button>
          <button type="reset">Clear filters</button>
        </div>
      </form>
    </details>
  );
}

export function DecisionMemory({
  ctx,
  company,
  beforeResearch,
}: {
  beforeResearch?: {
    continueResearch: () => void;
    useSaved: () => void;
    busy: boolean;
  };
} & Props) {
  const [page, setPage] = useState(0),
    [open, setOpen] = useState(false);
  const [filters, setFilters] = useState(noDecisionFilters);
  const activeFilters = beforeResearch ? noDecisionFilters : filters;
  const [preflightPage, setPreflightPage] = useState(0);
  const resultPage = beforeResearch ? preflightPage : page;
  const data = useLoad(async () => {
    let query = table(ctx, "related_company_decisions", fields + ",owner_user_id,company_id,origin_name")
      .eq("profile_id", company);
    if (activeFilters.label) query = query.eq("label", activeFilters.label);
    if (activeFilters.author) query = query.eq("author_user_id", activeFilters.author);
    if (activeFilters.since) query = query.gte("research_as_of", activeFilters.since);
    if (activeFilters.until) query = query.lte("research_as_of", activeFilters.until);
    if (activeFilters.tag) {
      // A quoted PostgreSQL array element preserves braces, backslashes and quotes in analyst-entered tags.
      const literal = activeFilters.tag.replace(/["\\]/g, "\\$&");
      query = query.contains("reason_tags", `{"${literal}"}`);
    }
    return rows<Revision>(query.order("created_at", { ascending: false }).order("decision_id")
      .range(resultPage * 8, resultPage * 8 + 8));
  }, [ctx.workspace, company, resultPage, activeFilters]);
  function refresh() {
    setOpen(false);
    data.refresh();
  }
  return (
    <Panel
      title={
        beforeResearch ? "Prior investment decisions" : "Investment decisions"
      }
      aside={
        !beforeResearch &&
        ctx.role !== "viewer" && (
          <button onClick={() => setOpen(!open)}>
            {open ? "Close" : "New decision"}
          </button>
        )
      }
    >
      {!beforeResearch && <FilterDecisions ctx={ctx} company={company} apply={value => {
        setPage(0);
        setFilters(value);
      }} />}
      {!beforeResearch && open && <DecisionForm ctx={ctx} company={company} refresh={refresh} />}
      <Load state={data}>
        {(items) => (
          <>
            {!items.length && (
              <Empty>{Object.values(activeFilters).some(Boolean)
                ? "No visible decisions match these filters."
                : "No recorded decisions visible to you."}</Empty>
            )}
            {items.slice(0, 8).map((d) => (
              <div key={d.decision_id + ":" + d.revision}>
                {d.company_id !== company && (
                  <p className="padded">
                    Recorded on{" "}
                    <a href={"#/company/" + d.company_id}>{d.origin_name}</a>
                  </p>
                )}
                <DecisionCard
                  ctx={ctx}
                  company={d.company_id || company}
                  decision={d}
                  refresh={refresh}
                />
              </div>
            ))}
            <Pager page={resultPage} set={beforeResearch ? setPreflightPage : setPage} more={items.length > 8} />
            {beforeResearch && (
              <div className="actions padded">
                <button onClick={beforeResearch.useSaved}>
                  Use saved evidence
                </button>
                <button
                  className="primary"
                  disabled={beforeResearch.busy}
                  onClick={beforeResearch.continueResearch}
                >
                  Queue fresh research
                </button>
              </div>
            )}
          </>
        )}
      </Load>
    </Panel>
  );
}
