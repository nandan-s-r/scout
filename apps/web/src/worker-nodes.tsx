import { useEffect, useState } from "react";
import { type Context, invoke, rows, size, table, useAction, useLoad, when } from "./data";
import { Badge, Empty, Feedback, Load, Pager, Panel, ResultTable } from "./ui";

type Worker = {
  id: string;
  name: string;
  presence: string;
  last_heartbeat_at: string | null;
  last_success_at: string | null;
};

export function WorkerNodes({ ctx }: { ctx: Context }) {
  const [page, setPage] = useState(0);
  const [rotateId, setRotateId] = useState("");
  const [credential, setCredential] = useState<{ name: string; token: string } | null>(null);
  const action = useAction();
  const admin = ctx.role === "admin";
  const workers = useLoad(() => rows<Worker>(
    table(ctx, "worker_presence", "id,name,presence,last_heartbeat_at,last_success_at")
      .order("created_at", { ascending: false }).order("id").range(page * size, (page + 1) * size)
  ), [ctx.workspace, page]);

  useEffect(() => {
    if (rotateId || credential) return;
    const timer = window.setInterval(workers.refresh, 30_000);
    return () => window.clearInterval(timer);
  }, [workers.refresh, rotateId, credential]);

  async function issue(name: string, workerId?: string) {
    const input = workerId ? { op: "rotate_worker", worker_id: workerId } : { op: "register_worker", name };
    const result = await invoke<{ token: string }>(ctx, "membership-admin", input);
    setCredential({ name, token: result.token });
    setRotateId("");
    if (!workerId) setPage(0);
    workers.refresh();
  }

  return <Panel title="Worker nodes">
    <Load state={workers}>{items => <>
      {items.length ? <ResultTable head={["Worker", "Connection", "Last heartbeat", "Last successful job", ...(admin ? ["Credential"] : [])]}>
        {items.slice(0, size).map(worker => <tr key={worker.id}>
          <td>{worker.name}</td><td><Badge value={worker.presence} /></td>
          <td>{when(worker.last_heartbeat_at)}</td><td>{when(worker.last_success_at)}</td>
          {admin && <td>{rotateId === worker.id ? <>
            <span>Revoke the current token?</span>{" "}
            <button disabled={action.busy} onClick={() => void action.run(() => issue(worker.name, worker.id))}>Replace token</button>{" "}
            <button disabled={action.busy} onClick={() => setRotateId("")}>Cancel</button>
          </> : <button disabled={action.busy || !!credential} onClick={() => setRotateId(worker.id)}>Rotate token</button>}</td>}
        </tr>)}
      </ResultTable> : <Empty>No worker has registered.</Empty>}
      <Pager page={page} set={setPage} more={items.length > size} />
    </>}</Load>
    {admin && <form className="row-form" onSubmit={e => {
      e.preventDefault();
      const form = e.currentTarget;
      const name = String(new FormData(form).get("name") || "").trim();
      if (name) void action.run(async () => { await issue(name); form.reset(); });
    }}>
      <label>Worker name<input name="name" required maxLength={120} pattern=".*\S.*" /></label>
      <button disabled={action.busy || !!credential}>Register worker</button>
    </form>}
    {credential && <section aria-label="New worker credential">
      <label>Token for {credential.name}<input type="password" readOnly autoComplete="off" spellCheck={false}
        value={credential.token} onFocus={e => e.currentTarget.select()} /></label>
      <p>Save this token in the worker’s credential store before closing.</p>
      <button onClick={() => void action.run(() => navigator.clipboard.writeText(credential.token), "Token copied.")}>Copy token</button>{" "}
      <button onClick={() => setCredential(null)}>Close token</button>
    </section>}
    <Feedback {...action} />
  </Panel>;
}
