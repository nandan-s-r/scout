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

const dimensions = {
  prototype: "Prototype and demonstration",
  performance: "Measured performance",
  independent_evaluation: "Independent evaluation",
  integration: "Integration and deployment",
  manufacturability: "Manufacturability and scale",
  ip_ownership: "IP and ownership",
  customer_validation: "Customer and pilot validation",
  engineering_dependency: "Unresolved engineering dependency",
};
const statuses = [
  "unknown",
  "self_reported",
  "demonstrated",
  "independently_supported",
  "disputed",
  "not_applicable",
];
const bases = [
  "undetermined",
  "measured",
  "simulated",
  "prototype_demo",
  "independent_test",
  "patent_application",
  "granted_patent",
  "university_owned_ip",
  "pilot",
  "paid_customer",
  "other",
];
type Dimension = keyof typeof dimensions;
interface Proof {
  id: string;
  dimension: Dimension;
  status: string;
  basis: string;
  explanation: string;
  supporting_claim_ids: string[];
  counter_claim_ids: string[];
  test_conditions: string | null;
  next_question: string | null;
  review_by: string | null;
  assessed_at: string;
  assessor_id: string;
  supersedes_id: string | null;
  needs_review?: boolean;
}
const fields =
  "id,dimension,status,basis,explanation,supporting_claim_ids,counter_claim_ids,test_conditions,next_question,review_by,assessed_at,assessor_id,supersedes_id";
type Props = { ctx: Context; company: string };
function ProofForm({
  ctx,
  company,
  dimension,
  prev,
  refresh,
}: Props & { dimension: Dimension; prev?: Proof; refresh: () => void }) {
  const [support, setSupport] = useState(prev?.supporting_claim_ids || []),
    [counter, setCounter] = useState(prev?.counter_claim_ids || []);
  const a = useAction();
  return (
    <form
      className="small-form padded"
      onSubmit={(e) => {
        e.preventDefault();
        const f = new FormData(e.currentTarget);
        void a.run(async () => {
          await invoke(ctx, "analyst-mutate", {
            op: "technical_assess",
            company_id: company,
            dimension,
            ...(prev && { supersedes_id: prev.id }),
            status: f.get("status"),
            basis: f.get("basis"),
            explanation: f.get("explanation"),
            supporting_claim_ids: support,
            counter_claim_ids: counter,
            ...Object.fromEntries(
              ["next_question", "test_conditions", "review_by"]
                .filter((k) => f.get(k))
                .map((k) => [k, f.get(k)]),
            ),
          });
          refresh();
        });
      }}
    >
      <label>
        Evidence status
        <select name="status" defaultValue={prev?.status || "unknown"}>
          {statuses.map((k) => (
            <option key={k} value={k}>
              {human(k)}
            </option>
          ))}
        </select>
      </label>
      <label>
        Evidence basis
        <select name="basis" defaultValue={prev?.basis || "undetermined"}>
          {bases.map((k) => (
            <option key={k} value={k}>
              {human(k)}
            </option>
          ))}
        </select>
      </label>
      <label>
        Analyst interpretation
        <textarea
          name="explanation"
          maxLength={3000}
          defaultValue={prev?.explanation}
          required
        />
      </label>
      <label>
        Test conditions
        <textarea
          name="test_conditions"
          maxLength={1500}
          defaultValue={prev?.test_conditions || ""}
          placeholder="Method, units, comparator, operating conditions and tester"
        />
      </label>
      <label>
        Next diligence question
        <textarea
          name="next_question"
          maxLength={1000}
          defaultValue={prev?.next_question || ""}
        />
      </label>
      <label>
        Review by
        <input
          name="review_by"
          type="date"
          defaultValue={prev?.review_by || ""}
        />
      </label>
      <EvidenceSelection
        ctx={ctx}
        company={company}
        ids={support}
        onChange={setSupport}
        label="Supporting claims"
      />
      <EvidenceSelection
        ctx={ctx}
        company={company}
        ids={counter}
        onChange={(ids) =>
          setCounter([...new Set([...(prev?.counter_claim_ids || []), ...ids])])
        }
        label="Counter evidence"
      />
      <Feedback {...a} />
      <button className="primary" disabled={a.busy}>
        Save technical assessment
      </button>
    </form>
  );
}
function AssessmentBody({ ctx, company, item }: Props & { item: Proof }) {
  return (
    <div className="padded">
      <Badge value={item.status} />{" "}
      <small>
        {human(item.basis)} · {when(item.assessed_at)} ·{" "}
        {item.assessor_id === ctx.user ? "You" : item.assessor_id}
      </small>
      <dl>
        <dt>Analyst interpretation</dt>
        <dd>{item.explanation}</dd>
        {item.test_conditions && (
          <>
            <dt>Test conditions</dt>
            <dd>{item.test_conditions}</dd>
          </>
        )}
        {item.next_question && (
          <>
            <dt>Next diligence question</dt>
            <dd>{item.next_question}</dd>
          </>
        )}
        {item.review_by && (
          <>
            <dt>Review by</dt>
            <dd>{item.review_by}</dd>
          </>
        )}
      </dl>
      {!!item.supporting_claim_ids.length && (
        <EvidenceSelection
          ctx={ctx}
          company={company}
          ids={item.supporting_claim_ids}
          label="Supporting claims"
        />
      )}
      {!!item.counter_claim_ids.length && (
        <EvidenceSelection
          ctx={ctx}
          company={company}
          ids={item.counter_claim_ids}
          label="Counter evidence"
        />
      )}
    </div>
  );
}
function History({ ctx, company, item }: Props & { item: Proof }) {
  const [page, setPage] = useState(0);
  const history = useLoad(
    () =>
      rows<Proof>(
        table(ctx, "technical_evidence", fields)
          .eq("company_id", company)
          .eq("dimension", item.dimension)
          .neq("id", item.id)
          .order("assessed_at", { ascending: false })
          .order("id")
          .range(page * 8, page * 8 + 8),
      ),
    [ctx.workspace, company, item.id, page],
  );
  return (
    <Load state={history}>
      {(items) => (
        <>
          {items.slice(0, 8).map((x) => (
            <AssessmentBody key={x.id} ctx={ctx} company={company} item={x} />
          ))}
          <Pager page={page} set={setPage} more={items.length > 8} />
        </>
      )}
    </Load>
  );
}
function MatrixRow({
  ctx,
  company,
  dimension,
  item,
  refresh,
}: Props & { dimension: Dimension; item?: Proof; refresh: () => void }) {
  const [open, setOpen] = useState(false),
    [history, setHistory] = useState(false);
  return (
    <details className="padded">
      <summary>
        <strong>{dimensions[dimension]}</strong> ·{" "}
        {item?.needs_review ? "Needs review" : human(item?.status || "unknown")}
      </summary>
      {item ? (
        <AssessmentBody ctx={ctx} company={company} item={item} />
      ) : (
        <p>No assessment recorded for this dimension.</p>
      )}
      {item?.supersedes_id && (
        <button onClick={() => setHistory(!history)}>
          {history ? "Hide" : "Show"} prior assessments
        </button>
      )}
      {item && history && <History item={item} ctx={ctx} company={company} />}
      {ctx.role !== "viewer" && (
        <>
          <button onClick={() => setOpen(!open)}>
            {open
              ? "Close assessment"
              : "Assess " + dimensions[dimension].toLowerCase()}
          </button>
          {open && (
            <ProofForm
              ctx={ctx}
              company={company}
              dimension={dimension}
              prev={item}
              refresh={refresh}
            />
          )}
        </>
      )}
    </details>
  );
}
export function TechnicalEvidence({ ctx, company }: Props) {
  const data = useLoad(
    () =>
      rows<Proof>(
        table(ctx, "current_technical_evidence", fields + ",needs_review")
          .eq("company_id", company)
          .limit(8),
      ),
    [ctx.workspace, company],
  );
  return (
    <Load state={data}>
      {(items) => (
        <>
          <Panel title="Technical evidence matrix">
            {(Object.keys(dimensions) as Dimension[]).map((d) => (
              <MatrixRow
                key={d}
                ctx={ctx}
                company={company}
                dimension={d}
                item={items.find((x) => x.dimension === d)}
                refresh={data.refresh}
              />
            ))}
          </Panel>
          <Panel title="Unresolved tests">
            {items.some((x) => x.next_question || x.needs_review) ? (
              <ul>
                {items
                  .filter((x) => x.next_question || x.needs_review)
                  .map((x) => (
                    <li key={x.id}>
                      <strong>{dimensions[x.dimension]}</strong> ·{" "}
                      {x.next_question || "Review changed or expired evidence."}
                    </li>
                  ))}
              </ul>
            ) : (
              <Empty>No diligence questions recorded.</Empty>
            )}
          </Panel>
        </>
      )}
    </Load>
  );
}
