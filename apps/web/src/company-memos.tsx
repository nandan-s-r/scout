import { useEffect, useId, useRef, useState } from "react";
import {
  AnalystRequestError,
  human,
  invoke,
  safeUrl,
  showValue,
  useAction,
  useLoad,
  useRequestKey,
  when,
  type Context,
} from "./data";
import { downloadText } from "./exports";
import { Empty, Feedback, Load, Pager, Panel, ResultTable } from "./ui";

const template = {
  company_product: "Company and product",
  mandate_fit: "Mandate fit",
  team: "Team",
  technology: "Technology",
  market_competition: "Market and competition",
  traction: "Traction",
  funding: "Funding",
  risks: "Risks",
  diligence_questions: "Diligence questions",
  recommendation: "Analyst recommendation",
};
type Section = keyof typeof template;
const sections = Object.keys(template) as Section[];
type DraftText = Partial<Record<Section, string>>;
type Cursor = { created_at: string; id: string };
type Fact = {
  claim_id: string;
  available: boolean;
  field_path: string | null;
  value: unknown;
  status: string | null;
  quote: string | null;
  source_url: string | null;
  published_at: string | null;
  retrieved_at: string | null;
};
type Summary = { id: string; title: string; version: number; updated_at: string };
type Memo = Summary & {
  company_id: string;
  latest_version: number;
  template_version: number;
  sections: DraftText;
  facts: Fact[];
};
type Opened = {
  memo: Memo;
  history: { version: number; updated_at: string }[];
  next_history_before_version: number | null;
};
type Props = { ctx: Context; company: string; name: string };

function memoRequest<T>(ctx: Context, company: string, op: string, args: Record<string, unknown> = {}) {
  return invoke<T>(ctx, "company-memos", { op, company_id: company, ...args });
}

function usePages<T>() {
  const [trail, setTrail] = useState<(T | null)[]>([null]);
  function move(page: number, next: T | null) {
    setTrail((current) =>
      page < current.length ? current.slice(0, page + 1) : next !== null ? [...current, next] : current,
    );
  }
  return { cursor: trail[trail.length - 1], page: trail.length - 1, reset: () => setTrail([null]), move };
}

const cite = (id: string) => "[[" + id + "]]";
function numbered(text: string, facts: Fact[]) {
  return text.replace(
    /\[\[([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\]\]/gi,
    (_, id: string) => {
      const pos = facts.findIndex((f) => f.claim_id === id.toLowerCase());
      return pos < 0 ? "[citation unavailable]" : "[" + (pos + 1) + "]";
    },
  );
}

function CitedCommentary({ text, facts }: { text: string; facts: Fact[] }) {
  const parts = text.split(/(\[\[[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\]\])/gi);
  return (
    <p className="draft-text">
      {parts.map((part, index) => {
        if (index % 2 === 0) return part;
        const id = part.slice(2, -2).toLowerCase();
        const position = facts.findIndex((f) => f.claim_id === id);
        if (position === -1) return "[citation unavailable]";
        return (
          <button
            type="button"
            key={index}
            className="memo-reference"
            aria-label={"Read citation " + (position + 1)}
            onClick={() => document.getElementById("memo-proof-" + id)?.focus()}
          >
            [{position + 1}]
          </button>
        );
      })}
    </p>
  );
}

function factLines(f: Fact) {
  if (!f.available) return ["Citation unavailable"];
  return [
    human(f.field_path || "Claim") + " · " + showValue(f.value),
    f.status && human(f.status),
    f.quote,
    f.source_url && safeUrl(f.source_url),
    f.published_at && "Published " + f.published_at,
    f.retrieved_at && "Retrieved " + f.retrieved_at,
  ].filter(Boolean);
}

function memoText(name: string, m: Memo) {
  const lines = [
    m.title,
    name,
    "Private investment memo · Revision " + m.version + " · " + m.updated_at,
    "",
    "Analyst interpretation",
  ];
  for (const key of sections) {
    if (m.sections[key]) lines.push("", template[key], numbered(m.sections[key]!, m.facts));
  }
  lines.push("", "Evidence appendix");
  m.facts.forEach((f, i) =>
    lines.push("", "[" + (i + 1) + "] " + factLines(f).join("\n"), "Claim " + f.claim_id),
  );
  if (!m.facts.length) lines.push("No claims cited.");
  return lines.join("\n") + "\n";
}

function MemoEvidencePicker({
  ctx,
  company,
  selected,
  add,
}: Omit<Props, "name"> & { selected: Fact[]; add: (f: Fact) => void }) {
  const [open, setOpen] = useState(false);
  const [filter, setFilter] = useState("");
  const [query, setQuery] = useState("");
  const pages = usePages<Cursor>();
  const choices = useLoad(
    async () =>
      open
        ? memoRequest<{ facts: Fact[]; next_cursor: Cursor | null }>(ctx, company, "evidence", {
            ...(query ? { query } : {}),
            ...(pages.cursor ? { cursor: pages.cursor } : {}),
          })
        : { facts: [], next_cursor: null },
    [ctx.workspace, ctx.user, company, open, query, pages.cursor],
  );
  return (
    <details onToggle={(e) => setOpen(e.currentTarget.open)}>
      <summary>Choose cited evidence</summary>
      <label>
        Find evidence field
        <input
          type="search"
          value={filter}
          maxLength={100}
          onChange={(e) => setFilter(e.target.value)}
          onKeyDown={(e) => {
            if (e.key === "Enter") {
              e.preventDefault();
              pages.reset();
              setQuery(filter.trim());
            }
          }}
        />
      </label>
      <button
        type="button"
        onClick={() => {
          pages.reset();
          setQuery(filter.trim());
        }}
      >
        Filter evidence fields
      </button>
      <Load state={choices}>
        {(data) => (
          <>
            {!data.facts.length && <p>No available claims match.</p>}
            {data.facts.map((f) => (
              <article key={f.claim_id} className="note padded">
                <strong>{human(f.field_path || "Claim")}</strong> · {showValue(f.value)}
                {f.quote && <blockquote>{f.quote}</blockquote>}
                <button
                  type="button"
                  disabled={selected.length >= 40 || selected.some((s) => s.claim_id === f.claim_id)}
                  onClick={() => add(f)}
                >
                  Add {human(f.field_path || "claim")} to memo
                </button>
              </article>
            ))}
            <Pager
              page={pages.page}
              set={(p) => pages.move(p, data.next_cursor)}
              more={!!data.next_cursor}
            />
          </>
        )}
      </Load>
    </details>
  );
}

function MemoEditor({
  ctx,
  company,
  initial,
  close,
  saved,
}: Omit<Props, "name"> & {
  initial: Memo | null;
  close: () => void;
  saved: (id: string) => void;
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  const textarea = useRef<HTMLTextAreaElement>(null);
  const heading = useId();
  const [id] = useState(() => initial?.id || crypto.randomUUID());
  const [title, setTitle] = useState(initial?.title || "");
  const [texts, setTexts] = useState<DraftText>(initial?.sections || {});
  const [facts, setFacts] = useState<Fact[]>(initial?.facts || []);
  const [section, setSection] = useState<Section>("company_product");
  const [dirty, setDirty] = useState(false);
  const [conflicted, setConflicted] = useState(false);
  const [selection, setSelection] = useState("");
  const action = useAction(),
    requestKey = useRequestKey();
  useEffect(() => {
    const element = dialog.current;
    element?.showModal();
    return () => element?.close();
  }, []);
  useEffect(() => {
    if (!dirty) return;
    const warn = (e: BeforeUnloadEvent) => {
      e.preventDefault();
      e.returnValue = "";
    };
    window.addEventListener("beforeunload", warn);
    return () => window.removeEventListener("beforeunload", warn);
  }, [dirty]);
  function cancel() {
    if (!action.busy && (!dirty || window.confirm("Discard your unsaved memo changes?"))) close();
  }
  function update(text: string) {
    setTexts((previous) => ({ ...previous, [section]: text }));
    setDirty(true);
  }
  function insertCitation() {
    const el = textarea.current;
    if (!el || !selection || !facts.some((f) => f.claim_id === selection && f.available)) return;
    const token = cite(selection),
      from = el.selectionStart,
      to = el.selectionEnd;
    const next = el.value.slice(0, from) + token + el.value.slice(to);
    if (next.length > 2000) return;
    update(next);
    requestAnimationFrame(() => {
      el.focus();
      el.setSelectionRange(from + token.length, from + token.length);
    });
  }
  return (
    <dialog
      ref={dialog}
      className="memo-editor"
      aria-labelledby={heading}
      onCancel={(e) => {
        e.preventDefault();
        cancel();
      }}
    >
      <form
        className="small-form"
        onSubmit={(e) => {
          e.preventDefault();
          void action.run(async () => {
            const body = {
              memo_id: id,
              expected_version: initial?.version || 0,
              title: title.trim(),
              sections: texts,
              claim_ids: facts.map((f) => f.claim_id),
            };
            try {
              const request = { ...body, idempotency_key: requestKey(body) };
              if (
                new TextEncoder().encode(JSON.stringify({ op: "save", company_id: company, ...request }))
                  .length > 32768
              )
                throw new Error(
                  "This memo exceeds the 32 KB save limit. Shorten the commentary before saving.",
                );
              const result = await memoRequest<Opened>(ctx, company, "save", request);
              saved(result.memo.id);
            } catch (error) {
              if (error instanceof AnalystRequestError && error.code === "idempotency_conflict") {
                setConflicted(true);
                throw new Error(
                  "The saved memo changed. Your edits are still here. Copy any changes you want to keep before loading the latest revision.",
                );
              }
              throw error;
            }
          });
        }}
      >
        <h2 id={heading}>{initial ? "Revise private memo" : "New private investment memo"}</h2>
        <label>
          Memo title
          <input
            required
            maxLength={160}
            value={title}
            autoFocus
            onChange={(e) => {
              setTitle(e.target.value);
              setDirty(true);
            }}
          />
        </label>
        <label>
          Memo section
          <select value={section} onChange={(e) => setSection(e.target.value as Section)}>
            {sections.map((key) => (
              <option key={key} value={key}>
                {template[key]}
              </option>
            ))}
          </select>
        </label>
        <label>
          {template[section]} · analyst interpretation
          <textarea
            ref={textarea}
            rows={5}
            value={texts[section] || ""}
            maxLength={2000}
            onChange={(e) => update(e.target.value)}
          />
        </label>
        <MemoEvidencePicker
          ctx={ctx}
          company={company}
          selected={facts}
          add={(f) => {
            setFacts((previous) =>
              previous.some((old) => old.claim_id === f.claim_id) ? previous : [...previous, f],
            );
            setSelection(f.claim_id);
            setDirty(true);
          }}
        />
        {facts.length > 0 && (
          <>
            <label>
              In-text citation
              <select value={selection} onChange={(e) => setSelection(e.target.value)}>
                <option value="">Choose a claim</option>
                {facts.map((f, i) => (
                  <option key={f.claim_id} value={f.claim_id} disabled={!f.available}>
                    [{i + 1}] {human(f.field_path || "Unavailable citation")}
                  </option>
                ))}
              </select>
            </label>
            <div>
              <button
                type="button"
                disabled={!selection || (texts[section] || "").length + cite(selection).length > 2000}
                onClick={insertCitation}
              >
                Insert citation in section
              </button>
            </div>
            <details>
              <summary>Selected claims ({facts.length})</summary>
              {facts.map((f, i) => (
                <p key={f.claim_id}>
                  [{i + 1}] {f.available ? human(f.field_path || "Claim") : "Citation unavailable"}{" "}
                  <button
                    type="button"
                    disabled={Object.values(texts).some((text) =>
                      text?.toLowerCase().includes(cite(f.claim_id)),
                    )}
                    title="Remove in-text references before removing a cited claim"
                    onClick={() => {
                      setFacts((current) => current.filter((old) => old.claim_id !== f.claim_id));
                      if (selection === f.claim_id) setSelection("");
                      setDirty(true);
                    }}
                  >
                    Remove
                  </button>
                </p>
              ))}
            </details>
          </>
        )}
        <Feedback error={action.error} />
        <div className="actions">
          <button className="primary" disabled={action.busy || conflicted || !title.trim()}>
            Save memo revision
          </button>
          {conflicted && (
            <button
              type="button"
              onClick={() => {
                if (!dirty || window.confirm("Discard your unsaved edits and load the latest revision?"))
                  saved(id);
              }}
            >
              Load latest revision
            </button>
          )}
          <button type="button" disabled={action.busy} onClick={cancel}>
            Cancel
          </button>
        </div>
      </form>
    </dialog>
  );
}

function MemoDetails({
  ctx,
  company,
  name,
  id,
  version,
  selectVersion,
  revise,
  back,
}: Props & {
  id: string;
  version: number | null;
  selectVersion: (v: number) => void;
  revise: (m: Memo) => void;
  back: () => void;
}) {
  const pages = usePages<number>(),
    action = useAction();
  const state = useLoad(
    () =>
      memoRequest<Opened>(ctx, company, "open", {
        memo_id: id,
        ...(version ? { version } : {}),
        ...(pages.cursor ? { history_before_version: pages.cursor } : {}),
      }),
    [ctx.workspace, ctx.user, company, id, version, pages.cursor],
  );
  return (
    <Panel title="Investment memo" aside={<button onClick={back}>All memos</button>}>
      <Load state={state}>
        {({ memo, history, next_history_before_version }) => (
          <div className="padded">
            <h3>{memo.title}</h3>
            <p>
              Private · Revision {memo.version} of {memo.latest_version} · {when(memo.updated_at)}
            </p>
            <div className="actions">
              {memo.version === memo.latest_version && ctx.role !== "viewer" && (
                <button onClick={() => revise(memo)}>Revise memo</button>
              )}
              <button
                disabled={action.busy}
                onClick={() =>
                  action.run(async () => {
                    const result = await memoRequest<Opened>(ctx, company, "open", {
                      memo_id: id,
                      version: memo.version,
                    });
                    downloadText(
                      memoText(name, result.memo),
                      "text/plain;charset=utf-8",
                      "scout-memo-" + id + "-v" + memo.version + ".txt",
                    );
                  })
                }
              >
                Download memo
              </button>
            </div>
            <Feedback error={action.error} />
            <h3>Analyst interpretation</h3>
            {!sections.some((key) => memo.sections[key]) && <p>No commentary recorded.</p>}
            {sections
              .filter((key) => memo.sections[key])
              .map((key) => (
                <section key={key}>
                  <h4>{template[key]}</h4>
                  <CitedCommentary text={memo.sections[key]!} facts={memo.facts} />
                </section>
              ))}
            <h3>Evidence appendix</h3>
            {!memo.facts.length && <p>No claims cited.</p>}
            <ol>
              {memo.facts.map((f) => (
                <li key={f.claim_id} tabIndex={-1} id={"memo-proof-" + f.claim_id}>
                  {f.available ? (
                    <>
                      <strong>{human(f.field_path || "Claim")}</strong> · {showValue(f.value)}
                      {f.quote && <blockquote>{f.quote}</blockquote>}
                      {f.status && <p>{human(f.status)}</p>}
                      {f.published_at && <p>Published {when(f.published_at)}</p>}
                      {f.retrieved_at && <p>Retrieved {when(f.retrieved_at)}</p>}
                      {f.source_url && safeUrl(f.source_url) && (
                        <a href={safeUrl(f.source_url)} target="_blank" rel="noreferrer">
                          View cited source
                        </a>
                      )}
                    </>
                  ) : (
                    "Citation unavailable"
                  )}
                </li>
              ))}
            </ol>
            <details>
              <summary>Revision history</summary>
              {history.map((h) => (
                <p key={h.version}>
                  <button disabled={h.version === memo.version} onClick={() => selectVersion(h.version)}>
                    Open revision {h.version}
                  </button>{" "}
                  · {when(h.updated_at)}
                </p>
              ))}
              <Pager
                page={pages.page}
                set={(p) => pages.move(p, next_history_before_version)}
                more={next_history_before_version !== null}
              />
            </details>
          </div>
        )}
      </Load>
    </Panel>
  );
}

export function CompanyMemos({ ctx, company, name }: Props) {
  const [choice, setChoice] = useState<{ id: string; version: number | null } | null>(null);
  const [editor, setEditor] = useState<{ initial: Memo | null } | null>(null);
  const [generation, setGeneration] = useState(0);
  const pages = usePages<Cursor>();
  const list = useLoad(
    async () =>
      choice
        ? { memos: [], next_cursor: null }
        : memoRequest<{ memos: Summary[]; next_cursor: Cursor | null }>(
            ctx,
            company,
            "list",
            pages.cursor ? { cursor: pages.cursor } : {},
          ),
    [ctx.workspace, ctx.user, company, pages.cursor, choice?.id, generation],
  );
  return (
    <>
      {choice ? (
        <MemoDetails
          key={choice.id + ":" + generation}
          ctx={ctx}
          company={company}
          name={name}
          id={choice.id}
          version={choice.version}
          selectVersion={(version) => setChoice({ id: choice.id, version })}
          revise={(m) => setEditor({ initial: m })}
          back={() => setChoice(null)}
        />
      ) : (
        <Panel
          title="Private investment memos"
          aside={
            ctx.role !== "viewer" && <button onClick={() => setEditor({ initial: null })}>New memo</button>
          }
        >
          <Load state={list}>
            {(data) => (
              <>
                {data.memos.length ? (
                  <ResultTable head={["Memo", "Revision", "Last updated"]}>
                    {data.memos.map((m) => (
                      <tr key={m.id}>
                        <td>
                          <button onClick={() => setChoice({ id: m.id, version: null })}>{m.title}</button>
                        </td>
                        <td>{m.version}</td>
                        <td>{when(m.updated_at)}</td>
                      </tr>
                    ))}
                  </ResultTable>
                ) : (
                  <Empty>No private memos for this company.</Empty>
                )}
                <Pager
                  page={pages.page}
                  set={(p) => pages.move(p, data.next_cursor)}
                  more={!!data.next_cursor}
                />
              </>
            )}
          </Load>
        </Panel>
      )}
      {editor && (
        <MemoEditor
          ctx={ctx}
          company={company}
          initial={editor.initial}
          close={() => setEditor(null)}
          saved={(id) => {
            setEditor(null);
            setGeneration((n) => n + 1);
            setChoice({ id, version: null });
          }}
        />
      )}
    </>
  );
}
