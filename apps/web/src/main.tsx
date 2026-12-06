import { lazy, Suspense, useCallback, useEffect, useRef, useState } from "react";
import { createRoot } from "react-dom/client";
import type { Session } from "@supabase/supabase-js";
import {
  ArrowUpRight,
  Bookmark,
  ChevronDown,
  LockKeyhole,
  KeyRound,
  Compass,
  Layers3,
  ListChecks,
  LogOut,
  Menu,
  RadioTower,
  UsersRound,
  X,
} from "lucide-react";
import "@fontsource-variable/manrope/wght.css";
import "@fontsource/instrument-serif/latin-400.css";
import "@fontsource/instrument-serif/latin-400-italic.css";
import "@fontsource/ibm-plex-mono/latin-400.css";
import "./style.css";
import "./library-design.css";
import "./auth.css";
import "./typography.css";
import { MotionControl } from "./motion";
import { configured, db, link, passwordLink, rows, useAction, useLoad } from "./data";
import { Brand, Busy, Feedback, Load } from "./ui";
import { Desk, Companies, Queue, JobDetails } from "./research";
import { Login, SetPassword } from "./auth";
import { setupTokenFromLink, type SetupToken } from "./auth-links";
import { EntryIntro } from "./entry-intro";
const CompanyProfile = lazy(() =>
  import("./profiles").then((x) => ({ default: x.CompanyProfile })),
);
const Founder = lazy(() =>
  import("./profiles").then((x) => ({ default: x.Founder })),
);
const Shortlists = lazy(() =>
  import("./workspace").then((x) => ({ default: x.Shortlists })),
);
const Operations = lazy(() =>
  import("./workspace").then((x) => ({ default: x.Operations })),
);
const ApiKeys = lazy(() => import("./api-keys").then(x => ({ default: x.ApiKeys })));

const Team = lazy(() => import("./team").then(x => ({ default: x.Team })));

const nav = [
  ["desk", "Scouting desk", Compass],
  ["queue", "Research queue", ListChecks],
  ["companies", "Companies", Layers3],
  ["lists", "Shortlists", Bookmark],
  ["operations", "Operations", RadioTower],
  ["keys", "API keys", KeyRound],
  ["team", "Team", UsersRound],
] as const;
function Membership({ session }: { session: Session }) {
  const a = useAction();
  const [choice, choose] = useState("");
  const menu = useRef<HTMLDialogElement>(null);
  const [hash, setHash] = useState(location.hash);
  useEffect(() => {
    const on = () => {
      setHash(location.hash);
      menu.current?.close();
      window.scrollTo(0, 0);
    };
    const mobile = window.matchMedia("(max-width: 760px)");
    const closeOnDesktop = () => {
      if (!mobile.matches) menu.current?.close();
    };
    mobile.addEventListener("change", closeOnDesktop);
    window.addEventListener("hashchange", on);
    return () => {
      mobile.removeEventListener("change", closeOnDesktop);
      window.removeEventListener("hashchange", on);
    };
  }, []);
  const memberships = useLoad(
    async () => {
      const { error } = await db.functions.invoke("team-access", { body: { op: "accept" } });
      if (error) throw new Error("Could not check team invitations. Refresh to try again.");
      return rows<{
        workspace_id: string;
        role: string;
        workspaces: { name: string; contains_authored_fixtures: boolean };
      }>(
        db
          .from("workspace_members")
          .select("workspace_id,role,workspaces(name,contains_authored_fixtures)")
          .eq("user_id", session.user.id)
          .eq("status", "active")
          .order("workspace_id")
          .limit(100),
      );
    },
    [session.user.id],
  );
  const signout = () =>
    a.run(async () => {
      const { error } = await db.auth.signOut();
      if (error) throw error;
    });
  return (
    <Load state={memberships}>
      {(items) => {
        const member = items.find((i) => i.workspace_id === choice) ?? items[0];
        if (!member)
          return (
            <main className="standalone">
              <Brand />
              <h1>Workspace access required</h1>
              <p>
                Ask your administrator to activate membership for{" "}
                {session.user.email}.
              </p>
              <button onClick={memberships.refresh}>Check membership</button>{" "}
              <button onClick={signout}>Sign out</button>
              <Feedback error={a.error} />
            </main>
          );
        const ctx = {
          workspace: member.workspace_id,
          role: member.role,
          user: session.user.id,
        };
        const [route = "desk", id] = hash
          .split("?")[0]
          .replace(/^#\/?/, "")
          .split("/")
          .filter(Boolean);
        const group =
          route === "company" || route === "founder"
            ? "companies"
            : route === "job"
              ? "queue"
              : route;
        const active = nav.find((n) => n[0] === group);
        const content = () => {
          switch (route) {
            case "desk":
              return <Desk ctx={ctx} />;
            case "companies":
              return <Companies ctx={ctx} />;
            case "company":
              return id && <CompanyProfile ctx={ctx} id={id} />;
            case "founder":
              return id && <Founder ctx={ctx} id={id} />;
            case "queue":
              return <Queue ctx={ctx} />;
            case "job":
              return id && <JobDetails ctx={ctx} id={id} />;
            case "lists":
              return <Shortlists ctx={ctx} />;
            case "operations":
              return <Operations ctx={ctx} />;
            case "keys":
              return <ApiKeys ctx={ctx} />;
            case "team":
              return ctx.role === "admin" ? <Team ctx={ctx} /> : <p>Workspace administrator access is required.</p>;
            default:
              return (
                <section>
                  <h1>Page unavailable</h1>
                  <a href={link("desk")}>Return to scouting desk</a>
                </section>
              );
          }
        };
        const demoNotice = member.workspaces.contains_authored_fixtures && (
          <div className="fixture-notice" role="note" aria-label="Demo workspace">
            <strong>Demo</strong> Contains authored fixture data
          </div>
        );
        const navigation = (mobile: boolean) => (
          <>
            <a
              href={link("desk")}
              onClick={() => menu.current?.close()}
              className="brand-home"
              aria-label="Scout home"
            >
              <Brand />
            </a>
            {mobile && demoNotice}
            <nav aria-label="Main navigation">
              {nav.filter(([r]) => r !== "team" || ctx.role === "admin").map(([r, t, Icon]) => (
                <div className="nav-entry" key={r}>
                {(r === "desk" || r === "companies" || r === "operations") && <div className="nav-section">{r === "desk" ? "Research" : r === "companies" ? "Library" : "Manage"}</div>}
                <a
                  aria-current={r === group ? "page" : undefined}
                  href={link(r)}
                  onClick={() => menu.current?.close()}
                >
                  <Icon size={18} aria-hidden="true" />
                  <span>{t}</span>
                </a>
                </div>
              ))}
            </nav>
            <div className="sidebar-note"><span>BUILT FOR CONVICTION</span><p>Good questions.<br />Grounded decisions.</p><a href={link("operations")} onClick={() => menu.current?.close()}>Workspace operations <ArrowUpRight size={14} aria-hidden="true" /></a></div>
            <div className="side-account">
              <span className="account-avatar" aria-hidden="true">{session.user.email?.charAt(0).toUpperCase() || "M"}</span>
              <span>
                <strong>
                  {session.user.email?.split("@")[0] || "Member"}
                </strong>
                <small>{member.role}</small>
              </span>
              <button
                className="icon-only"
                aria-label="Sign out"
                onClick={signout}
              >
                  <LogOut size={16} aria-hidden="true" />
              </button>
            </div>
          </>
        );
        return (
          <div className="shell">
            <a
              className="skip"
              href="#main"
              onClick={(e) => {
                e.preventDefault();
                document.getElementById("main")?.focus();
              }}
            >
              Skip to content
            </a>
            <aside className="sidebar desktop-navigation">{navigation(false)}</aside>
            <dialog
              ref={menu}
              id="mobile-navigation"
              className="mobile-navigation"
              aria-label="Workspace navigation"
              onClick={(event) => {
                if (event.target === event.currentTarget) menu.current?.close();
              }}
            >
              <div className="sidebar">
                <button
                  className="mobile-close"
                  onClick={() => menu.current?.close()}
                  aria-label="Close navigation"
                >
                  <X />
                </button>
                {navigation(true)}
              </div>
            </dialog>
            <div className="body">
              {demoNotice}
              <header className="topbar">
                <button
                  className="mobile-open"
                  onClick={() => menu.current?.showModal()}
                  aria-controls="mobile-navigation"
                  aria-haspopup="dialog"
                  aria-label="Open navigation"
                >
                  <Menu size={20} />
                </button>
                <span className="crumb">
                  Workspace <i>/</i> <b>{active?.[1] ?? "Page"}</b>
                </span>
                <div className="workspace-picker">
                  <span className="dot" />
                  {items.length === 1 ? (
                    member.workspaces.name
                  ) : (
                    <label className="inline">
                      <select
                        aria-label="Workspace"
                        value={member.workspace_id}
                        onChange={(e) => {
                          choose(e.target.value);
                          location.hash = link("desk");
                        }}
                      >
                        {items.map((x) => (
                          <option value={x.workspace_id} key={x.workspace_id}>
                            {x.workspaces.name}
                          </option>
                        ))}
                      </select>
                      <ChevronDown size={13} />
                    </label>
                  )}
                </div>
                <span className="private-label"><LockKeyhole size={13} aria-hidden="true" /> Private workspace</span>
                <MotionControl />
              </header>
              <main key={ctx.workspace + ":" + hash} tabIndex={-1} id="main">
                <Feedback error={a.error} />
                <Suspense fallback={<Busy />}>{content()}</Suspense>
              </main>
              <footer className="workspace-footer"><span>Scout <i>/</i> Private research workspace</span><img className="firm-footer-logo" src="/247vc-logo.png" alt="247VC — Backing Legendary Founders" width={276} height={125} /></footer>
            </div>
          </div>
        );
      }}
    </Load>
  );
}
function App() {
  const [introDone, setIntroDone] = useState(false);
  const finishIntro = useCallback(() => setIntroDone(true), []);
  const [landingEntry] = useState(() => ["", "#", "#/"].includes(location.hash));
  const [session, set] = useState<Session | null | undefined>(
    configured ? undefined : null,
  );
  const [inviteToken, setInviteToken] = useState<SetupToken | null>(() => setupTokenFromLink(location.href));
  const [needsPassword, setNeedsPassword] = useState(() => Boolean(passwordLink || setupTokenFromLink(location.href) || location.hash === "#/set-password"));
  const [welcome, setWelcome] = useState(["#/welcome", "#/join"].includes(location.hash));
  useEffect(() => {
    const changed = () => {
      const token = setupTokenFromLink(location.href);
      if (token) { setInviteToken(token); setNeedsPassword(true); }
      else if (location.hash === "#/set-password") setNeedsPassword(true);
      else { setInviteToken(null); setNeedsPassword(false); }
      setWelcome(["#/welcome", "#/join"].includes(location.hash));
    };
    window.addEventListener("hashchange", changed);
    return () => window.removeEventListener("hashchange", changed);
  }, []);
  useEffect(() => {
    if (!configured) return;
    let callback = passwordLink;
    const { data } = db.auth.onAuthStateChange((event, s) => {
      if (s && (callback || event === "PASSWORD_RECOVERY")) {
        history.replaceState(null, "", link("set-password"));
        setNeedsPassword(true);
        setWelcome(false);
        callback = false;
      }
      if (event === "SIGNED_OUT") setNeedsPassword(false);
      set(s);
    });
    return () => data.subscription.unsubscribe();
  }, []);
  function finishPassword() {
    history.replaceState(null, "", link("desk"));
    setNeedsPassword(false);
    setInviteToken(null);
    setWelcome(false);
  }
  function startSetup(token: SetupToken) {
    setInviteToken(token); setNeedsPassword(true); setWelcome(false);
    history.replaceState(null, "", `#/join?token_hash=${encodeURIComponent(token.token)}&type=${token.type}`);
  }
  const showIntro = !introDone && !passwordLink && inviteToken?.type !== "recovery" &&
    !(needsPassword && !inviteToken) && (!session || welcome || landingEntry || Boolean(inviteToken));
  return showIntro && (session !== undefined || welcome || landingEntry || Boolean(inviteToken)) ? (
    <EntryIntro onComplete={finishIntro} />
  ) : session === undefined ? (
    <Busy />
  ) : needsPassword && (session || inviteToken) ? (
    <SetPassword session={session} token={inviteToken} finish={finishPassword} />
  ) : session && !welcome ? (
    <Membership key={session.user.id} session={session} />
  ) : (
    <Login session={session} setup={startSetup} />
  );
}
createRoot(document.getElementById("root")!).render(<App />);
