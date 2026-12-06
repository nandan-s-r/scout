import { useState } from "react";
import {
  human,
  invoke,
  rows,
  safeUrl,
  size,
  table,
  useAction,
  useLoad,
  useRequestKey,
  when,
  type Context,
} from "./data";
import { Badge, Empty, Feedback, Load, Pager, Panel } from "./ui";

const categories = {
  employment: "Employment",
  education: "Education",
  prior_venture: "Prior venture",
  publication: "Publication",
  patent: "Patent record",
  technical_work: "Technical work",
  professional_page: "Professional page",
  published_work_email: "Published professional email",
  company_inbox: "Published company inbox",
};
type Entry = {
  id: string;
  category: keyof typeof categories;
  detail: string;
  status: string;
  company_name: string;
  started_on: string | null;
  ended_on: string | null;
  quote: string;
  canonical_url: string;
  retrieved_at: string;
};
type RoleOption = { id: string; companies: { display_name: string } | null };
const localTime = () => {
  const now = new Date();
  return new Date(now.valueOf() - now.getTimezoneOffset() * 60000)
    .toISOString()
    .slice(0, 16);
};

export function ProfessionalEvidence({
  ctx,
  person,
  roles,
}: {
  ctx: Context;
  person: string;
  roles: RoleOption[];
}) {
  const [page, setPage] = useState(0);
  const [editing, setEditing] = useState(false);
  const action = useAction();
  const key = useRequestKey();
  const entries = useLoad(
    () =>
      rows<Entry>(
        table(
          ctx,
          "professional_timeline",
          "id,category,detail,status,company_name,started_on,ended_on,quote,canonical_url,retrieved_at",
        )
          .eq("person_id", person)
          .order("started_on", { ascending: false, nullsFirst: false })
          .order("retrieved_at", { ascending: false })
          .order("id")
          .range(page * size, (page + 1) * size),
      ),
    [ctx.workspace, person, page],
  );
  return (
    <Panel title="Professional evidence and published contacts">
      <Load state={entries}>
        {(items) => (
          <>
            {!items.length && (
              <Empty>
                No sourced professional history or published business contact
                has been recorded.
              </Empty>
            )}
            {items.slice(0, size).map((entry) => (
              <details className="padded" key={entry.id}>
                <summary>
                  {categories[entry.category]} · {entry.detail}
                </summary>
                <p>
                  {entry.company_name} · <Badge value={entry.status} />{" "}
                  {entry.started_on && (
                    <span>
                      {" "}
                      · {entry.started_on}
                      {entry.ended_on && " to " + entry.ended_on}
                    </span>
                  )}
                </p>
                <blockquote>{entry.quote}</blockquote>
                {safeUrl(entry.canonical_url) && (
                  <a
                    href={safeUrl(entry.canonical_url)!}
                    target="_blank"
                    rel="noreferrer"
                  >
                    Open source
                  </a>
                )}
                <small> · Observed {when(entry.retrieved_at)}</small>
              </details>
            ))}
            <Pager page={page} set={setPage} more={items.length > size} />
          </>
        )}
      </Load>
      {ctx.role !== "viewer" && roles.length > 0 && (
        <>
          <button onClick={() => setEditing(!editing)}>
            {editing ? "Close form" : "Add professional evidence"}
          </button>
          {editing && (
            <form
              className="small-form"
              onSubmit={(e) => {
                e.preventDefault();
                const f = new FormData(e.currentTarget);
                const body: Record<string, unknown> = {
                  op: "record_professional",
                  person_id: person,
                  role_id: f.get("role_id"),
                  category: f.get("category"),
                  detail: f.get("detail"),
                  quote: f.get("quote"),
                  source_url: f.get("source_url"),
                  source_role: f.get("source_role"),
                  observed_at: new Date(
                    String(f.get("observed_at")),
                  ).toISOString(),
                  reason: f.get("reason"),
                };
                for (const name of ["started_on", "ended_on", "published_on"])
                  if (f.get(name)) body[name] = f.get(name);
                void action.run(async () => {
                  await invoke(ctx, "analyst-mutate", {
                    ...body,
                    idempotency_key: key(body),
                  });
                  setEditing(false);
                  setPage(0);
                  entries.refresh();
                }, "Evidence added to the workspace.");
              }}
            >
              <label>
                Linked company role
                <select name="role_id" required>
                  {roles.map((r) => (
                    <option key={r.id} value={r.id}>
                      {r.companies?.display_name || r.id}
                    </option>
                  ))}
                </select>
              </label>
              <label>
                Record type
                <select name="category">
                  {Object.entries(categories).map(([v, t]) => (
                    <option key={v} value={v}>
                      {t}
                    </option>
                  ))}
                </select>
              </label>
              <label>
                Published detail
                <input name="detail" required maxLength={400} />
              </label>
              <label>
                Public source URL
                <input name="source_url" type="url" required maxLength={2000} />
              </label>
              <label>
                Exact quote containing the detail
                <textarea name="quote" required maxLength={1200} />
              </label>
              <label>
                Source role
                <select name="source_role">
                  {[
                    "first_party",
                    "official_record",
                    "independent",
                    "syndicated",
                    "unknown",
                  ].map((s) => (
                    <option key={s} value={s}>
                      {human(s)}
                    </option>
                  ))}
                </select>
              </label>
              <label>
                Observed at
                <input
                  name="observed_at"
                  type="datetime-local"
                  required
                  defaultValue={localTime()}
                />
              </label>
              <label>
                Publication date (optional)
                <input name="published_on" type="date" />
              </label>
              <label>
                Start date (optional)
                <input name="started_on" type="date" />
              </label>
              <label>
                End date (optional)
                <input name="ended_on" type="date" />
              </label>
              <label>
                How the source links this detail to the selected role
                <textarea
                  name="reason"
                  required
                  minLength={3}
                  maxLength={1000}
                />
              </label>
              <button disabled={action.busy}>Save workspace evidence</button>
            </form>
          )}
        </>
      )}
      <Feedback {...action} />
    </Panel>
  );
}
