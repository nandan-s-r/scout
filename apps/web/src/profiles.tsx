import { CompanyWorkbench } from "./company-workbench";
import { ProfessionalEvidence } from "./professional";
import { CompanyIdentity, IdentityPointer, RelatedEvidence } from "./company-identity";
import { FundingTimeline } from "./funding";
import { ExportProfile } from "./exports";
import { CompanyEvidenceIntake } from "./evidence-intake";
import { DecisionMemory } from "./decision-memory";
import { TechnicalEvidence } from "./technical-evidence";
import { LiteratureResearch } from "./literature";
import { PersonalScraping } from "./personal-scraping";
import { useState } from "react";
import { ConfirmFounder, ReviewQualification, Tasks } from "./review";
import { ArrowUpRight, ExternalLink } from "lucide-react";
import {
  type Context,
  type Claim,
  type Company,
  type List,
  type Person,
  type Assessment,
  claimFields,
  companyFields,
  go,
  human,
  invoke,
  link,
  rows,
  safeUrl,
  showValue,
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

interface Support {
  id: string;
  quote: string;
  source_snapshots: {
    canonical_url: string;
    final_url: string;
    retrieved_at: string;
    published_at: string | null;
    content_hash: string;
    source_family: string;
  } | null;
}
function Evidence({
  ctx,
  claim,
  refresh,
}: {
  ctx: Context;
  claim: Claim;
  refresh: () => void;
}) {
  const data = useLoad(
    () =>
      rows<Support>(
        table(
          ctx,
          "claim_support",
          "id,quote,source_snapshots(canonical_url,final_url,retrieved_at,published_at,content_hash,source_family)",
        )
          .eq("claim_id", claim.id)
          .order("id")
          .limit(50),
      ),
    [ctx.workspace, claim.id],
  );
  const origin = useLoad(
    async () => {
      if (!claim.job_id) return null;
      const jobs = await rows<{ id: string }>(
        table(ctx, "research_jobs", "id").eq("id", claim.job_id).limit(1),
      );
      return jobs[0]?.id || null;
    },
    [ctx.workspace, claim.job_id],
  );
  const a = useAction();
  return (
    <div className="evidence">
      <small className="mono">{claim.id}</small>
      <dl className="details">
        {origin.data && (
          <>
            <dt>Research run</dt>
            <dd><a href={link("job", origin.data)}>Open originating job</a></dd>
          </>
        )}
        <dt>Source role</dt>
        <dd>{human(claim.source_role)}</dd>
        <dt>Quote grounding checked by</dt>
        <dd>{human(claim.grounding_checked_by)}</dd>
        <dt>Event date</dt>
        <dd>{claim.event_date || "Unknown"}</dd>
        {claim.review_reason && (
          <>
            <dt>Review reason</dt>
            <dd>{claim.review_reason}</dd>
          </>
        )}
      </dl>
      <Load state={data}>
        {(records) =>
          records.length ? (
            records.map((r) => {
              const s = r.source_snapshots;
              const url = s && safeUrl(s.final_url || s.canonical_url);
              return (
                <article key={r.id} className="source">
                  <blockquote>{r.quote}</blockquote>
                  {s && (
                    <>
                      <p>
                        {s.source_family === "analyst_entered_citation" ? "Analyst-entered citation · observed" : human(s.source_family) + " · retrieved"}{" "}
                        {when(s.retrieved_at)}
                        {s.published_at &&
                          " · published " + when(s.published_at)}
                      </p>
                      <small className="mono">{s.content_hash}</small>
                      {url && (
                        <a href={url} target="_blank" rel="noreferrer">
                          Open original source <ExternalLink size={13} />
                        </a>
                      )}
                    </>
                  )}
                </article>
              );
            })
          ) : (
            <Empty>No supporting excerpts recorded.</Empty>
          )
        }
      </Load>
      {ctx.role !== "viewer" && (
        <form
          className="small-form"
          onSubmit={(e) => {
            e.preventDefault();
            const f = new FormData(e.currentTarget);
            void a.run(async () => {
              await invoke(ctx, "analyst-mutate", {
                op: "review_claim",
                claim_id: claim.id,
                status: f.get("status"),
                reason: String(f.get("reason")).trim(),
              });
              refresh();
            });
          }}
        >
          <div className="fields">
            <label>
              Review decision
              <select name="status">
                <option value="analyst_confirmed">Confirm claim</option>
                <option value="disputed">Dispute claim</option>
                <option value="rejected">Reject claim</option>
              </select>
            </label>
            <label>
              Reason
              <input name="reason" minLength={3} maxLength={1000} required />
            </label>
          </div>
          <button disabled={a.busy}>Save review</button>
          <Feedback error={a.error} />
        </form>
      )}
      {ctx.role !== "viewer" &&
        claim.field_path === "team.reported_founder" &&
        claim.source_role === "first_party" &&
        ["excerpt_grounded", "analyst_confirmed"].includes(claim.status) && (
          <ConfirmFounder ctx={ctx} claim={claim} />
        )}
    </div>
  );
}
export function Claims({
  ctx,
  id,
  subject,
  onReview,
}: {
  ctx: Context;
  id: string;
  subject: string;
  onReview?: () => void;
}) {
  const [p, setP] = useState(0),
    [open, setOpen] = useState("");
  const claims = useLoad(
    () =>
      rows<Claim>(
        table(ctx, "claims", claimFields)
          .eq("subject_type", subject)
          .eq("subject_id", id)
          .order("created_at", { ascending: false })
          .order("id")
          .range(p * size, (p + 1) * size),
      ),
    [ctx.workspace, id, subject, p],
  );
  return (
    <Panel title="Claims and evidence">
      <Load state={claims}>
        {(items) => (
          <>
            {items.length ? (
              items.slice(0, size).map((c) => (
                <article className="claim" key={c.id}>
                  <button
                    className="claim-head"
                    aria-expanded={open === c.id}
                    onClick={() => setOpen(open === c.id ? "" : c.id)}
                  >
                    <span>
                      <small>{human(c.field_path)}</small>
                      <strong>{showValue(c.value)}</strong>
                    </span>
                    <Badge value={c.status} />
                  </button>
                  {open === c.id && (
                    <Evidence ctx={ctx} claim={c} refresh={() => { claims.refresh(); onReview?.(); }} />
                  )}
                </article>
              ))
            ) : (
              <Empty>No sourced claims recorded for this identity.</Empty>
            )}
            <Pager page={p} set={setP} more={items.length > size} />
          </>
        )}
      </Load>
    </Panel>
  );
}
function Notes({ ctx, id }: { ctx: Context; id: string }) {
  const [p, setP] = useState(0);
  const notes = useLoad(
    () =>
      rows<{
        id: string;
        body: string;
        visibility: string;
        created_at: string;
      }>(
        table(ctx, "analyst_notes", "id,body,visibility,created_at")
          .eq("subject_type", "company")
          .eq("subject_id", id)
          .order("created_at", { ascending: false })
          .order("id")
          .range(p * size, (p + 1) * size),
      ),
    [ctx.workspace, id, p],
  );
  const a = useAction();
  return (
    <Panel title="Analyst notes">
      <Load state={notes}>
        {(records) => (
          <>
            {records.length ? (
              records.slice(0, size).map((x) => (
                <div key={x.id} className="padded note">
                  <p>{x.body}</p>
                  <small>
                    {x.visibility} · {when(x.created_at)}
                  </small>
                </div>
              ))
            ) : (
              <Empty>No visible analyst notes.</Empty>
            )}
            <Pager page={p} set={setP} more={records.length > size} />
          </>
        )}
      </Load>
      {ctx.role !== "viewer" && (
        <form
          className="form-pad"
          onSubmit={(e) => {
            e.preventDefault();
            const form = e.currentTarget;
            const f = new FormData(form);
            void a.run(async () => {
              await invoke(ctx, "analyst-mutate", {
                op: "add_note",
                company_id: id,
                body: String(f.get("body")).trim(),
                visibility: f.get("visibility"),
              });
              form.reset();
              setP(0);
              notes.refresh();
            }, "Note saved.");
          }}
        >
          <label>
            New note
            <textarea name="body" required maxLength={4000} />
          </label>
          <div className="form-actions">
            <select name="visibility" aria-label="Note visibility">
              <option value="private">Private</option>
              <option value="team">Team</option>
            </select>
            <button disabled={a.busy}>Save note</button>
          </div>
          <Feedback {...a} />
        </form>
      )}
    </Panel>
  );
}
type Role = {
  id: string;
  title: string | null;
  started_on: string | null;
  ended_on: string | null;
  people: Person | null;
  companies: Company | null;
};
export function CompanyProfile({ ctx, id }: { ctx: Context; id: string }) {
  const page = useLoad(async () => {
    const [co, ass, people, legal, lists] = await Promise.all([
      rows<Company>(
        table(ctx, "companies", companyFields).eq("id", id).limit(1),
      ),
      rows<Assessment & { depth: string | null }>(
        table(
          ctx,
          "company_screening_results",
          "id:assessment_id,company_id:id,assessed_at,research_as_of,dimensions,depth",
        )
          .eq("id", id)
          .not("assessment_id", "is", null)
          .limit(1),
      ),
      rows<Role>(
        table(
          ctx,
          "company_person_roles",
          "id,title,started_on,ended_on,people(id,display_name)",
        )
          .eq("company_id", id)
          .order("id")
          .limit(100),
      ),
      rows<{
        id: string;
        legal_name: string;
        registration_id: string | null;
        incorporation_date: string | null;
      }>(
        table(
          ctx,
          "legal_entities",
          "id,legal_name,registration_id,incorporation_date",
        )
          .eq("company_id", id)
          .order("id")
          .limit(100),
      ),
      rows<List>(
        table(ctx, "shortlists", "id,name,visibility,owner_id")
          .eq("owner_id", ctx.user)
          .order("name")
          .limit(100),
      ),
    ]);
    return { co: co[0], ass: ass[0], people, legal, lists };
  }, [ctx.workspace, id]);
  const a = useAction(),
    key = useRequestKey(),
    [tab, setTab] = useState("Overview");
  return (
    <>
      <a href={link("companies")} className="backlink">
        ← Companies
      </a>
      <Load state={page}>
        {({ co, ass, people, legal, lists }) =>
          !co ? (
            <Empty>Company unavailable in this workspace.</Empty>
          ) : (
            <>
              <Header
                section="Company profile"
                title={co.display_name}
                sub={co.primary_domain || "Primary domain unconfirmed"}
              >
                <ExportProfile ctx={ctx} companyId={id} />
                {ctx.role !== "viewer" && (
                  <button
                    className="primary"
                    disabled={a.busy}
                    onClick={() => setTab("Research")}
                  >
                    Research profile <ArrowUpRight size={15} />
                  </button>
                )}
              </Header>
              <Feedback {...a} />
              <IdentityPointer ctx={ctx} id={id} />
              <div className="tabs">
                {[
                  "Overview",
                  "Identity",
                  "Evidence",
                  "Technical proof",
                  "People",
                  "Funding",
                  "Decisions",
                  "Workbench",
                  "Notes",
                ].map((t) => (
                  <button
                    aria-pressed={t === tab}
                    onClick={() => setTab(t)}
                    key={t}
                  >
                    {t}
                  </button>
                ))}
              </div>
              {tab === "Workbench" && <CompanyWorkbench key={ctx.workspace + ":" + ctx.user + ":" + id} ctx={ctx} company={id} name={co.display_name} />}
              {tab === "Identity" && <CompanyIdentity ctx={ctx} id={id} onChange={page.refresh} />}
              {tab === "Technical proof" && (
                <><PersonalScraping key={ctx.workspace + ctx.user + id} ctx={ctx} company={id} /><LiteratureResearch key={ctx.workspace + ":" + id} ctx={ctx} company={id} /><TechnicalEvidence ctx={ctx} company={id} /></>
              )}
              {(tab === "Decisions" || tab === "Research") && (
                <DecisionMemory
                  ctx={ctx}
                  company={id}
                  beforeResearch={
                    tab === "Research"
                      ? {
                          busy: a.busy,
                          useSaved: () => setTab("Evidence"),
                          continueResearch: () =>
                            a.run(async () => {
                              const body = {
                                schema_version: "1.0",
                                request_type: "company_research",
                                depth: "researched_profile",
                                ...(ass?.depth
                                  ? { continuation_assessment_id: ass.id }
                                  : { query: "Research " + co.display_name }),
                                company_id: id,
                              };
                              const r = await invoke<{ job_id: string }>(
                                ctx,
                                "research-submit",
                                { ...body, idempotency_key: key(body) },
                              );
                              go("job", r.job_id);
                            }),
                        }
                      : undefined
                  }
                />
              )}
              {tab === "Overview" && (
                <>
                  {ass ? <ReviewQualification key={ass.id} ctx={ctx} ass={ass} onReviewed={page.refresh} /> : (
                    <Panel title="Mandate assessment">
                      <Empty>Awaiting the first qualification assessment.</Empty>
                    </Panel>
                  )}
                  <Panel title="Legal entities">
                    {legal.length ? (
                      legal.map((l) => (
                        <details className="padded" key={l.id}>
                          <summary>
                            {l.legal_name} ·{" "}
                            {l.incorporation_date || "Incorporation unknown"}
                          </summary>
                          <p>
                            {l.registration_id || "Registration ID unknown"}
                          </p>
                          <Claims ctx={ctx} id={l.id} subject="legal_entity" />
                        </details>
                      ))
                    ) : (
                      <Empty>No legal registration has been linked.</Empty>
                    )}
                  </Panel>
                  {ctx.role !== "viewer" && (
                    <Panel title="Save to shortlist">
                      {lists.length ? (
                        <form
                          className="form-pad"
                          onSubmit={(e) => {
                            e.preventDefault();
                            const f = new FormData(e.currentTarget);
                            void a.run(async () => {
                              await invoke(ctx, "analyst-mutate", {
                                op: "set_shortlist_member",
                                company_id: id,
                                shortlist_id: f.get("list"),
                                included: true,
                              });
                            }, "Saved to shortlist.");
                          }}
                        >
                          <label>
                            Shortlist
                            <select name="list">
                              {lists.map((l) => (
                                <option key={l.id} value={l.id}>
                                  {l.name}
                                </option>
                              ))}
                            </select>
                          </label>
                          <button disabled={a.busy}>Add company</button>
                        </form>
                      ) : (
                        <div className="padded">
                          <a href={link("lists")}>
                            Create your first shortlist →
                          </a>
                        </div>
                      )}
                    </Panel>
                  )}
                </>
              )}
              {tab === "Evidence" && (
                <>
                  <RelatedEvidence ctx={ctx} id={id} />
                  <CompanyEvidenceIntake ctx={ctx} id={id} legal={legal} onSave={page.refresh}/>
                  <Claims ctx={ctx} id={id} subject="company" />
                </>
              )}
              {tab === "People" && (
                <Panel title="People and roles">
                  {people.length ? (
                    people.map((r) => (
                      <article key={r.id} className="padded">
                        <a href={link("founder", r.people?.id)}>
                          {r.people?.display_name || "Unresolved identity"}
                        </a>{" "}
                        · {r.title || "Role unknown"}
                        <Claims
                          ctx={ctx}
                          subject="company_person_role"
                          id={r.id}
                        />
                      </article>
                    ))
                  ) : (
                    <Empty>No professional roles have been linked.</Empty>
                  )}
                </Panel>
              )}
              {tab === "Funding" && (
                <FundingTimeline ctx={ctx} company={id} renderClaims={(eventId,refresh) =>
                  <Claims ctx={ctx} id={eventId} subject="funding_event" onReview={refresh} />
                }/>
              )}
              {tab === "Notes" && (
                <>
                  <Notes ctx={ctx} id={id} />
                  <Tasks ctx={ctx} id={id} />
                </>
              )}
            </>
          )
        }
      </Load>
    </>
  );
}
export function Founder({ ctx, id }: { ctx: Context; id: string }) {
  const state = useLoad(async () => {
    const [people, roles] = await Promise.all([
      rows<Person>(
        table(ctx, "people", "id,display_name").eq("id", id).limit(1),
      ),
      rows<Role>(
        table(
          ctx,
          "company_person_roles",
          "id,title,started_on,ended_on,companies(id,display_name)",
        )
          .eq("person_id", id)
          .order("started_on")
          .limit(100),
      ),
    ]);
    return { person: people[0], roles };
  }, [ctx.workspace, id]);
  return (
    <Load state={state}>
      {({ person, roles }) =>
        !person ? (
          <Empty>Professional identity unavailable.</Empty>
        ) : (
          <>
            <Header
              section="Professional profile"
              title={person.display_name}
            />
            <Panel title="Professional timeline">
              {roles.length ? (
                <ResultTable head={["Company", "Role", "Started", "Ended"]}>
                  {roles.map((r) => (
                    <tr key={r.id}>
                      <td>
                        <a href={link("company", r.companies?.id)}>
                          {r.companies?.display_name}
                        </a>
                      </td>
                      <td>{r.title || "Unknown"}</td>
                      <td>{r.started_on || "Unknown"}</td>
                      <td>{r.ended_on || "Unknown"}</td>
                    </tr>
                  ))}
                </ResultTable>
              ) : (
                <Empty>No professional roles recorded.</Empty>
              )}
            </Panel>
            <ProfessionalEvidence ctx={ctx} person={id} roles={roles} />
            <Claims ctx={ctx} id={id} subject="person" />
          </>
        )
      }
    </Load>
  );
}
