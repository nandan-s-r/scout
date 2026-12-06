import { useState } from "react";
import { ArrowUpRight, Copy, UsersRound } from "lucide-react";
import { invoke, link, useAction, useLoad, when, type Context } from "./data";
import { Badge, Empty, Feedback, Header, Load, Panel, ResultTable } from "./ui";
type Member = { user_id: string; email: string; role: string; status: string };
type Invitation = { id: string; email: string; role: string; state: string; expires_at: string; created_at: string };
export function Team({ ctx }: { ctx: Context }) {
  const state = useLoad(() => invoke<{ members: Member[]; invitations: Invitation[] }>(ctx, "team-access", { op: "status" }), [ctx.workspace, ctx.user]);
  const action = useAction(), [setupLink, setSetupLink] = useState("");
  if (ctx.role !== "admin") return <Empty>Team access is managed by your workspace administrator.</Empty>;
  return <>
    <Header section="WORKSPACE ACCESS" title="Good research takes a team." sub="Invite colleagues to Scout. Everyone gets their own login and private API keys."><a className="button-link" href={link("welcome")}>View welcome page <ArrowUpRight size={14} /></a></Header>
    <Panel title="Invite a colleague" aside={<UsersRound size={20} aria-hidden="true" />}><form className="form-pad" onSubmit={event => {
      event.preventDefault(); const form = event.currentTarget, data = new FormData(form); setSetupLink("");
      void action.run(async () => {
        const result = await invoke<{ needs_setup: boolean; token_hash?: string }>(ctx, "team-access", { op: "invite", email: String(data.get("email")).trim(), role: data.get("role"), request_id: crypto.randomUUID() });
        const url = new URL("/", location.origin);
        url.hash = result.needs_setup ? `/join?token_hash=${encodeURIComponent(result.token_hash!)}&type=invite` : "/join";
        setSetupLink(url.href); form.reset(); state.refresh();
      }, "Invitation created. Share the private link directly with this colleague.");
    }}>
      <div className="fields"><label>Colleague’s work email<input name="email" type="email" required maxLength={254} placeholder="colleague@247vc.in" autoComplete="off" /></label><label>Workspace role<select name="role" defaultValue="analyst"><option value="analyst">Analyst — research and review</option><option value="viewer">Viewer — read access</option></select></label></div>
      <p className="source-note">New colleagues choose their password from the setup link. Existing Scout users sign in to accept. Invitations grant access only to this workspace.</p>
      <button className="primary" disabled={action.busy}>{action.busy ? "Creating invitation…" : "Create invitation link"}<ArrowUpRight size={15} /></button><Feedback {...action} />
    </form>
      {setupLink && <div className="team-link-box padded"><strong>Your colleague’s private setup link</strong><p>Copy it and share it only with the colleague you invited. No email has been sent. If it expires, create a new invitation.</p>
        <label>Private invitation link<input type="password" readOnly value={setupLink} autoComplete="off" /></label><div className="line"><button type="button" onClick={() => void action.run(async () => { await navigator.clipboard.writeText(setupLink); }, "Invitation link copied.")}><Copy size={14} /> Copy invitation link</button><button type="button" className="subtle" onClick={() => setSetupLink("")}>Close link</button></div>
        {["localhost", "127.0.0.1"].includes(location.hostname) && <p className="error">You’re using Scout on localhost. Open the hosted Scout website to create a link your colleagues can open on their computers.</p>}
      </div>}
    </Panel>
    <Load state={state}>{({ members, invitations }) => <>
      <Panel title="Workspace members" aside={<button className="subtle" onClick={state.refresh}>Refresh team</button>}><ResultTable head={["Colleague", "Role", "Access"]}>{members.map(m => <tr key={m.user_id}><td>{m.email}{m.user_id === ctx.user && <span className="optional"> · you</span>}</td><td>{m.role}</td><td><Badge value={m.status} /></td></tr>)}</ResultTable></Panel>
      <Panel title="Recent invitations">{invitations.length ? <ResultTable head={["Colleague", "Role", "Status", "Created", ""]}>{invitations.map(i => <InviteRow key={i.id} invitation={i} ctx={ctx} refresh={state.refresh} />)}</ResultTable> : <Empty>Your first teammate starts with an invitation.</Empty>}</Panel>
    </>}</Load>
  </>;
}
function InviteRow({ invitation: i, ctx, refresh }: { invitation: Invitation; ctx: Context; refresh: () => void }) {
  const action = useAction(), expired = i.state === "pending" && Date.parse(i.expires_at) < Date.now();
  return <tr><td>{i.email}</td><td>{i.role}</td><td><Badge value={expired ? "expired" : i.state} /><Feedback {...action} /></td><td>{when(i.created_at)}</td><td>{i.state === "pending" && !expired && <button className="subtle" disabled={action.busy} onClick={() => void action.run(async () => { await invoke(ctx, "team-access", { op: "revoke", invitation_id: i.id }); refresh(); }, "Invitation revoked.")}>Revoke invitation</button>}</td></tr>;
}
