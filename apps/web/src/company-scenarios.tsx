import { useState } from "react";
import "./company-scenarios.css";
import { db, rows, table, useAction, useLoad, useRequestKey, when, type Context } from "./data";
import { Feedback, Load, Pager, Panel } from "./ui";

type Props = { ctx: Context; company: string };
type Round = {
  date: string | null;
  valuation_basis: "pre_money" | "post_money";
  valuation: string;
  round_total: string;
  investment: string;
};
type Assumptions = {
  instrument: "fully_diluted_priced_equity";
  currency: string;
  entry: Round;
  rounds: Round[];
  exit: { date: string | null; equity_value: string };
};
type RoundOutput = { pre_money: string; post_money: string; ownership: string };
type Result = {
  model_version: number;
  currency: string;
  entry: RoundOutput;
  rounds: (RoundOutput & { ownership_before: string; retained_ownership: string })[];
  total_invested: string;
  exit_ownership: string;
  gross_proceeds: string;
  gross_moic: string;
  dated_irr: string | null;
  irr_status: string;
};
type Revision = { version: number; title: string; assumptions: Assumptions; result: Result; created_at: string };
type Scenario = { id: string; title: string; current_version: number };

const emptyRound = (): Round => ({ date: null, valuation_basis: "pre_money", valuation: "", round_total: "", investment: "" });
const emptyAssumptions = (): Assumptions => ({
  instrument: "fully_diluted_priced_equity", currency: "INR", entry: emptyRound(), rounds: [], exit: { date: null, equity_value: "" },
});
const moneyPattern = "(0|[1-9][0-9]{0,17})(\\.[0-9]{1,6})?";
const pageSize = 12;
const irrReasons: Record<string, string> = {
  missing_cash_flow_dates: "Unavailable — an investment date or the exit date is missing.",
  no_positive_terminal_flow: "Unavailable — there is no positive net cash flow on the exit date.",
  no_elapsed_investment: "Unavailable — no investment elapsed before exit.",
  outside_precision: "Unavailable — the result exceeds the calculation’s precision.",
};

// The service returns decimal strings. Move the decimal point without converting
// large amounts or rates to binary floating point.
function percent(value: string) {
  const sign = value.startsWith("-") ? "-" : "";
  const [whole, fraction = ""] = value.replace(/^-/, "").split(".");
  const integer = (whole + fraction.padEnd(2, "0").slice(0, 2)).replace(/^0+(?=\d)/, "");
  const rest = fraction.slice(2).replace(/0+$/, "");
  return sign + integer + (rest ? "." + rest : "") + "%";
}

function Amount({ label, value, change }: { label: string; value: string; change: (v: string) => void }) {
  return <label>{label}<input type="text" inputMode="decimal" required pattern={moneyPattern} maxLength={25}
    title="Enter up to 18 whole digits and 6 decimal places, without separators."
    value={value} onChange={e => change(e.target.value)} /></label>;
}

function RoundFields({ round, change }: { round: Round; change: (r: Round) => void }) {
  return <div className="fields">
    <label>Investment date (optional)<input type="date" min="1900-01-01" max="2199-12-31" value={round.date ?? ""}
      onChange={e => change({ ...round, date: e.target.value || null })} /></label>
    <label>Valuation basis<select value={round.valuation_basis}
      onChange={e => change({ ...round, valuation_basis: e.target.value as Round["valuation_basis"] })}>
      <option value="pre_money">Pre-money</option><option value="post_money">Post-money</option>
    </select></label>
    <Amount label="Valuation" value={round.valuation} change={valuation => change({ ...round, valuation })} />
    <Amount label="Total round size" value={round.round_total} change={round_total => change({ ...round, round_total })} />
    <Amount label="Investor’s investment" value={round.investment} change={investment => change({ ...round, investment })} />
  </div>;
}

function Outputs({ result }: { result: Result | null }) {
  if (!result) return <p className="muted">Calculate or save these assumptions to see the gross return.</p>;
  const amount = (v: string) => result.currency + " " + v;
  return <section aria-label="Calculated scenario results">
    <h3>Gross investor return</h3>
    <dl className="details">
      <dt>Total invested</dt><dd>{amount(result.total_invested)}</dd>
      <dt>Ownership at exit</dt><dd>{percent(result.exit_ownership)}</dd>
      <dt>Gross proceeds</dt><dd>{amount(result.gross_proceeds)}</dd>
      <dt>Gross MOIC</dt><dd>{result.gross_moic}×</dd>
      <dt>Dated IRR</dt><dd>{result.dated_irr === null ? irrReasons[result.irr_status] ?? "Unavailable" : percent(result.dated_irr)}</dd>
    </dl>
    <h3>Ownership by round</h3>
    <div className="table-wrap" tabIndex={0} role="region" aria-label="Ownership calculations"><table><thead><tr>
      <th>Round</th><th>Pre-money</th><th>Post-money</th><th>Before round</th><th>Retained after dilution</th><th>After investment</th>
    </tr></thead><tbody>
      <tr><th scope="row">Entry</th><td>{amount(result.entry.pre_money)}</td><td>{amount(result.entry.post_money)}</td>
        <td>—</td><td>—</td><td>{percent(result.entry.ownership)}</td></tr>
      {result.rounds.map((r, i) => <tr key={i}><th scope="row">Follow-on {i + 1}</th><td>{amount(r.pre_money)}</td>
        <td>{amount(r.post_money)}</td><td>{percent(r.ownership_before)}</td><td>{percent(r.retained_ownership)}</td>
        <td>{percent(r.ownership)}</td></tr>)}
    </tbody></table></div>
    <p className="muted">Fund-level contribution is unavailable. This model measures the investor’s gross position before fees, carry and taxes.</p>
  </section>;
}

function Editor({ ctx, company, id, revision, historical, saved, reload }: Props & {
  id: string; revision?: Revision; historical: boolean; saved: () => void; reload: () => void;
}) {
  const [title, setTitle] = useState(revision?.title ?? "");
  const [draft, setDraft] = useState<Assumptions>(revision?.assumptions ?? emptyAssumptions);
  const [result, setResult] = useState<Result | null>(revision?.result ?? null);
  const [conflict, setConflict] = useState(false);
  const action = useAction();
  const requestKey = useRequestKey();
  const readOnly = historical || ctx.role === "viewer";
  function edit(next: Assumptions) { setDraft(next); setResult(null); }
  async function submit(save: boolean) {
    const input = { p_workspace_id: ctx.workspace, p_company_id: company, p_assumptions: draft };
    if (save) {
      const body = { ...input, p_title: title.trim(), p_expected_version: revision?.version ?? 0, p_scenario_id: id };
      const { error } = await db.rpc("save_investment_scenario", { ...body, p_request_id: requestKey(body) });
      if (error) {
        if (error.message === "idempotency_conflict" && error.details === "Scenario changed. Reload before saving.") {
          setConflict(true);
          throw new Error("The saved scenario changed. Your edits are still in this form.");
        }
        throw new Error(error.details || error.message);
      }
      saved();
    } else {
      const { error, data } = await db.rpc("calculate_investment_scenario", input);
      if (error) throw new Error(error.details || error.message);
      setResult(data as Result);
    }
  }
  return <form className="scenario-form small-form padded" onSubmit={e => {
    e.preventDefault();
    const save = (e.nativeEvent as SubmitEvent).submitter?.getAttribute("value") === "save";
    void action.run(() => submit(save));
  }}>
    <fieldset disabled={action.busy || readOnly}>
      <legend>Analyst assumptions</legend>
      <p className="muted">Private to you. Enter fully diluted priced-equity assumptions in one currency. These inputs are separate from the company’s cited evidence. Include the investor’s investment in the total round size. For a round the investor skips, enter 0 for their investment.</p>
      <div className="fields">
        <label>Scenario name<input type="text" value={title} maxLength={100} onChange={e => setTitle(e.target.value)} /></label>
        <label>Currency (ISO code)<input value={draft.currency} required maxLength={3} pattern="[A-Z]{3}"
          onChange={e => edit({ ...draft, currency: e.target.value.toUpperCase() })} /></label>
      </div>
      <fieldset><legend>Entry round</legend><RoundFields round={draft.entry} change={entry => edit({ ...draft, entry })} /></fieldset>
      {draft.rounds.map((r, i) => <fieldset key={i}><legend>Follow-on round {i + 1}</legend>
        <RoundFields round={r} change={round => edit({ ...draft, rounds: draft.rounds.map((old, n) => n === i ? round : old) })} />
        {!readOnly && <button type="button" onClick={() => edit({ ...draft, rounds: draft.rounds.filter((_, n) => n !== i) })}>Remove round {i + 1}</button>}
      </fieldset>)}
      {!readOnly && <button type="button" disabled={draft.rounds.length >= 12}
        onClick={() => edit({ ...draft, rounds: [...draft.rounds, emptyRound()] })}>Add follow-on round</button>}
      <fieldset><legend>Exit assumptions</legend><div className="fields">
        <Amount label="Company equity value at exit" value={draft.exit.equity_value}
          change={equity_value => edit({ ...draft, exit: { ...draft.exit, equity_value } })} />
        <label>Exit date (optional)<input type="date" min="1900-01-01" max="2199-12-31" value={draft.exit.date ?? ""}
          onChange={e => edit({ ...draft, exit: { ...draft.exit, date: e.target.value || null } })} /></label>
      </div></fieldset>
    </fieldset>
    {!readOnly && <div className="buttons">
      <button type="submit" value="calculate" disabled={action.busy}>Calculate return</button>
      <button type="submit" value="save" className="primary" disabled={action.busy || !title.trim() || conflict}>Save private scenario</button>
    </div>}
    <Feedback {...action} />
    {conflict && <button type="button" onClick={reload}>Discard edits and load latest revision</button>}
    <Outputs result={result} />
  </form>;
}

function SavedScenario({ ctx, company, id, changed }: Props & { id: string; changed: () => void }) {
  const [version, setVersion] = useState<number | null>(null);
  const record = useLoad(async () => {
    const [head] = await rows<Scenario>(table(ctx, "investment_scenarios", "id,title,current_version")
      .eq("company_id", company).eq("owner_id", ctx.user).eq("id", id).limit(1));
    if (!head) throw new Error("This private scenario is unavailable.");
    const [revision] = await rows<Revision>(table(ctx, "investment_scenario_revisions", "version,title,assumptions,result,created_at")
      .eq("owner_id", ctx.user).eq("scenario_id", id).eq("version", version ?? head.current_version).limit(1));
    if (!revision) throw new Error("This revision is unavailable.");
    return { revision, latest: head.current_version };
  }, [ctx.workspace, ctx.user, company, id, version]);
  function reload() {
    setVersion(null);
    record.refresh();
    changed();
  }
  return <Load state={record}>{({ revision, latest }) => {
    const historical = revision.version !== latest;
    return <Panel title={revision.title}>
      <div className="padded">
        <p>Revision {revision.version} of {latest} · {when(revision.created_at)}{historical && " · Read only"}</p>
        {latest > 1 && <div className="buttons">
          <button disabled={revision.version === 1} onClick={() => setVersion(revision.version - 1)}>Previous revision</button>
          <button disabled={!historical} onClick={() => setVersion(revision.version + 1)}>Next revision</button>
          {historical && <button onClick={() => setVersion(null)}>Latest revision</button>}
        </div>}
      </div>
      <Editor key={revision.version} ctx={ctx} company={company} id={id} revision={revision} historical={historical}
        saved={reload} reload={reload} />
    </Panel>;
  }}</Load>;
}

export function CompanyScenarios({ ctx, company }: Props) {
  const [page, setPage] = useState(0);
  const [selected, select] = useState<{ id: string; fresh: boolean } | null>(null);
  const scenarios = useLoad(() => rows<Scenario>(table(ctx, "investment_scenarios", "id,title,current_version")
    .eq("company_id", company).eq("owner_id", ctx.user).order("updated_at", { ascending: false }).order("id")
    .range(page * pageSize, (page + 1) * pageSize)), [ctx.workspace, ctx.user, company, page]);
  return <>
    <Panel title="My financial scenarios" aside={ctx.role !== "viewer" &&
      <button type="button" onClick={() => select({ id: crypto.randomUUID(), fresh: true })}>New scenario</button>}>
      <Load state={scenarios}>{items => <>
        {items.length ? items.slice(0, pageSize).map(item => <div className="list-row" key={item.id}>
          <button type="button" aria-pressed={selected?.id === item.id}
            onClick={() => select({ id: item.id, fresh: false })}>{item.title}</button>
          <small>Revision {item.current_version}</small>
        </div>) : <p className="padded">No saved scenarios on this page.</p>}
        <Pager page={page} set={setPage} more={items.length > pageSize} />
      </>}</Load>
    </Panel>
    {selected && (selected.fresh ? <Panel title="New private scenario"><Editor key={selected.id} ctx={ctx} company={company}
      id={selected.id} historical={false} reload={() => select({ id: selected.id, fresh: false })} saved={() => {
        setPage(0); scenarios.refresh(); select({ id: selected.id, fresh: false });
      }} /></Panel> : <SavedScenario key={selected.id} ctx={ctx} company={company} id={selected.id} changed={scenarios.refresh} />)}
  </>;
}
