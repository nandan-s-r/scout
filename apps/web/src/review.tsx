import { useState } from "react";
import { EvidenceSelection } from "./evidence-selection";
import {
  type Context,
  type Person,
  type Assessment,
  type Claim,
  go,
  human,
  invoke,
  rows,
  size,
  table,
  useAction,
  useLoad,
  when,
} from "./data";
import { Badge, Empty, Feedback, Load, Pager, Panel, ResultTable } from "./ui";

export function ConfirmFounder({ ctx, claim }: { ctx: Context; claim: Claim }) {
  const [term, setTerm] = useState(""),
    [query, setQuery] = useState(""),
    [person, setPerson] = useState(""),
    [p, setP] = useState(0);
  const people = useLoad(() => {
    let q = table(ctx, "people", "id,display_name");
    if (query) q = q.ilike("display_name", "%" + query + "%");
    return rows<Person>(
      q
        .order("display_name")
        .order("id")
        .range(p * size, (p + 1) * size),
    );
  }, [ctx.workspace, query, p]);
  const a = useAction();
  return (
    <details>
      <summary>Confirm founder identity</summary>
      <div className="small-form padded">
        <form
          className="searchline"
          onSubmit={(e) => {
            e.preventDefault();
            setP(0);
            setQuery(term.trim());
            setPerson("");
          }}
        >
          <input
            aria-label="Find existing founder"
            placeholder="Search existing people"
            value={term}
            onChange={(e) => setTerm(e.target.value)}
          />
          <button>Find</button>
        </form>
        <Load state={people}>
          {(items) => (
            <>
              <label>
                Identity
                <select
                  value={person}
                  onChange={(e) => setPerson(e.target.value)}
                >
                  <option value="">New professional identity</option>
                  {items.slice(0, size).map((x) => (
                    <option key={x.id} value={x.id}>
                      {x.display_name} · {x.id.slice(0, 8)}
                    </option>
                  ))}
                </select>
              </label>
              <Pager
                page={p}
                set={(v) => {
                  setP(v);
                  setPerson("");
                }}
                more={items.length > size}
              />
            </>
          )}
        </Load>
        <button
          disabled={a.busy}
          onClick={() =>
            a.run(async () => {
              const r = await invoke<{ person_id: string }>(
                ctx,
                "analyst-mutate",
                {
                  op: "confirm_founder",
                  claim_id: claim.id,
                  ...(person ? { person_id: person } : {}),
                },
              );
              go("founder", r.person_id);
            })
          }
        >
          Confirm and open profile
        </button>
        <Feedback {...a} />
      </div>
    </details>
  );
}
export function ReviewQualification({
  ctx,
  ass,
  onReviewed,
}: {
  ctx: Context;
  ass: Assessment;
  onReviewed: () => void;
}) {
  const [p, setP] = useState(0);
  const [dimension, setDimension] = useState("company_identity");
  const [decision, setDecision] = useState("review");
  const [citations, setCitations] = useState<string[]>([]);
  const topic = useLoad(
    () => rows<{ requested_topic: string | null; topic_sector: string | null }>(
      table(ctx, "assessment_research_topics", "requested_topic,topic_sector").eq("assessment_id", ass.id).limit(1),
    ), [ctx.workspace, ass.id],
  );
  const decisions = useLoad(async () => {
    const current = await rows<{ dimension: string; state: string; reason: string }>(
      table(ctx, "current_qualification_reviews", "dimension,state,reason").eq("assessment_id", ass.id),
    );
    return new Map(current.map(r => [r.dimension, r]));
  }, [ctx.workspace, ass.id]);
  const history = useLoad(
    () =>
      rows<{
        id: string;
        dimension: string;
        state: string;
        reason: string;
        evidence_claim_ids: string[];
        invalidated_at: string | null;
        created_at: string;
      }>(
        table(
          ctx,
          "qualification_reviews",
          "id,dimension,state,reason,created_at,evidence_claim_ids,invalidated_at",
        )
          .eq("assessment_id", ass.id)
          .order("created_at", { ascending: false })
          .order("id")
          .range(p * size, (p + 1) * size),
      ),
    [ctx.workspace, ass.id, p],
  );
  const a = useAction();
  return (
    <>
    <Panel title="Mandate assessment" aside={<small>{ass.research_as_of}</small>}>
      <Load state={topic}>
        {([request]) => request && (
          <p className="padded">Research topic · {[request.topic_sector, request.requested_topic].filter(Boolean).join(" / ") || "Unspecified"}</p>
        )}
      </Load>
      <Load state={decisions}>
        {current => (
          <ResultTable head={["Dimension", "Effective assessment", "Latest analyst decision"]}>
            {Object.entries(ass.dimensions).map(([dimension, assessment]) => {
              const review = current.get(dimension);
              return (
                <tr key={dimension}>
                  <td>{human(dimension)}</td>
                  <td><Badge value={assessment.state} /><small>{assessment.reasons.join(" · ")}</small></td>
                  <td>{review ? <><Badge value={review.state} /><small>{review.reason}</small></> : "Unreviewed"}</td>
                </tr>
              );
            })}
          </ResultTable>
        )}
      </Load>
    </Panel>
    <Panel title="Analyst assessment history">
      <Load state={history}>
        {(items) => (
          <>
            {items.length ? (
              <ResultTable
                head={["Dimension", "Decision", "Reason", "Reviewed"]}
              >
                {items.slice(0, size).map((r) => (
                  <tr key={r.id}>
                    <td>{human(r.dimension)}</td>
                    <td>
                      <Badge value={r.state} />
                    </td>
                    <td>{r.reason}
                      {r.invalidated_at && <small>Citation changed · review again</small>}
                      {r.evidence_claim_ids.length > 0 && <EvidenceSelection ctx={ctx} company={ass.company_id} ids={r.evidence_claim_ids} label="Cited evidence" />}
                    </td>
                    <td>{when(r.created_at)}</td>
                  </tr>
                ))}
              </ResultTable>
            ) : (
              <Empty>No analyst decisions for this assessment.</Empty>
            )}
            <Pager page={p} set={setP} more={items.length > size} />
          </>
        )}
      </Load>
      {ctx.role !== "viewer" && (
        <form
          className="row-form"
          onSubmit={(e) => {
            e.preventDefault();
            const form = e.currentTarget,
              f = new FormData(form);
            void a.run(async () => {
              await invoke(ctx, "analyst-mutate", {
                op: "review_qualification",
                assessment_id: ass.id,
                dimension,
                state: decision,
                evidence_claim_ids: citations,
                reason: f.get("reason"),
              });
              form.reset();
              setCitations([]);
              setDecision("review");
              setP(0);
              history.refresh();
              onReviewed();
              decisions.refresh();
            }, "Assessment decision recorded.");
          }}
        >
          <label>
            Dimension
            <select aria-label="Dimension" name="dimension" value={dimension} onChange={e => {setDimension(e.target.value);setCitations([])}}>
              {Object.keys(ass.dimensions).map((k) => (
                <option value={k} key={k}>
                  {human(k)}
                </option>
              ))}
            </select>
          </label>
          <label>
            Decision
            <select aria-label="Decision" name="state" value={decision} onChange={e => { setDecision(e.target.value); setCitations([]); }}>
              {["review", "pass", "fail", "unknown"].map((d) => (
                <option key={d}>{d}</option>
              ))}
            </select>
          </label>
          <label>
            Reason
            <input required name="reason" maxLength={1000} />
          </label>
          {dimension === "subtheme_relevance" && decision === "pass" && (
            <small>To cite a source using different terminology, record a supported research topic in the Evidence tab.</small>
          )}
          <EvidenceSelection
            key={dimension + decision} ctx={ctx} company={ass.company_id} dimension={dimension}
            topicAssessment={dimension === "subtheme_relevance" && ["pass", "fail"].includes(decision) ? ass.id : undefined}
            positiveTopicOnly={dimension === "subtheme_relevance" && decision === "pass"}
            ids={citations} onChange={setCitations} label="Supporting claims"
          />
          {(decision === "pass" || decision === "fail") && !citations.length && <small>Select supporting claims for this decision.</small>}
          <button disabled={a.busy || ((decision === "pass" || decision === "fail") && !citations.length)}>Record decision</button>
        </form>
      )}
      <Feedback {...a} />
    </Panel>
    </>
  );
}
export function Tasks({ ctx, id }: { ctx: Context; id: string }) {
  const [p, setP] = useState(0);
  const tasks = useLoad(
    () =>
      rows<{ id: string; body: string; done: boolean }>(
        table(ctx, "analyst_tasks", "id,body,done")
          .eq("company_id", id)
          .order("created_at", { ascending: false })
          .order("id")
          .range(p * size, (p + 1) * size),
      ),
    [ctx.workspace, id, p],
  );
  const a = useAction();
  return (
    <Panel title="My follow-up tasks">
      <Load state={tasks}>
        {(items) => (
          <>
            {items.length ? (
              items.slice(0, size).map((t) => (
                <label key={t.id} className="checkline padded">
                  <input
                    type="checkbox"
                    checked={t.done}
                    disabled={a.busy || ctx.role === "viewer"}
                    onChange={(e) => {
                      const done = e.target.checked;
                      void a.run(async () => {
                        await invoke(ctx, "analyst-mutate", {
                          op: "set_task_done",
                          task_id: t.id,
                          done,
                        });
                        tasks.refresh();
                      });
                    }}
                  />
                  {t.body}
                </label>
              ))
            ) : (
              <Empty>No personal follow-ups for this company.</Empty>
            )}
            <Pager page={p} set={setP} more={items.length > size} />
          </>
        )}
      </Load>
      {ctx.role !== "viewer" && (
        <form
          className="row-form"
          onSubmit={(e) => {
            e.preventDefault();
            const form = e.currentTarget,
              f = new FormData(form);
            void a.run(async () => {
              await invoke(ctx, "analyst-mutate", {
                op: "add_task",
                company_id: id,
                body: f.get("body"),
              });
              form.reset();
              setP(0);
              tasks.refresh();
            }, "Follow-up saved.");
          }}
        >
          <label>
            Next action
            <input name="body" required maxLength={1000} />
          </label>
          <button disabled={a.busy}>Add task</button>
        </form>
      )}
      <Feedback {...a} />
    </Panel>
  );
}
