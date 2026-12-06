import { useState } from "react";
import type { FormEvent } from "react";
import {
  go,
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
import type { Context } from "./data";
import { Feedback, Load, Pager } from "./ui";

const fields = {
  name: "Reported company name",
  website: "Canonical company homepage",
  "headquarters.country": "Headquarters country",
  "operating_base.country": "Operating base country",
  "parent.country": "Parent company country",
  "legal.incorporation_date": "Legal incorporation date",
  "stage.assessed_current": "Current stage assessment",
  "product.description": "Product description",
  "team.reported_founder": "Reported founder",
  "subtheme.relevance": "Supported research topic",
  "product.startup": "Product startup evidence",
};
type Field = keyof typeof fields;
type Legal = { id: string; legal_name: string };
type Recorded = { id: string; company_id: string; claim_id: string | null };

const localNow = () => {
  const d = new Date();
  return new Date(d.getTime() - d.getTimezoneOffset() * 60000)
    .toISOString()
    .slice(0, 16);
};

function PossibleMatches({ ctx, name }: { ctx: Context; name: string }) {
  const data = useLoad(async () => {
    if (!name.trim()) return [];
    return rows<{
      id: string;
      display_name: string;
      primary_domain: string | null;
    }>(
      table(ctx, "companies", "id,display_name,primary_domain")
        .ilike("display_name", name.trim().replace(/[\\%_]/g, "\\$&"))
        .order("id")
        .limit(6),
    );
  }, [ctx.workspace, name]);
  return (
    <Load state={data}>
      {(items) =>
        items.length ? (
          <div>
            <p>
              Existing records with this name. Open a matching company to add
              evidence.
            </p>
            <ul>
              {items.map((c) => (
                <li key={c.id}>
                  <a href={link("company", c.id)}>{c.display_name}</a> ·{" "}
                  {c.primary_domain || c.id}
                </li>
              ))}
            </ul>
          </div>
        ) : null
      }
    </Load>
  );
}

function IntakeForm({
  ctx,
  companyId,
  legal,
  onSave,
}: {
  ctx: Context;
  companyId?: string;
  legal: Legal[];
  onSave: (shared: boolean) => void;
}) {
  const creating = !companyId;
  const [field, setField] = useState<Field>(
    creating ? "name" : "product.description",
  );
  const [candidate, setCandidate] = useState("");
  const [entity, setEntity] = useState(legal[0]?.id || "");
  const [visibility, setVisibility] = useState(creating ? "team" : "private");
  const action = useAction(),
    key = useRequestKey();
  const [observedAt] = useState(localNow);
  const choices =
    field === "stage.assessed_current"
      ? [
          "pre-seed",
          "seed",
          "pre-Series A",
          "Series A or later",
          "bootstrapped",
          "unknown",
        ]
      : field === "product.startup"
        ? ["supported", "contradicted"]
        : undefined;
  async function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const form = e.currentTarget;
    const values = new FormData(form);
    await action.run(
      async () => {
        const payload = {
          op: creating
            ? "create_company_from_source"
            : "record_company_evidence",
          ...(companyId ? { company_id: companyId } : {}),
          visibility,
          field,
          value: String(values.get("value")).trim(),
          source_url: String(values.get("source_url")).trim(),
          quote: values.get("quote"),
          reason: String(values.get("reason")).trim(),
          source_role: values.get("source_role"),
          observed_at: new Date(
            String(values.get("observed_at")),
          ).toISOString(),
          ...(field === "subtheme.relevance" && String(values.get("topic_sector") || "").trim()
            ? { topic_sector: String(values.get("topic_sector")).trim() }
            : {}),
          ...(values.get("published_on")
            ? { published_on: values.get("published_on") }
            : {}),
          ...(values.get("effective_on")
            ? { effective_on: values.get("effective_on") }
            : {}),
          ...(field === "legal.incorporation_date"
            ? entity
              ? { legal_entity_id: entity }
              : { legal_name: values.get("legal_name") }
            : {}),
        };
        const result = await invoke<Recorded>(ctx, "analyst-mutate", {
          ...payload,
          submission_key: key(payload),
        });
        if (creating) go("company", result.company_id);
        else {
          form.reset();
          onSave(visibility === "team");
        }
      },
      visibility === "private"
        ? "Private citation saved."
        : "Company evidence saved.",
    );
  }
  return (
    <form onSubmit={submit} className="small-form padded">
      {!creating && (
        <div className="fields">
          <label>
            Evidence field
            <select
              value={field}
              onChange={(e) => setField(e.target.value as Field)}
            >
              {Object.entries(fields).map(([key, title]) => (
                <option key={key} value={key}>
                  {title}
                </option>
              ))}
            </select>
          </label>
          <label>
            Evidence visibility
            <select
              value={visibility}
              onChange={(e) => setVisibility(e.target.value)}
            >
              <option value="private">Private journal · only me</option>
              <option value="team">
                Workspace research · visible to members
              </option>
            </select>
          </label>
        </div>
      )}
      <label>
        {creating
          ? "Company name"
          : field.endsWith(".country")
            ? "Country code (two letters)"
            : fields[field]}
        {choices ? (
          <select key={field} name="value">
            {choices.map((v) => (
              <option key={v}>{v}</option>
            ))}
          </select>
        ) : (
          <input
            key={field}
            required
            name="value"
            maxLength={creating ? 200 : 500}
            type={
              field === "website"
                ? "url"
                : field === "legal.incorporation_date"
                  ? "date"
                  : "text"
            }
            pattern={field.endsWith(".country") ? "[A-Z]{2}" : undefined}
            onBlur={creating ? (e) => setCandidate(e.target.value) : undefined}
          />
        )}
      </label>
      {field === "subtheme.relevance" && (
        <label>Sector shown alongside the research topic (if any)
          <input name="topic_sector" maxLength={100} />
        </label>
      )}
      {creating && <PossibleMatches ctx={ctx} name={candidate} />}
      {field === "legal.incorporation_date" && (
        <div className="fields">
          <label>
            Legal entity
            <select value={entity} onChange={(e) => setEntity(e.target.value)}>
              {legal.map((l) => (
                <option key={l.id} value={l.id}>
                  {l.legal_name} · {l.id.slice(0, 8)}
                </option>
              ))}
              <option value="">Distinct legal entity</option>
            </select>
          </label>
          {!entity && (
            <label>
              Registered legal name
              <input name="legal_name" required maxLength={200} />
            </label>
          )}
        </div>
      )}
      {field === "stage.assessed_current" && (
        <label>
          Stage assessed as of
          <input required type="date" name="effective_on" />
        </label>
      )}
      <div className="fields">
        <label>
          Source URL
          <input
            type="url"
            required
            name="source_url"
            maxLength={2000}
            placeholder="https://…"
          />
        </label>
        <label>
          Source role
          <select
            key={field === "legal.incorporation_date" ? "official" : "any"}
            name="source_role"
          >
            {(field === "legal.incorporation_date"
              ? ["official_record"]
              : [
                  "first_party",
                  "official_record",
                  "independent",
                  "syndicated",
                  "unknown",
                ]
            ).map((r) => (
              <option key={r} value={r}>
                {r.replaceAll("_", " ")}
              </option>
            ))}
          </select>
        </label>
      </div>
      <div className="fields">
        <label>
          Observed at (local time)
          <input
            required
            type="datetime-local"
            name="observed_at"
            defaultValue={observedAt}
          />
        </label>
        <label>
          Publication date (if known)
          <input type="date" name="published_on" />
        </label>
      </div>
      <label>
        Exact source quote
        <textarea required name="quote" maxLength={1200} rows={3} />
      </label>
      <label>
        Why this quote supports the fact
        <textarea
          required
          name="reason"
          minLength={3}
          maxLength={1000}
          rows={2}
        />
      </label>
      {creating && (
        <p>
          This creates a distinct company and shares the citation with your
          workspace.
        </p>
      )}
      <button disabled={action.busy}>
        {creating
          ? "Create distinct company"
          : visibility === "private"
            ? "Save private citation"
            : "Record shared evidence"}
      </button>
      <Feedback {...action} />
    </form>
  );
}

export function CreateCompany({ ctx }: { ctx: Context }) {
  const [open, setOpen] = useState(false);
  if (ctx.role === "viewer") return null;
  return (
    <details onToggle={(e) => setOpen(e.currentTarget.open)}>
      <summary>Add company from a source</summary>
      {open && <IntakeForm ctx={ctx} legal={[]} onSave={() => {}} />}
    </details>
  );
}

interface Entry {
  id: string;
  created_at: string;
  input: {
    field: Field;
    value: string;
    quote: string;
    source_url: string;
    observed_at: string;
    published_on?: string;
    reason: string;
  };
}
export function CompanyEvidenceIntake({
  ctx,
  id,
  legal,
  onSave,
}: {
  ctx: Context;
  id: string;
  legal: Legal[];
  onSave: () => void;
}) {
  const [page, setPage] = useState(0),
    [open, setOpen] = useState(false);
  const journal = useLoad(
    () =>
      rows<Entry>(
        table(ctx, "analyst_evidence_entries", "id,created_at,input")
          .eq("company_id", id)
          .eq("visibility", "private")
          .order("created_at", { ascending: false })
          .order("id")
          .range(page * size, (page + 1) * size),
      ),
    [ctx.workspace, id, page],
  );
  return (
    <>
      {ctx.role !== "viewer" && (
        <details onToggle={(e) => setOpen(e.currentTarget.open)}>
          <summary>Add cited evidence</summary>
          {open && (
            <IntakeForm
              ctx={ctx}
              companyId={id}
              legal={legal}
              onSave={(shared) => {
                setPage(0);
                journal.refresh();
                if (shared) onSave();
              }}
            />
          )}
        </details>
      )}
      <details>
        <summary>My private evidence journal</summary>
        <Load state={journal}>
          {(entries) => (
            <>
              {entries.length === 0 && (
                <p>No private citations for this company.</p>
              )}
              {entries.slice(0, size).map(({ id, input }) => (
                <article className="source" key={id}>
                  <strong>
                    {fields[input.field]} · {input.value}
                  </strong>
                  <blockquote>{input.quote}</blockquote>
                  <p>{input.reason}</p>
                  <small>
                    Observed {when(input.observed_at)}
                    {input.published_on && " · published " + input.published_on}
                  </small>
                  <p>
                    <a
                      href={safeUrl(input.source_url)}
                      target="_blank"
                      rel="noreferrer"
                    >
                      Open cited source
                    </a>
                  </p>
                </article>
              ))}
              <Pager page={page} set={setPage} more={entries.length > size} />
            </>
          )}
        </Load>
      </details>
    </>
  );
}
