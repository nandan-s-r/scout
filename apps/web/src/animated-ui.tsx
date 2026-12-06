import type { ReactNode } from "react";
import { RippleButton, RippleButtonRipples, type RippleButtonProps } from "@animate-ui/react/primitives/buttons/ripple";
import { MotionConfig } from "motion/react";
import { useMotionEnabled } from "./motion-preference";
import BlurText from "./components/react-bits/BlurText";
import SpotlightCard from "./components/react-bits/SpotlightCard";

export function ActionButton({ children, ...props }: Omit<RippleButtonProps, "children" | "asChild"> & { children: ReactNode }) {
  const enabled = useMotionEnabled();
  return <MotionConfig reducedMotion={enabled ? "user" : "always"}>
    <RippleButton {...props} tapScale={enabled ? .97 : 1} hoverScale={1}>
      {children}{enabled && <RippleButtonRipples color="rgba(255,255,255,.45)" aria-hidden="true" />}
    </RippleButton>
  </MotionConfig>;
}
export function RevealText({ text, className = "" }: { text: string; className?: string }) {
  const enabled = useMotionEnabled();
  return enabled ? <BlurText text={text} className={className} delay={65} blur={6} distance={12} stepDuration={.25} direction="bottom" trigger="load" />
    : <span className={className}>{text}</span>;
}
export function Surface({ children, className = "" }: { children: ReactNode; className?: string }) {
  const enabled = useMotionEnabled();
  return <SpotlightCard className={className} disabled={!enabled} theme="light" spotlightColor="#8ea86b" intensity={.25} borderGlow={.32} proximity={0} smoothing={.15} flare={false}>{children}</SpotlightCard>;
}
