import {
  ArrowLeft,
  ArrowRight,
  Crosshair,
  RefreshCw,
} from "lucide-react";
import type { ReactNode } from "react";
import { human } from "./data";
import { Surface } from "./animated-ui";
export function Brand() {
  return (
    <span className="brand">
      <span className="brand-product"><Crosshair size={23} strokeWidth={1.6} aria-hidden="true" />Scout</span>
      <span className="brand-subtitle">Research workspace</span>
    </span>
  );
}
export function Header({
  section,
  title,
  sub,
  children,
}: {
  section: string;
  title: string;
  sub?: string;
  children?: ReactNode;
}) {
  return (
    <header className="page-header">
      <div>
        <div className="eyebrow">{section}</div>
        <h1>{title}</h1>
        {sub && <p>{sub}</p>}
      </div>
      {children}
    </header>
  );
}
export function Panel({
  title,
  aside,
  children,
  className = "",
}: {
  title: string;
  aside?: ReactNode;
  children: ReactNode;
  className?: string;
}) {
  return (
    <section className={"panel " + className}>
      <Surface className="panel-surface">
      <header className="panel-header">
        <h2>{title}</h2>
        {aside}
      </header>
      {children}
      </Surface>
    </section>
  );
}
export function Empty({ children }: { children: ReactNode }) {
  return (
    <div className="empty">
      <span className="empty-symbol" aria-hidden="true"><Crosshair size={22} /></span>
      <span>{children}</span>
    </div>
  );
}
export function Busy() {
  return (
    <div role="status" aria-live="polite" className="loading-state">
      <span className="loading-bars" aria-hidden="true"><i /><i /><i /></span>
      <span>Loading records…</span>
    </div>
  );
}
export function Feedback({
  error,
  notice,
}: {
  error?: string;
  notice?: string;
}) {
  return (
    <>
      {error && (
        <p className="error" role="alert">
          {error}
        </p>
      )}
      {notice && (
        <p className="success" role="status">
          {notice}
        </p>
      )}
    </>
  );
}
export function Load<T>({
  state,
  children,
}: {
  state: { data?: T; error?: string; refresh: () => void };
  children: (value: T) => ReactNode;
}) {
  if (state.error)
    return (
      <div className="padded">
        <Feedback error={state.error} />
        <button type="button" className="subtle" onClick={state.refresh}>
          <RefreshCw size={14} /> Retry
        </button>
      </div>
    );
  return state.data === undefined ? <Busy /> : <>{children(state.data)}</>;
}
export function Badge({ value }: { value: string }) {
  return (
    <span className={"badge state-" + value.replace(/[^\w-]/g, "")}
      title={value === "partial" ? "Some research or evidence remains incomplete." : undefined}>
      {human(value)}
    </span>
  );
}
export function Pager({
  page,
  set,
  more,
}: {
  page: number;
  set: (x: number) => void;
  more: boolean;
}) {
  return page > 0 || more ? (
    <div className="pager">
      <button
        type="button"
        className="subtle"
        disabled={!page}
        onClick={() => set(page - 1)}
      >
        <ArrowLeft size={14} /> Previous
      </button>
      <span>Page {page + 1}</span>
      <button
        type="button"
        className="subtle"
        disabled={!more}
        onClick={() => set(page + 1)}
      >
        Next <ArrowRight size={14} />
      </button>
    </div>
  ) : null;
}
export function ResultTable({
  head,
  children,
}: {
  head: string[];
  children: ReactNode;
}) {
  return (
    <div className="table-wrap">
      <table>
        <thead>
          <tr>
            {head.map((x) => (
              <th key={x}>{x}</th>
            ))}
          </tr>
        </thead>
        <tbody>{children}</tbody>
      </table>
    </div>
  );
}
