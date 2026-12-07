import { useRef, useState, type ReactNode } from "react";
import type { Session } from "@supabase/supabase-js";
import { ArrowUpRight, Check, Crosshair, Eye, EyeOff, LockKeyhole } from "lucide-react";
import { configured, db, link, useAction } from "./data";
import { Brand, Feedback } from "./ui";
import { ActionButton, RevealText } from "./animated-ui";
import { MotionControl } from "./motion";
import { useMotionEnabled } from "./motion-preference";
import Aurora from "./components/react-bits/Aurora";
import type { SetupToken } from "./auth-links";
import { teamSignupEmail } from "./team-signup";

function LoginScene() {
  const enabled = useMotionEnabled();
  return <aside className="auth-scene" aria-label="Scout, the next signal">
    <div className="auth-aurora" aria-hidden="true"><Aurora colorStops={["#173d35", "#76a67b", "#d9ef99"]} speed={.65} amplitude={1.15} height={.65} glow={.5} blend={.7} layers={3} dpr={1} intro={false} paused={!enabled} mouseInteraction={enabled} /></div>
    <div className="auth-scene-grid" aria-hidden="true" />
    <div className="auth-scene-top"><span><i /> IN PURSUIT OF WHAT’S NEXT</span><span>247VC / INDIA</span></div>
    <div className="auth-orbit" aria-hidden="true"><div className="orbit-ring ring-one"><i /></div><div className="orbit-ring ring-two"><i /></div><div className="orbit-ring ring-three"><i /></div><div className="orbit-core"><Crosshair size={70} strokeWidth={.8} /></div><span className="orbit-label label-one">A QUESTION.</span><span className="orbit-label label-two">A SOURCE.</span><span className="orbit-label label-three">AN EDGE.</span><div className="orbit-sweep" /></div>
    <div className="auth-manifesto"><span className="auth-scene-kicker">YOUR NEXT INVESTMENT STARTS HERE</span><h2><RevealText text="Follow the signal." /><RevealText text="Find the extraordinary." /></h2><p>A little curiosity. A sharper question.<br />A better view of what comes next.</p></div>
    <div className="auth-scene-bottom"><span>DEEP TECH. EARLY CONVICTION.</span><span className="auth-signal-bars" aria-hidden="true"><i /><i /><i /><i /><i /></span><span>SCOUT / 01</span></div>
  </aside>;
}
export function AuthLayout({ children }: { children: ReactNode }) {
  return <main className="login auth-layout"><section className="auth-main"><header className="auth-top"><Brand /><MotionControl compact /></header><div className="auth-content">{children}</div><footer className="auth-footer"><span><LockKeyhole size={12} aria-hidden="true" /> Private research workspace</span><img className="firm-footer-logo" src="/247vc-logo.png" alt="247VC — Backing Legendary Founders" width={276} height={125} /></footer></section><LoginScene /></main>;
}
function PasswordField({ name, label, confirm = false, creating = false }: { name: string; label: string; confirm?: boolean; creating?: boolean }) {
  const [visible, setVisible] = useState(false);
  return <div className="auth-password-field"><label htmlFor={`auth-${name}`}>{label}</label><span className="auth-password"><input id={`auth-${name}`} name={name} required type={visible ? "text" : "password"} autoComplete={creating ? "new-password" : "current-password"} minLength={creating ? 12 : undefined} maxLength={128} placeholder={confirm ? "Enter it once more" : creating ? "At least 12 characters" : "Enter your password"} /><button type="button" className="auth-eye" aria-label={`${visible ? "Hide" : "Show"} ${label.toLowerCase()}`} aria-pressed={visible} onClick={() => setVisible(v => !v)}>{visible ? <EyeOff size={17} /> : <Eye size={17} />}</button></span></div>;
}
export function Login({ session }: { session?: Session | null }) {
  const [mode, setMode] = useState<"signin" | "setup" | "recovery">(location.hash.startsWith("#/join") ? "setup" : "signin");
  return <AuthLayout><div className="auth-form-heading"><div className="eyebrow">THE SCOUT WORKSPACE</div><h1>{mode === "signin" ? <>Good to have<br />you back.</> : mode === "setup" ? <>Join your team.</> : <>Let’s get<br />you back in.</>}</h1><p>{mode === "signin" ? "Sign in. Pick up the next signal." : mode === "setup" ? "Create your account with your @247vc.in work email." : "Your administrator can help you reset your Scout password."}</p></div>
    {session && <p className="auth-session">Signed in as {session.user.email}. <a href={link("desk")}>Continue to workspace <ArrowUpRight size={12} /></a></p>}
    <div className="auth-tabs" role="tablist" aria-label="Workspace access"><button role="tab" id="signin-tab" aria-selected={mode !== "setup"} aria-controls="auth-form-panel" onClick={() => setMode("signin")}>Sign in</button><button role="tab" id="setup-tab" aria-selected={mode === "setup"} aria-controls="auth-form-panel" onClick={() => setMode("setup")}>Create account</button></div>
    <div id="auth-form-panel" role="tabpanel" aria-labelledby={mode === "setup" ? "setup-tab" : "signin-tab"} className="auth-form-panel" key={mode}>
      {mode === "signin" ? <SignIn recover={() => setMode("recovery")} /> : mode === "setup" ? <JoinTeam /> : <Recover back={() => setMode("signin")} />}
    </div>
  </AuthLayout>;
}
function SignIn({ recover }: { recover: () => void }) {
  const action = useAction();
  return <form className="auth-form" onSubmit={event => { event.preventDefault(); const data = new FormData(event.currentTarget);
    void action.run(async () => { const { error } = await db.auth.signInWithPassword({ email: String(data.get("email")).trim(), password: String(data.get("password")) }); if (error) throw error; if (["#/welcome", "#/join"].includes(location.hash)) location.hash = link("desk"); }); }}>
    <label>Work email<input name="email" required type="email" autoComplete="username" spellCheck={false} placeholder="you@247vc.in" maxLength={254} /></label>
    <PasswordField name="password" label="Password" />
    <button type="button" className="auth-text-button" onClick={recover}>Forgot password?</button>
    <Feedback {...action} error={action.error || (!configured ? "Scout’s connection is not configured yet." : "")} />
    <ActionButton className="primary wide" disabled={action.busy || !configured}>{action.busy ? "Signing in…" : "Sign in to Scout"}<ArrowUpRight size={17} aria-hidden="true" /></ActionButton>
    <p className="auth-helper">New to Scout? Choose <strong>Create account</strong> above.</p>
  </form>;
}
function JoinTeam() {
  const action = useAction();
  return <form className="auth-form" onSubmit={event => { event.preventDefault(); const form = event.currentTarget, data = new FormData(form);
    void action.run(async () => {
      const address = teamSignupEmail(String(data.get("email") || "")), password = String(data.get("password") || "");
      if (password.length < 12) throw Error("Use at least 12 characters for your password.");
      const { data: result, error } = await db.auth.signUp({ email: address, password });
      if (error) throw error;
      form.reset();
      if (!result.session) throw Error("An account may already exist for this address. Use Sign in, or ask your administrator to reset its password.");
      location.hash = link("desk");
    }); }}>
    <label>Work email<input name="email" type="email" autoComplete="username" spellCheck={false} required maxLength={254} placeholder="you@247vc.in" /></label>
    <PasswordField name="password" label="Password" creating />
    <Feedback {...action} error={action.error || (!configured ? "Scout’s connection is not configured yet." : "")} />
    <ActionButton className="primary wide" disabled={action.busy || !configured}>{action.busy ? "Creating account…" : "Create account"}<ArrowUpRight size={17} aria-hidden="true" /></ActionButton>
    <p className="auth-helper">Use your @247vc.in work email and choose a password. You can enter Scout immediately; no verification email is needed.</p>
  </form>;
}
function Recover({ back }: { back: () => void }) {
  return <div className="auth-form"><p>Ask your Scout administrator to reset your password. You do not need an email verification link.</p><button type="button" className="auth-text-button" onClick={back}>Back to sign in</button></div>;
}
export function SetPassword({ session, token, finish }: { session: Session | null; token?: SetupToken | null; finish: () => void }) {
  const action = useAction(), verified = useRef(false);
  return <AuthLayout><div className="auth-form-heading"><div className="eyebrow">MAKE IT YOURS</div><h1>Your workspace.<br />Your password.</h1><p>{!token && session?.user.email ? <>Set your password for {session.user.email}.</> : "Choose a password to finish setting up your Scout account."}</p></div>
    <form className="auth-form" onSubmit={event => { event.preventDefault(); const data = new FormData(event.currentTarget);
      void action.run(async () => { const password = String(data.get("password"));
        if (password.length < 12) throw Error("Use at least 12 characters.");
        if (password !== data.get("confirm")) throw Error("The passwords must match.");
        if (token && !verified.current) { const { error } = await db.auth.verifyOtp({ token_hash: token.token, type: token.type }); if (error) throw Error("This setup link has expired or was already used. Ask your administrator for a new invitation."); verified.current = true; history.replaceState(null, "", link("set-password")); }
        const { error } = await db.auth.updateUser({ password }); if (error) throw error;
        (event.target as HTMLFormElement).reset(); finish();
      }); }}>
      <PasswordField name="password" label="New password" creating /><PasswordField name="confirm" label="Confirm password" creating confirm />
      <p className="auth-password-hint"><Check size={14} /> At least 12 characters. Make it unique to Scout.</p>
      <Feedback {...action} /><ActionButton className="primary wide" disabled={action.busy || !configured}>{action.busy ? "Setting up…" : "Save password & enter Scout"}<ArrowUpRight size={17} /></ActionButton>
      <p className="auth-helper">Your password is handled by Scout’s authentication service. Your team cannot see it.</p>
      {token && <a className="auth-text-button" href={link("welcome")}>Back to sign in</a>}
      {session && !token && <button type="button" className="auth-text-button" disabled={action.busy} onClick={() => void action.run(async () => { const { error } = await db.auth.signOut(); if (error) throw error; finish(); })}>Sign out</button>}
    </form>
  </AuthLayout>;
}
