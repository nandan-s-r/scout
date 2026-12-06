import { useState, type ReactNode } from "react";
import {
  type Context,
  human,
  invoke,
  rows,
  safeUrl,
  showValue,
  table,
  useAction,
  useLoad,
  useRequestKey,
} from "./data";
import { Badge, Empty, Feedback, Load, Pager, Panel } from "./ui";

type Amount = {
  currency: string;
  amount: string;
  original_text?: string;
  instrument?: string;
};
type FundingEvent = {
  id: string;
  event_on: string | null;
  report_dates: string[] | null;
  labels: string[] | null;
  instruments: string[] | null;
  amounts: Amount[] | null;
  parties: string[] | null;
  scopes: string[] | null;
  verification: string;
};
type Source = {
  id: string;
  quote: string;
  snapshot_id: string;
  source_snapshots: {
    canonical_url: string;
    fetch_status: string;
    retrieved_at: string;
    published_at: string | null;
  } | null;
};
const PAGE = 12;
function eventTitle(event: FundingEvent) {
  return (
    event.labels?.join(" / ") ||
    event.instruments?.map(human).join(" / ") ||
    "Funding report"
  );
}

function FundingForm({
  ctx,
  company,
  eventId,
  onSave,
}: {
  ctx: Context;
  company: string;
  eventId?: string;
  onSave: () => void;
}) {
  const action = useAction(),
    key = useRequestKey();
  // Preserve the observation time across a retry of the same submission.
  const [opened] = useState(() => new Date().toISOString());
  return (
    <form
      className="small-form"
      onSubmit={(e) => {
        e.preventDefault();
        const form = new FormData(e.currentTarget);
        const fields: Record<string, unknown> = {
          op: "record_funding_report",
          company_id: company,
          observed_at: opened,
        };
        if (eventId) fields.event_id = eventId;
        for (const [name, value] of form.entries()) {
          if (typeof value === "string" && value.trim())
            fields[name] = value.trim();
        }
        void action.run(async () => {
          await invoke(ctx, "analyst-mutate", {
            ...fields,
            submission_key: key(fields),
          });
          onSave();
        });
      }}
    >
      <div className="fields">
        <label>
          Source URL
          <input
            name="source_url"
            type="url"
            placeholder="https://"
            maxLength={2000}
            required
          />
        </label>
        <label>
          Source role
          <select name="source_role" defaultValue="unknown">
            {[
              "unknown",
              "first_party",
              "independent",
              "official_record",
              "syndicated",
            ].map((s) => (
              <option key={s} value={s}>
                {human(s)}
              </option>
            ))}
          </select>
        </label>
        <label>
          Source publication date
          <input type="date" name="published_on" />
        </label>
        <label>
          Reported event date
          <input type="date" name="event_on" />
        </label>
      </div>
      <label>
        Exact source quote
        <textarea name="quote" maxLength={1200} rows={3} required />
      </label>
      <div className="fields">
        <label>
          Instrument
          <select name="instrument" defaultValue="unknown">
            {["unknown", "equity", "debt", "convertible", "grant"].map((x) => (
              <option key={x} value={x}>
                {human(x)}
              </option>
            ))}
          </select>
        </label>
        <label>
          Amount quoted for this event
          <input
            name="reported_amount"
            maxLength={200}
            placeholder="e.g. INR 1.25 crore"
          />
        </label>
        <label>
          Amount describes
          <select name="amount_scope" defaultValue="unspecified">
            <option value="unspecified">Unspecified</option>
            <option value="individual_closing">Individual closing</option>
            <option value="financing_total">Total financing</option>
          </select>
        </label>
        <label>
          Reported round or award label
          <input name="round_label" maxLength={120} />
        </label>
        <label>
          Reported funder or investor
          <input name="party" maxLength={200} />
        </label>
      </div>
      <small>
        Leave undisclosed fields blank. Use the currency and scale printed in
        the quote.
      </small>
      <button disabled={action.busy}>
        {eventId ? "Attach report to this event" : "Record distinct event"}
      </button>
      <Feedback error={action.error} />
    </form>
  );
}

function FundingSources({ ctx, id }: { ctx: Context; id: string }) {
  const data = useLoad(async () => {
    const records = await rows<Source>(
      table(
        ctx,
        "claim_support",
        "id,quote,snapshot_id,claims!inner(subject_id,subject_type),source_snapshots(canonical_url,fetch_status,retrieved_at,published_at)",
      )
        .eq("claims.subject_type", "funding_event")
        .eq("claims.subject_id", id)
        .order("id")
        .limit(120),
    );
    return records.filter(
      (r, i) =>
        records.findIndex(
          (k) => k.snapshot_id === r.snapshot_id && k.quote === r.quote,
        ) === i,
    );
  }, [ctx.workspace, id]);
  return (
    <Load state={data}>
      {(items) =>
        items.map((item) => {
          const s = item.source_snapshots,
            url = s && safeUrl(s.canonical_url);
          return (
            <div className="source" key={item.id}>
              <blockquote>{item.quote}</blockquote>
              {url && (
                <a href={url} target="_blank" rel="noreferrer">
                  Open cited source
                </a>
              )}{" "}
              {s && (
                <small>
                  {s.fetch_status === "manual_observation"
                    ? "Entered by analyst"
                    : "Observed by worker"}{" "}
                  · {s.retrieved_at.slice(0, 10)}
                  {s.published_at &&
                    " · Published " + s.published_at.slice(0, 10)}
                </small>
              )}
            </div>
          );
        })
      }
    </Load>
  );
}

export function FundingTimeline({
  ctx,
  company,
  renderClaims,
}: {
  ctx: Context;
  company: string;
  renderClaims: (id: string, refresh: () => void) => ReactNode;
}) {
  const [page, setPage] = useState(0),
    [form, setForm] = useState(""),
    [open, setOpen] = useState("");
  const data = useLoad(
    () =>
      rows<FundingEvent>(
        table(
          ctx,
          "company_funding_timeline",
          "id,event_on,report_dates,labels,instruments,amounts,parties,scopes,verification",
        )
          .eq("company_id", company)
          .order("event_on", { ascending: false, nullsFirst: false })
          .order("created_at", { ascending: false })
          .order("id")
          .range(page * PAGE, (page + 1) * PAGE),
      ),
    [ctx.workspace, company, page],
  );
  const financials = useLoad(
    () =>
      rows<{ id: string; field_path: string; value: unknown; status: string }>(
        table(ctx, "claims", "id,field_path,value,status")
          .eq("subject_type", "company")
          .eq("subject_id", company)
          .in("field_path", [
            "financials.revenue",
            "financials.valuation",
            "revenue",
            "valuation",
            "revenue.amount",
            "valuation.amount",
          ])
          .neq("status", "rejected")
          .order("created_at", { ascending: false })
          .limit(100),
      ),
    [ctx.workspace, company],
  );
  function saved() {
    setForm("");
    setPage(0);
    data.refresh();
  }
  return (
    <>
      <Panel
        title="Funding timeline"
        aside={
          ctx.role !== "viewer" && (
            <button onClick={() => setForm(form === "new" ? "" : "new")}>
              {form === "new" ? "Close form" : "Add funding report"}
            </button>
          )
        }
      >
        {form === "new" && (
          <FundingForm ctx={ctx} company={company} onSave={saved} />
        )}
        <Load state={data}>
          {(items) => (
            <>
              {!items.length && (
                <Empty>No sourced funding events recorded.</Empty>
              )}
              {items.slice(0, PAGE).map((event) => (
                <article className="padded" key={event.id}>
                  <button
                    className="claim-head"
                    aria-expanded={open === event.id}
                    onClick={() => setOpen(open === event.id ? "" : event.id)}
                  >
                    <span>
                      <small>
                        {event.report_dates?.join(" / ") ||
                          "Event date unknown"}
                      </small>
                      <strong>{eventTitle(event)}</strong>
                    </span>
                    <Badge value={event.verification} />
                  </button>
                  <dl className="details">
                    <dt>Reported amount</dt>
                    <dd>
                      {event.amounts
                        ?.map(
                          (x) =>
                            (x.original_text && x.original_text !== x.amount
                              ? x.original_text + " · "
                              : "") +
                            x.currency +
                            " " +
                            x.amount,
                        )
                        .join(" / ") || "Undisclosed"}
                    </dd>
                    <dt>Instrument</dt>
                    <dd>
                      {event.instruments?.map(human).join(" / ") || "Unknown"}
                    </dd>
                    <dt>Amount describes</dt>
                    <dd>
                      {event.scopes?.map(human).join(" / ") || "Unspecified"}
                    </dd>
                    <dt>Reported parties</dt>
                    <dd>{event.parties?.join(", ") || "Unknown"}</dd>
                  </dl>
                  {open === event.id && (
                    <>
                      <FundingSources ctx={ctx} id={event.id} />
                      {renderClaims(event.id, data.refresh)}
                      {ctx.role !== "viewer" && (
                        <button
                          onClick={() =>
                            setForm(form === event.id ? "" : event.id)
                          }
                        >
                          {form === event.id
                            ? "Close report form"
                            : "Add another report to this event"}
                        </button>
                      )}
                      {form === event.id && (
                        <FundingForm
                          ctx={ctx}
                          company={company}
                          eventId={event.id}
                          onSave={saved}
                        />
                      )}
                    </>
                  )}
                </article>
              ))}
              <Pager page={page} set={setPage} more={items.length > PAGE} />
            </>
          )}
        </Load>
      </Panel>
      <Panel title="Company financials">
        <Load state={financials}>
          {(facts) => (
            <dl className="details">
              {["revenue", "valuation"].map((kind) => (
                <div key={kind}>
                  <dt>{human(kind)}</dt>
                  <dd>
                    {facts
                      .filter((f) => f.field_path.split(".").includes(kind))
                      .map((f) => showValue(f.value) + " · " + human(f.status))
                      .join(" / ") || "Unknown"}
                  </dd>
                </div>
              ))}
            </dl>
          )}
        </Load>
      </Panel>
    </>
  );
}
