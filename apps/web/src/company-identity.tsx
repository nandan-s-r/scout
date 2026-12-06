import { useState } from "react";
import {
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
  type Context,
} from "./data";
import { EvidenceSelection } from "./evidence-selection";
import { Empty, Feedback, Load, Pager, Panel } from "./ui";

interface Review {
  id: string;
  alias_id: string;
  canonical_id: string;
  alias_name: string;
  canonical_name: string;
  rationale: string;
  basis: string;
  reviewer_id: string;
  created_at: string;
  alias_claim_id: string;
  canonical_claim_id: string;
  needs_review: boolean;
  removed_at: string | null;
  removal_reason: string | null;
}
function LinkEditor({
  ctx,
  id,
  refresh,
}: {
  ctx: Context;
  id: string;
  refresh: () => void;
}) {
  const [input, setInput] = useState(""),
    [query, setQuery] = useState(""),
    [alias, setAlias] = useState("");
  const [own, setOwn] = useState<string[]>([]),
    [other, setOther] = useState<string[]>([]);
  const [p, setP] = useState(0);
  const candidates = useLoad(async () => {
    if (query.length < 2) return [];
    return rows<{
      company_id: string;
      display_name: string;
      canonical_id: string;
    }>(
      table(
        ctx,
        "company_identity_members",
        "company_id,display_name,canonical_id",
      )
        .neq("company_id", id)
        .ilike("display_name", "%" + query.replace(/[\\%_]/g, "\\$&") + "%")
        .order("display_name")
        .order("company_id")
        .range(p * size, (p + 1) * size),
    );
  }, [ctx.workspace, id, query, p]);
  const a = useAction(),
    key = useRequestKey();
  return (
    <details className="padded">
      <summary>Review a possible duplicate</summary>
      <p>
        Use this profile as the canonical company. Cite a record from each
        company that identifies the relationship.
      </p>
      <form
        className="searchline"
        onSubmit={(e) => {
          e.preventDefault();
          setQuery(input.trim());
          setAlias("");
          setOther([]);
          setP(0);
        }}
      >
        <input
          required
          minLength={2}
          aria-label="Other company name"
          value={input}
          onChange={(e) => setInput(e.target.value)}
        />
        <button>Find records</button>
      </form>
      {query && (
        <Load state={candidates}>
          {(items) => (
            <>
              <label>
                Candidate record
                <select
                  value={alias}
                  onChange={(e) => {
                    setAlias(e.target.value);
                    setOther([]);
                  }}
                >
                  <option value="">Select a record</option>
                  {items.slice(0, size).map((x) => (
                    <option
                      key={x.company_id}
                      value={x.company_id}
                      disabled={x.canonical_id !== x.company_id}
                    >
                      {x.display_name} · {x.company_id.slice(0, 8)}
                      {x.canonical_id !== x.company_id
                        ? " · already linked"
                        : ""}
                    </option>
                  ))}
                </select>
              </label>
              <Pager page={p} set={setP} more={items.length > size} />
            </>
          )}
        </Load>
      )}
      {alias && (
        <form
          className="small-form"
          onSubmit={(e) => {
            e.preventDefault();
            const form = new FormData(e.currentTarget);
            const payload = {
              op: "link_company_identity",
              alias_id: alias,
              canonical_id: id,
              basis: form.get("basis"),
              reason: form.get("reason"),
              alias_claim_id: other[0],
              canonical_claim_id: own[0],
            };
            void a.run(async () => {
              await invoke(ctx, "analyst-mutate", {
                ...payload,
                link_id: key(payload),
              });
              refresh();
            });
          }}
        >
          <label>
            Identity basis
            <select name="basis">
              <option value="documented_alias">
                Documented rename or trading name
              </option>
              <option value="shared_homepage">Same company homepage</option>
              <option value="registration_identifier">
                Matching Indian corporate identification number (CIN)
              </option>
            </select>
          </label>
          <EvidenceSelection
            ctx={ctx}
            company={id}
            ids={own}
            onChange={(x) => setOwn(x.slice(-1))}
            label="Canonical record evidence"
          />
          <EvidenceSelection
            ctx={ctx}
            company={alias}
            ids={other}
            onChange={(x) => setOther(x.slice(-1))}
            label="Candidate record evidence"
          />
          <label>
            Reason these records identify the same company
            <textarea required minLength={3} maxLength={1000} name="reason" />
          </label>
          <button disabled={a.busy || !own.length || !other.length}>
            Link identities
          </button>
          <Feedback {...a} />
        </form>
      )}
    </details>
  );
}

function ReviewItem({
  ctx,
  r,
  refresh,
}: {
  ctx: Context;
  r: Review;
  refresh: () => void;
}) {
  const action = useAction();
  return (
    <article className="source">
      <p>
        <a href={link("company", r.alias_id)}>{r.alias_name}</a>
        {" → "}
        <a href={link("company", r.canonical_id)}>{r.canonical_name}</a>
      </p>
      <p>
        {human(r.basis)} ·{" "}
        {r.removed_at
          ? "Removed"
          : r.needs_review
            ? "Evidence needs re-review"
            : "Active"}{" "}
        · {when(r.created_at)}
      </p>
      <p>{r.rationale}</p>
      <EvidenceSelection
        ctx={ctx}
        company={r.alias_id}
        ids={[r.alias_claim_id]}
        label="Source record evidence"
      />
      <EvidenceSelection
        ctx={ctx}
        company={r.canonical_id}
        ids={[r.canonical_claim_id]}
        label="Canonical record evidence"
      />
      {r.removed_at ? (
        <p>
          Removed {when(r.removed_at)} · {r.removal_reason}
        </p>
      ) : (
        ctx.role !== "viewer" && (
          <details>
            <summary>Undo this link</summary>
            <form
              className="small-form"
              onSubmit={(e) => {
                e.preventDefault();
                const why = new FormData(e.currentTarget).get("reason");
                void action.run(async () => {
                  await invoke(ctx, "analyst-mutate", {
                    op: "undo_identity_link",
                    link_id: r.id,
                    reason: why,
                  });
                  refresh();
                });
              }}
            >
              <label>
                Reason for removing the link
                <input required minLength={3} maxLength={1000} name="reason" />
              </label>
              <button disabled={action.busy}>Remove identity link</button>
              <Feedback {...action} />
            </form>
          </details>
        )
      )}
    </article>
  );
}

export function CompanyIdentity({
  ctx,
  id,
  onChange,
}: {
  ctx: Context;
  id: string;
  onChange: () => void;
}) {
  const [p, setP] = useState(0);
  const links = useLoad(
    () =>
      rows<Review>(
        table(
          ctx,
          "company_identity_reviews",
          "id,canonical_id,alias_id,canonical_name,alias_name,basis,rationale,reviewer_id,created_at,canonical_claim_id,alias_claim_id,needs_review,removed_at,removal_reason",
        )
          .or("alias_id.eq." + id + ",canonical_id.eq." + id)
          .order("created_at", { ascending: false })
          .order("id")
          .range(p * size, (p + 1) * size),
      ),
    [ctx.workspace, id, p],
  );
  return (
    <Panel title="Company identity review">
      <Load state={links}>
        {(items) => (
          <>
            {items.length === 0 && <Empty>No reviewed identity links.</Empty>}
            {items.slice(0, size).map((r) => (
              <ReviewItem key={r.id} ctx={ctx} r={r} refresh={onChange} />
            ))}
            <Pager page={p} set={setP} more={items.length > size} />
            {ctx.role !== "viewer" && (
              <LinkEditor ctx={ctx} id={id} refresh={onChange} />
            )}
          </>
        )}
      </Load>
    </Panel>
  );
}

export function IdentityPointer({ ctx, id }: { ctx: Context; id: string }) {
  const data = useLoad(
    () =>
      rows<{ canonical_id: string; canonical_name: string }>(
        table(ctx, "company_identity_reviews", "canonical_id,canonical_name")
          .eq("alias_id", id)
          .is("removed_at", null)
          .limit(1),
      ),
    [ctx.workspace, id],
  );
  if (!data.data?.length) return null;
  const root = data.data[0];
  return (
    <p>
      Canonical company ·{" "}
      <a href={link("company", root.canonical_id)}>{root.canonical_name}</a>
    </p>
  );
}

export function RelatedEvidence({ ctx, id }: { ctx: Context; id: string }) {
  const [open, setOpen] = useState(false),
    [p, setP] = useState(0);
  const data = useLoad(
    async () =>
      open
        ? rows<{
            id: string;
            company_id: string;
            origin_name: string;
            value: unknown;
            status: string;
            quote: string;
            canonical_url: string;
            field_path: string;
          }>(
            table(
              ctx,
              "related_company_evidence",
              "id,company_id,origin_name,value,status,quote,canonical_url,field_path",
            )
              .eq("profile_id", id)
              .order("retrieved_at", { ascending: false })
              .order("id")
              .range(p * size, (p + 1) * size),
          )
        : [],
    [ctx.workspace, id, open, p],
  );
  return (
    <details className="padded" onToggle={(e) => setOpen(e.currentTarget.open)}>
      <summary>Evidence from linked records</summary>
      <Load state={data}>
        {(items) => (
          <>
            {items.length === 0 && <Empty>No linked evidence.</Empty>}
            {items.slice(0, size).map((e) => (
              <article key={e.id} className="source">
                <a href={link("company", e.company_id)}>{e.origin_name}</a>
                <p>
                  {human(e.field_path)} · {showValue(e.value)} ·{" "}
                  {human(e.status)}
                </p>
                <blockquote>{e.quote}</blockquote>
                <a
                  href={safeUrl(e.canonical_url)}
                  target="_blank"
                  rel="noreferrer"
                >
                  Open source
                </a>
              </article>
            ))}
            <Pager page={p} set={setP} more={items.length > size} />
          </>
        )}
      </Load>
    </details>
  );
}
