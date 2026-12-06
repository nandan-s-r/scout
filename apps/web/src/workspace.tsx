import { downloadText } from "./exports";
import { LiteratureIntegration } from "./literature";
import { WeeklyOperations } from "./weekly-operations";
import { WorkerNodes } from "./worker-nodes";
import { useEffect, useState } from "react";
import { Copy, Download, Plus } from "lucide-react";
import {
  type Context,
  type Company,
  type Claim,
  type List,
  type Person,
  type Draft,
  claimFields,
  go,
  human,
  invoke,
  link,
  rows,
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

export function Shortlists({ ctx }: { ctx: Context }) {
  const [p, setP] = useState(0),
    [chosen, choose] = useState("");
  const lists = useLoad(
    () =>
      rows<List>(
        table(ctx, "shortlists", "id,name,visibility,owner_id")
          .order("created_at", { ascending: false })
          .order("id")
          .range(p * size, (p + 1) * size),
      ),
    [ctx.workspace, p],
  );
  const a = useAction();
  return (
    <>
      <Header
        section="Research library"
        title="Shortlists"
        sub="Organize companies into private or team research lists."
      />
      {ctx.role !== "viewer" && (
        <Panel title="Create shortlist">
          <form
            className="row-form"
            onSubmit={(e) => {
              e.preventDefault();
              const form = e.currentTarget,
                f = new FormData(form);
              void a.run(async () => {
                await invoke(ctx, "analyst-mutate", {
                  op: "create_shortlist",
                  name: String(f.get("name")).trim(),
                  visibility: f.get("visibility"),
                });
                form.reset();
                setP(0);
                lists.refresh();
              }, "Shortlist created.");
            }}
          >
            <label>
              List name
              <input
                name="name"
                required
                maxLength={100}
                placeholder="e.g. Photonics pipeline"
              />
            </label>
            <label>
              Visibility
              <select name="visibility">
                <option value="private">Private</option>
                <option value="team">Team</option>
              </select>
            </label>
            <button className="primary" disabled={a.busy}>
              <Plus size={14} /> Create list
            </button>
          </form>
          <Feedback {...a} />
        </Panel>
      )}
      <Panel title="Your workspace lists">
        <Load state={lists}>
          {(items) => (
            <>
              {items.length ? (
                items.slice(0, size).map((l) => (
                  <div className="list-row" key={l.id}>
                    <button
                      className="plain-link"
                      aria-expanded={chosen === l.id}
                      onClick={() => choose(chosen === l.id ? "" : l.id)}
                    >
                      {l.name}
                    </button>
                    <Badge value={l.visibility} />
                    {chosen === l.id && <ListMembers ctx={ctx} list={l} />}
                  </div>
                ))
              ) : (
                <Empty>No shortlists are visible yet.</Empty>
              )}
              <Pager page={p} set={setP} more={items.length > size} />
            </>
          )}
        </Load>
      </Panel>
    </>
  );
}
function ListMembers({ ctx, list }: { ctx: Context; list: List }) {
  const [p, setP] = useState(0);
  const members = useLoad(
    () =>
      rows<{ company_id: string; companies: Company | null }>(
        table(ctx, "shortlist_members", "company_id,companies(id,display_name)")
          .eq("shortlist_id", list.id)
          .order("added_at", { ascending: false })
          .order("company_id")
          .range(p * size, (p + 1) * size),
      ),
    [ctx.workspace, list.id, p],
  );
  const a = useAction();
  return (
    <div className="list-contents">
      <Load state={members}>
        {(items) => (
          <>
            {items.length ? (
              items.slice(0, size).map((m) => (
                <div className="line" key={m.company_id}>
                  <a href={link("company", m.company_id)}>
                    {m.companies?.display_name || "Open company"}
                  </a>
                  {list.owner_id === ctx.user && ctx.role !== "viewer" && (
                    <button
                      disabled={a.busy}
                      onClick={() =>
                        a.run(async () => {
                          await invoke(ctx, "analyst-mutate", {
                            op: "set_shortlist_member",
                            shortlist_id: list.id,
                            company_id: m.company_id,
                            included: false,
                          });
                          members.refresh();
                        })
                      }
                    >
                      Remove
                    </button>
                  )}
                </div>
              ))
            ) : (
              <Empty>Add companies from their profile pages.</Empty>
            )}
            <Pager page={p} set={setP} more={items.length > size} />
          </>
        )}
      </Load>
      <Feedback error={a.error} />
    </div>
  );
}
interface Sender {
  id: string;
  sender_name: string;
  title: string;
  signature: string;
}
function Compose({ ctx, refresh }: { ctx: Context; refresh: () => void }) {
  const [recipient, setRecipient] = useState(""),
    [term, setTerm] = useState(""),
    [find, setFind] = useState(""),
    [ids, setIds] = useState<string[]>([]);
  const [evPage, setEvPage] = useState(0),
    [personPage, setPersonPage] = useState(0);
  const people = useLoad(() => {
    let q = table(ctx, "people", "id,display_name");
    if (find) q = q.ilike("display_name", "%" + find + "%");
    return rows<Person>(
      q
        .order("display_name")
        .order("id")
        .range(personPage * size, (personPage + 1) * size),
    );
  }, [ctx.workspace, find, personPage]);
  const senders = useLoad(
    () =>
      rows<Sender>(
        table(ctx, "sender_profiles", "id,sender_name,title,signature")
          .order("sender_name")
          .limit(100),
      ),
    [ctx.workspace],
  );
  const evidence = useLoad(async () => {
    if (!recipient) return [];
    const roles = await rows<{ company_id: string }>(
      table(ctx, "company_person_roles", "company_id")
        .eq("person_id", recipient)
        .limit(100),
    );
    const linked = [...new Set(roles.map((r) => r.company_id))];
    let q = table(ctx, "claims", claimFields).in("status", [
      "analyst_confirmed",
      "excerpt_grounded",
    ]);
    q = linked.length
      ? q.or(
          "and(subject_type.eq.person,subject_id.eq." +
            recipient +
            "),and(subject_type.eq.company,subject_id.in.(" +
            linked.join(",") +
            "))",
        )
      : q.eq("subject_type", "person").eq("subject_id", recipient);
    return rows<Claim>(
      q
        .order("created_at", { ascending: false })
        .order("id")
        .range(evPage * size, (evPage + 1) * size),
    );
  }, [ctx.workspace, recipient, evPage]);
  const a = useAction(),
    key = useRequestKey();
  return (
    <Panel title="New outreach draft">
      <div className="form-pad">
        <form
          className="searchline"
          onSubmit={(e) => {
            e.preventDefault();
            setFind(term.trim());
            setPersonPage(0);
          }}
        >
          <input
            aria-label="Find recipient"
            placeholder="Find a professional by name"
            value={term}
            onChange={(e) => setTerm(e.target.value)}
          />
          <button>Find</button>
        </form>
        <form
          className="small-form"
          onSubmit={(e) => {
            e.preventDefault();
            const f = new FormData(e.currentTarget);
            const body = {
              schema_version: "1.0",
              recipient_person_id: recipient,
              goal: String(f.get("goal")).trim(),
              evidence_claim_ids: ids,
              format: String(f.get("format")),
              sender_profile_id: f.get("sender") || null,
              relationship_context:
                String(f.get("context") || "").trim() || null,
              tone: String(f.get("tone") || "").trim() || null,
              max_words: Number(f.get("words")) || null,
            };
            void a.run(async () => {
              const r = await invoke<{ draft_id: string }>(
                ctx,
                "draft-request",
                { ...body, idempotency_key: key(body) },
              );
              refresh();
              go("draft", r.draft_id);
            });
          }}
        >
          <Load state={people}>
            {(items) => (
              <>
                <label>
                  Confirmed recipient
                  <select
                    required
                    value={recipient}
                    onChange={(e) => {
                      setRecipient(e.target.value);
                      setIds([]);
                      setEvPage(0);
                    }}
                  >
                    <option value="">Choose a professional</option>
                    {items.slice(0, size).map((r) => (
                      <option key={r.id} value={r.id}>
                        {r.display_name} · {r.id.slice(0, 8)}
                      </option>
                    ))}
                  </select>
                </label>
                <Pager
                  page={personPage}
                  set={(p) => {
                    setRecipient("");
                    setIds([]);
                    setPersonPage(p);
                  }}
                  more={items.length > size}
                />
              </>
            )}
          </Load>
          <label>
            Message goal
            <textarea
              name="goal"
              minLength={5}
              maxLength={500}
              required
              placeholder="What would you like the recipient to do?"
            />
          </label>
          <div className="fields">
            <label>
              Channel
              <select name="format">
                <option value="email">Email</option>
                <option value="linkedin_message">LinkedIn message</option>
                <option value="short_note">Short note</option>
              </select>
            </label>
            <Load state={senders}>
              {(s) => (
                <label>
                  Sender profile
                  <select name="sender">
                    <option value="">Add sender later</option>
                    {s.map((x) => (
                      <option key={x.id} value={x.id}>
                        {x.sender_name}
                      </option>
                    ))}
                  </select>
                </label>
              )}
            </Load>
          </div>
          <div className="fields">
            <label>
              Tone <span className="optional">optional</span>
              <select name="tone">
                <option value="">Default</option>
                <option>Formal</option>
                <option>Professional</option>
                <option>Conversational</option>
              </select>
            </label>
            <label>
              Word limit <span className="optional">optional</span>
              <input name="words" type="number" min={30} max={400} />
            </label>
          </div>
          <label>
            Relationship context <span className="optional">optional</span>
            <input name="context" maxLength={1000} />
          </label>
          {recipient && (
            <fieldset>
              <legend>Supporting evidence</legend>
              <Load state={evidence}>
                {(items) => (
                  <>
                    {items.length ? (
                      items.slice(0, size).map((c) => (
                        <label className="checkline" key={c.id}>
                          <input
                            type="checkbox"
                            checked={ids.includes(c.id)}
                            disabled={!ids.includes(c.id) && ids.length >= 20}
                            onChange={(e) =>
                              setIds(
                                e.target.checked
                                  ? [...ids, c.id]
                                  : ids.filter((i) => i !== c.id),
                              )
                            }
                          />
                          <span>
                            {human(c.field_path)} · {showValue(c.value)}
                          </span>
                        </label>
                      ))
                    ) : (
                      <Empty>
                        No grounded evidence linked to this recipient.
                      </Empty>
                    )}
                    <Pager
                      page={evPage}
                      set={setEvPage}
                      more={items.length > size}
                    />
                  </>
                )}
              </Load>
            </fieldset>
          )}
          <button
            className="primary"
            disabled={a.busy || !recipient || !ids.length}
          >
            Create draft
          </button>
          <Feedback {...a} />
        </form>
      </div>
    </Panel>
  );
}
export function Drafts({ ctx }: { ctx: Context }) {
  const [p, setP] = useState(0),
    [compose, setCompose] = useState(false);
  const drafts = useLoad(
    () =>
      rows<Draft>(
        table(
          ctx,
          "drafts",
          "id,recipient_person_id,goal,format,state,current_revision,created_at",
        )
          .order("created_at", { ascending: false })
          .order("id")
          .range(p * size, (p + 1) * size),
      ),
    [ctx.workspace, p],
  );
  return (
    <>
      <Header
        section="Outreach"
        title="Outreach drafts"
        sub="Prepare evidence-backed correspondence for manual review and export."
      >
        {ctx.role !== "viewer" && (
          <button className="primary" onClick={() => setCompose(!compose)}>
            {compose ? "Close composer" : "New draft"}
          </button>
        )}
      </Header>
      {compose && <Compose ctx={ctx} refresh={drafts.refresh} />}
      <Panel title="Saved drafts">
        <Load state={drafts}>
          {(items) => (
            <>
              {items.length ? (
                <ResultTable
                  head={["Message goal", "Format", "State", "Revision"]}
                >
                  {items.slice(0, size).map((d) => (
                    <tr key={d.id}>
                      <td>
                        <a href={link("draft", d.id)}>{d.goal}</a>
                      </td>
                      <td>{human(d.format)}</td>
                      <td>
                        <Badge value={d.state} />
                      </td>
                      <td>{d.current_revision}</td>
                    </tr>
                  ))}
                </ResultTable>
              ) : (
                <Empty>No saved outreach drafts.</Empty>
              )}
              <Pager page={p} set={setP} more={items.length > size} />
            </>
          )}
        </Load>
      </Panel>
      {ctx.role !== "viewer" && (
        <SenderProfile
          ctx={ctx}
          saved={() => {
            setCompose(false);
          }}
        />
      )}
    </>
  );
}
function SenderProfile({ ctx, saved }: { ctx: Context; saved: () => void }) {
  const a = useAction();
  return (
    <details className="panel">
      <summary className="padded">Set up sender profile</summary>
      <form
        className="form-pad"
        onSubmit={(e) => {
          e.preventDefault();
          const f = new FormData(e.currentTarget);
          void a.run(async () => {
            await invoke(ctx, "analyst-mutate", {
              op: "save_sender",
              sender_name: f.get("sender"),
              title: f.get("title"),
              signature: f.get("signature"),
            });
            saved();
          }, "Sender profile saved.");
        }}
      >
        <div className="fields">
          <label>
            Sender name
            <input name="sender" required maxLength={120} />
          </label>
          <label>
            Title
            <input name="title" required maxLength={120} />
          </label>
        </div>
        <label>
          Signature
          <textarea name="signature" required maxLength={500} />
        </label>
        <button disabled={a.busy}>Save sender</button>
        <Feedback {...a} />
      </form>
    </details>
  );
}
interface Revision {
  revision: number;
  body: string;
  evidence_claim_ids: string[];
}
export function DraftDetails({ ctx, id }: { ctx: Context; id: string }) {
  const [p, setP] = useState(0);
  const s = useLoad(async () => {
    const [drafts, revisions, senders] = await Promise.all([
      rows<Draft>(
        table(
          ctx,
          "drafts",
          "id,recipient_person_id,goal,format,state,current_revision,created_at",
        )
          .eq("id", id)
          .limit(1),
      ),
      rows<Revision>(
        table(ctx, "draft_revisions", "revision,body,evidence_claim_ids")
          .eq("draft_id", id)
          .order("revision", { ascending: false })
          .range(p * size, (p + 1) * size),
      ),
      rows<Sender>(
        table(ctx, "sender_profiles", "id,sender_name,title,signature")
          .order("sender_name")
          .limit(100),
      ),
    ]);
    return { d: drafts[0], revisions, senders };
  }, [ctx.workspace, id, p]);
  const a = useAction();
  const pending = s.data?.d?.state === "requested";
  useEffect(() => {
    if (!pending) return;
    const timer = setInterval(s.refresh, 8000);
    return () => clearInterval(timer);
  }, [pending, s.refresh]);
  return (
    <>
      <a className="backlink" href={link("drafts")}>
        ← Outreach drafts
      </a>
      <Load state={s}>
        {({ d, revisions, senders }) =>
          !d ? (
            <Empty>Draft unavailable in this workspace.</Empty>
          ) : (
            <>
              <Header
                section="Draft workspace"
                title={d.goal}
                sub={human(d.format)}
              >
                <Badge value={d.state} />
              </Header>
              <Feedback {...a} />
              <Panel title="Draft revisions">
                {revisions.slice(0, size).map((r) => (
                  <div className="form-pad" key={r.revision}>
                    <div className="line">
                      <h3>Revision {r.revision}</h3>
                      <div className="buttons">
                        <button
                          onClick={() =>
                            a.run(
                              async () => {
                                const saved = await invoke<{body:string}>(ctx,"research-export",
                                  {kind:"draft",draft_id:d.id,revision:r.revision});
                                await navigator.clipboard.writeText(saved.body);
                              },
                              "Draft copied.",
                            )
                          }
                        >
                          <Copy size={14} /> Copy
                        </button>
                        <button
                          disabled={a.busy}
                          onClick={() => a.run(async () => {
                            const saved = await invoke<{body:string}>(ctx,"research-export",
                              {kind:"draft",draft_id:d.id,revision:r.revision});
                            downloadText(saved.body, "text/plain", "scout-draft-r" + r.revision + ".txt");
                          })}
                        >
                          <Download size={14} /> Export
                        </button>
                      </div>
                    </div>
                    {r.revision === d.current_revision &&
                    d.state !== "archived" &&
                    ctx.role !== "viewer" ? (
                      <form
                        className="small-form"
                        onSubmit={(e) => {
                          e.preventDefault();
                          const f = new FormData(e.currentTarget);
                          void a.run(async () => {
                            await invoke(ctx, "analyst-mutate", {
                              op: "revise_draft",
                              draft_id: id,
                              expected_revision: r.revision,
                              body: f.get("body"),
                              ...(f.get("sender")
                                ? { sender_profile_id: f.get("sender") }
                                : {}),
                            });
                            s.refresh();
                          }, "Revision saved.");
                        }}
                      >
                        <label>
                          Draft text
                          <textarea
                            name="body"
                            defaultValue={r.body}
                            required
                            rows={8}
                          />
                        </label>
                        {d.state === "needs_context" && (
                          <label>
                            Sender profile
                            <select name="sender">
                              <option value="">Keep current sender</option>
                              {senders.map((v) => (
                                <option value={v.id} key={v.id}>
                                  {v.sender_name}
                                </option>
                              ))}
                            </select>
                          </label>
                        )}
                        <div className="buttons">
                          <button disabled={a.busy}>Save revision</button>
                          {["review_required", "edited"].includes(d.state) && (
                            <button
                              type="button"
                              disabled={a.busy}
                              onClick={() =>
                                a.run(async () => {
                                  await invoke(ctx, "analyst-mutate", {
                                    op: "review_draft",
                                    draft_id: id,
                                    expected_revision: r.revision,
                                  });
                                  s.refresh();
                                })
                              }
                            >
                              Mark reviewed
                            </button>
                          )}
                          <button
                            type="button"
                            disabled={a.busy}
                            onClick={() =>
                              a.run(async () => {
                                await invoke(ctx, "analyst-mutate", {
                                  op: "archive_draft",
                                  draft_id: id,
                                  expected_revision: r.revision,
                                });
                                s.refresh();
                              })
                            }
                          >
                            Archive
                          </button>
                        </div>
                      </form>
                    ) : (
                      <p className="draft-text">{r.body}</p>
                    )}
                    <DraftEvidence ctx={ctx} ids={r.evidence_claim_ids} />
                  </div>
                ))}
                {!revisions.length && (
                  <Empty>
                    {pending
                      ? "Queued for the worker. This page updates when the draft is ready."
                      : "No draft revisions available."}
                  </Empty>
                )}
                <Pager page={p} set={setP} more={revisions.length > size} />
              </Panel>
            </>
          )
        }
      </Load>
    </>
  );
}
function DraftEvidence({ ctx, ids }: { ctx: Context; ids: string[] }) {
  const s = useLoad(
    () =>
      ids?.length
        ? rows<Claim>(table(ctx, "claims", claimFields).in("id", ids).limit(20))
        : Promise.resolve([]),
    [ctx.workspace, ids.join(",")],
  );
  return (
    <details>
      <summary>Supporting facts ({ids.length})</summary>
      <Load state={s}>
        {(claims) =>
          claims.map((c) => (
            <p key={c.id}>
              {human(c.field_path)} · {showValue(c.value)}
            </p>
          ))
        }
      </Load>
    </details>
  );
}
type Column = { field: string; name: string };
function DataPanel({
  ctx,
  title,
  relation,
  fields,
  sort,
}: {
  ctx: Context;
  title: string;
  relation: string;
  fields: Column[];
  sort: string;
}) {
  const [p, setP] = useState(0);
  const state = useLoad(
    () =>
      rows<Record<string, unknown>>(
        table(ctx, relation, fields.map((c) => c.field).join(","))
          .order(sort, { ascending: false })
          .range(p * size, (p + 1) * size),
      ),
    [ctx.workspace, p, relation],
  );
  return (
    <Panel title={title}>
      <Load state={state}>
        {(items) => (
          <>
            {items.length ? (
              <ResultTable head={fields.map((f) => f.name)}>
                {items.slice(0, size).map((r, i) => (
                  <tr key={i}>
                    {fields.map((f) => (
                      <td key={f.field}>
                        {f.field.endsWith("_at")
                          ? when(r[f.field] as string)
                          : showValue(r[f.field])}
                      </td>
                    ))}
                  </tr>
                ))}
              </ResultTable>
            ) : (
              <Empty>No {title.toLowerCase()} records available.</Empty>
            )}
            <Pager page={p} set={setP} more={items.length > size} />
          </>
        )}
      </Load>
    </Panel>
  );
}
const cols = (pairs: string[][]) =>
  pairs.map(([field, name]) => ({ field, name }));
export function Operations({ ctx }: { ctx: Context }) {
  return (
    <>
      <Header
        section="Workspace administration"
        title="Operations"
        sub="Inspect source access, worker heartbeats and quota windows."
      />
      <LiteratureIntegration key={"literature:" + ctx.workspace} ctx={ctx} />
      {ctx.role !== "viewer" && <WeeklyOperations key={ctx.workspace} ctx={ctx} />}
      <WorkerNodes key={ctx.workspace} ctx={ctx} />
      <DataPanel
        ctx={ctx}
        title="Source registry"
        relation="sources"
        sort="id"
        fields={cols([
          ["id", "Source"],
          ["source_family", "Family"],
          ["readiness", "Policy / adapter"],
          ["permitted_retention", "Retention"],
          ["last_attempt_at", "Last attempt"],
          ["last_success_at", "Last success"],
          ["error_state", "Error"],
        ])}
      />
      <DataPanel
        ctx={ctx}
        title="Quota windows"
        relation="usage_budget_windows"
        sort="window_start"
        fields={cols([
          ["provider", "Provider"],
          ["resource", "Resource"],
          ["cap_units", "Cap"],
          ["reserved_units", "Reserved"],
          ["used_units", "Used"],
          ["window_end", "Window ends"],
        ])}
      />
      <DataPanel
        ctx={ctx}
        title="Mandate versions"
        relation="mandate_versions"
        sort="created_at"
        fields={cols([
          ["geography", "Geography"],
          ["max_incorporation_age_years", "Maximum age"],
          ["stages", "Stages"],
          ["is_current", "Current"],
        ])}
      />
      {ctx.role === "admin" && (
        <>
          <DataPanel ctx={ctx} title="Encrypted database backup" relation="workspace_backup_status"
            sort="completed_at" fields={cols([["completed_at", "Last successful backup"], ["archive_sha256", "Archive SHA-256"]])} />
          <Admin ctx={ctx} />
          <AdminAudit ctx={ctx} />
        </>
      )}
    </>
  );
}
function Admin({ ctx }: { ctx: Context }) {
  const members = useLoad(
    () =>
      invoke<{ members: { user_id: string; role: string; status: string }[] }>(
        ctx,
        "membership-admin",
        { op: "list_members" },
      ),
    [ctx.workspace],
  );
  const a = useAction();
  return (
    <Panel title="Workspace members">
      <Load state={members}>
        {({ members }) => (
          <ResultTable head={["User ID", "Role", "Status"]}>
            {members.map((m) => (
              <tr key={m.user_id}>
                <td>{m.user_id}</td>
                <td>{m.role}</td>
                <td>
                  <Badge value={m.status} />
                </td>
              </tr>
            ))}
          </ResultTable>
        )}
      </Load>
      <form
        className="row-form"
        onSubmit={(e) => {
          e.preventDefault();
          const f = new FormData(e.currentTarget);
          void a.run(async () => {
            await invoke(ctx, "membership-admin", {
              op: "set_member",
              member_id: f.get("member"),
              role: f.get("role"),
              status: f.get("status"),
            });
            members.refresh();
          }, "Membership updated.");
        }}
      >
        <label>
          Provisioned user ID
          <input name="member" required pattern="[0-9a-fA-F-]{36}" />
        </label>
        <label>
          Role
          <select name="role">
            {["viewer", "analyst", "admin"].map((x) => (
              <option key={x}>{x}</option>
            ))}
          </select>
        </label>
        <label>
          Status
          <select name="status">
            <option>active</option>
            <option>revoked</option>
          </select>
        </label>
        <button disabled={a.busy}>Save membership</button>
      </form>
      <Feedback {...a} />
    </Panel>
  );
}

function AdminAudit({ ctx }: { ctx: Context }) {
  const [cursors, setCursors] = useState<string[]>([]);
  const before = cursors.at(-1);
  const records = useLoad(
    () =>
      invoke<{
        events: { cursor: string; action: string; created_at: string }[];
      }>(ctx, "membership-admin", {
        op: "list_audit",
        ...(before ? { before } : {}),
      }),
    [ctx.workspace, before],
  );
  return (
    <Panel title="Administrative audit log">
      <Load state={records}>
        {({ events }) => (
          <>
            {events.length ? (
              <ResultTable head={["Action", "Time"]}>
                {events.slice(0, size).map((x) => (
                  <tr key={x.cursor}>
                    <td>{human(x.action)}</td>
                    <td>{when(x.created_at)}</td>
                  </tr>
                ))}
              </ResultTable>
            ) : (
              <Empty>
                No membership or worker administration events recorded.
              </Empty>
            )}
            <Pager
              page={cursors.length}
              more={events.length > size}
              set={(page) =>
                setCursors(
                  page < cursors.length
                    ? cursors.slice(0, -1)
                    : [...cursors, events[size - 1].cursor],
                )
              }
            />
          </>
        )}
      </Load>
    </Panel>
  );
}
