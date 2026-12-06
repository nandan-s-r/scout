import { lazy, Suspense, useState } from "react";
import type { Context } from "./data";
import { Busy } from "./ui";

const Memos = lazy(() => import("./company-memos").then((m) => ({ default: m.CompanyMemos })));
const Scenarios = lazy(() => import("./company-scenarios").then((m) => ({ default: m.CompanyScenarios })));

export function CompanyWorkbench({ ctx, company, name }: { ctx: Context; company: string; name: string }) {
  const [section, setSection] = useState<"Memos" | "Scenarios">("Memos");
  return (
    <>
      <div className="segments" role="group" aria-label="Investment workbench">
        {(["Memos", "Scenarios"] as const).map((item) => (
          <button
            key={item}
            type="button"
            className={section === item ? "selected" : ""}
            aria-pressed={section === item}
            onClick={() => setSection(item)}
          >
            {item}
          </button>
        ))}
      </div>
      <Suspense fallback={<Busy />}>
        {section === "Memos" ? (
          <Memos ctx={ctx} company={company} name={name} />
        ) : (
          <Scenarios ctx={ctx} company={company} />
        )}
      </Suspense>
    </>
  );
}
