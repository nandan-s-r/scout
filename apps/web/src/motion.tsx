import { Pause, Play, Crosshair } from "lucide-react";
import { setMotionEnabled, systemReducesMotion, useMotionEnabled } from "./motion-preference";
import Aurora from "./components/react-bits/Aurora";
import CountUp from "./components/react-bits/CountUp";

export function MotionControl({ compact = false }: { compact?: boolean }) {
  const enabled = useMotionEnabled();
  const reduced = systemReducesMotion();
  return <button type="button" className={"motion-control" + (compact ? " compact" : "")}
    aria-label={reduced ? "Motion reduced by system preference" : enabled ? "Pause animations" : "Play animations"}
    aria-pressed={enabled} disabled={reduced} title={reduced ? "Your system has reduced motion enabled." : undefined}
    onClick={() => setMotionEnabled(!enabled)}>
    {enabled ? <Pause size={13} aria-hidden="true" /> : <Play size={13} aria-hidden="true" />}
    <span>{enabled ? "Motion on" : "Motion off"}</span>
  </button>;
}

/** Real React Bits Aurora. The gradient underneath is its no-WebGL fallback. */
export function SignalVisual() {
  const enabled = useMotionEnabled();
  return <div className="research-scene" aria-hidden="true" data-scene-motion={enabled ? "on" : "off"}>
    <Aurora colorStops={["#294538", "#6f8b5f", "#d2e1ac"]} speed={.4} height={.6} amplitude={.9}
      glow={.35} blend={.7} layers={2} direction="bottom" intro={false} dpr={1} paused={!enabled} mouseInteraction={enabled} />
    <div className="scene-grid" />
    <div className="research-emblem">
      <div className="emblem-eyebrow">LOOK A LITTLE CLOSER</div>
      <div className="emblem-target"><Crosshair size={94} strokeWidth={.6} /></div>
      <div className="emblem-caption">Beyond the obvious.</div>
      <div className="emblem-tags"><span>INDIA</span><span>DEEP TECH</span><span>EARLY STAGE</span></div>
    </div>
  </div>;
}
export function MetricNumber({ value }: { value: number }) {
  const enabled = useMotionEnabled();
  return <strong className="metric-number" aria-label={value.toLocaleString()}>
    <span aria-hidden="true">{enabled ? <CountUp key={value} to={value} duration={1.1} delay={.05} separator="," trigger="load" /> : value.toLocaleString()}</span>
  </strong>;
}
