import { useEffect, type CSSProperties } from "react";
import { ArrowRight, Atom, BatteryCharging, Bot, Cpu, Crosshair, Rocket, Satellite, UserRound } from "lucide-react";
import { ActionButton } from "./animated-ui";
import { useMotionEnabled } from "./motion-preference";
import Aurora from "./components/react-bits/Aurora";
import "./entry-intro.css";

const INTRO_DURATION_MS = 10_000;
const signals = [
  { x: 12, y: 28, Icon: Rocket, label: "SPACE", kind: "rocket" },
  { x: 29, y: 10, Icon: UserRound, label: "FOUNDERS", kind: "people" },
  { x: 70, y: 10, Icon: Cpu, label: "COMPUTE", kind: "chip" },
  { x: 88, y: 29, Icon: Bot, label: "ROBOTICS", kind: "robot" },
  { x: 90, y: 73, Icon: BatteryCharging, label: "ENERGY", kind: "energy" },
  { x: 71, y: 91, Icon: UserRound, label: "CONVICTION", kind: "people" },
  { x: 28, y: 90, Icon: Atom, label: "NEW MATERIALS", kind: "atom" },
  { x: 10, y: 73, Icon: Satellite, label: "FRONTIERS", kind: "satellite" },
];

/** A ten-second welcome, once per page opening. No account data is used in the scene. */
export function EntryIntro({ onComplete }: { onComplete: () => void }) {
  const enabled = useMotionEnabled();
  useEffect(() => {
    if (!enabled) { onComplete(); return; }
    const timer = window.setTimeout(onComplete, INTRO_DURATION_MS);
    const key = (event: KeyboardEvent) => { if (event.key === "Escape") onComplete(); };
    window.addEventListener("keydown", key);
    return () => { window.clearTimeout(timer); window.removeEventListener("keydown", key); };
  }, [enabled, onComplete]);
  if (!enabled) return null;
  return <main className="entry-intro" aria-label="Scout introduction" style={{ "--entry-duration": `${INTRO_DURATION_MS}ms` } as CSSProperties}>
    <div className="entry-aurora" aria-hidden="true"><Aurora colorStops={["#080909", "#6e5426", "#d6b456"]} amplitude={1.05} speed={.35} layers={2} dpr={1} height={.7} opacity={.38} intro={false} mouseInteraction={false} /></div>
    <div className="entry-partner-background" aria-hidden="true"><img src="/247vc-logo-official.webp" alt="" width={500} height={175} decoding="async" fetchPriority="high" /></div>
    <header className="entry-header"><span className="entry-firm">247VC <i>/</i> THE RESEARCH WORKSPACE</span><ActionButton className="entry-skip" onClick={onComplete}>Skip intro <ArrowRight size={14} aria-hidden="true" /></ActionButton></header>
    <div className="entry-stage">
      <div className="entry-stars" aria-hidden="true">{[0, 1, 2, 3, 4, 5].map(i => <span key={i} />)}</div>
      <svg className="entry-connections" viewBox="0 0 1000 600" preserveAspectRatio="none" aria-hidden="true">{signals.map((signal, i) => <line key={signal.label} x1={signal.x * 10} y1={signal.y * 6} x2="500" y2="300" pathLength="1" style={{ "--person-delay": `${i * 80}ms` } as CSSProperties} />)}</svg>
      <div className="entry-halo halo-outer" aria-hidden="true" /><div className="entry-halo halo-inner" aria-hidden="true" />
      <div className="entry-people" aria-hidden="true">{signals.map(({ x, y, Icon, label, kind }, i) => <div key={label} className={`entry-person entry-person--${kind}`} style={{ "--person-x": `${x - 50}cqw`, "--person-y": `${y - 50}cqh`, "--person-delay": `${i * 80}ms` } as CSSProperties}><span className="entry-object"><Icon size={25} strokeWidth={1.2} /></span><span className="person-ping" /><span className="entry-object-label">{label}</span></div>)}</div>
      <div className="entry-opening-copy" aria-hidden="true"><span className="entry-kicker">EXTRAORDINARY STARTS TOGETHER</span><div>Many minds.<br /><em>One shared edge.</em></div></div>
      <div className="entry-brand"><Crosshair className="entry-mark" size={45} strokeWidth={.9} aria-hidden="true" /><h1>Scout</h1><p>Follow the signal. Find the extraordinary.</p></div>
    </div>
    <footer className="entry-footer"><span>PEOPLE. QUESTIONS. CONVICTION.</span><div className="entry-progress" aria-hidden="true"><span /></div><span>YOUR NEXT CHAPTER IS OPENING</span></footer>
    <p className="entry-sr" role="status">Opening Scout. Your sign-in page appears in ten seconds. You can skip this introduction.</p>
  </main>;
}
