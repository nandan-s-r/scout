import { Download } from "lucide-react";
import { useState } from "react";
import { invoke, useAction, type Context } from "./data";
import { csvCell, downloadText } from "./exports";
import { Feedback, Panel } from "./ui";

type Usage = {
  provider_group: string;
  resource_group: string;
  resource_attempts: number;
  charged_units: number;
  pending_units: number;
  uncertain_units: number;
  uncharged_attempts: number;
};
type Report = {
  week_start: string;
  week_end: string;
  timezone: string;
  generated_at: string;
  contains_authored_fixtures: boolean;
  screening: {
    active_companies: number; qualified: number; review: number; rejected: number;
    dimensions_with_evidence: number; dimensions_total: number; evidence_coverage_percent: number | null;
  };
  usage: Usage[];
  undated_resource_attempts: number;
  oldest_queued_job: { job_id: string; created_at: string; age_seconds: number } | null;
  workers: { recent: number; overdue: number; never_connected: number; disabled: number };
};

function weeklyCsv(report: Report) {
  const lines = [["week_start", "week_end", "timezone", "generated_at", "period", "section", "metric", "provider", "resource", "value"]];
  function row(period: string, section: string, metric: string, value: unknown, provider = "", resource = "") {
    lines.push([report.week_start, report.week_end, report.timezone, report.generated_at, period, section, metric, provider, resource, String(value ?? "")]);
  }
  row("at_export", "workspace", "contains_authored_fixtures", report.contains_authored_fixtures);
  row("selected_week", "screening", "active_companies", report.screening.active_companies);
  for (const key of ["qualified", "review", "rejected", "dimensions_with_evidence", "dimensions_total", "evidence_coverage_percent"] as const) {
    row("current_for_weekly_cohort", "screening", key, report.screening[key]);
  }
  row("reserved_in_week", "usage", "resource_attempts", report.usage.reduce((n, r) => n + r.resource_attempts, 0));
  for (const u of report.usage) {
    for (const key of ["resource_attempts", "charged_units", "pending_units", "uncertain_units", "uncharged_attempts"] as const)
      row("reserved_in_week_current_settlement", "usage", key, u[key], u.provider_group, u.resource_group);
  }
  row("all_time_date_unknown", "usage", "undated_resource_attempts", report.undated_resource_attempts);
  row("at_export", "queue", "oldest_queued_job_id", report.oldest_queued_job?.job_id);
  row("at_export", "queue", "oldest_queued_job_created_at", report.oldest_queued_job?.created_at);
  row("at_export", "queue", "oldest_queued_job_age_seconds", report.oldest_queued_job?.age_seconds);
  for (const [key, count] of Object.entries(report.workers)) row("at_export", "workers", key, count);
  return lines.map(line => line.map(csvCell).join(",")).join("\r\n") + "\r\n";
}

export function WeeklyOperations({ ctx }: { ctx: Context }) {
  const action = useAction();
  const today = new Intl.DateTimeFormat("en-CA", {
    timeZone: "Asia/Kolkata", year: "numeric", month: "2-digit", day: "2-digit",
  }).format(new Date());
  const [day, setDay] = useState(today);
  return (
    <Panel title="Weekly operations report">
      <div className="padded">
        <p>Choose a date in the Monday–Sunday week in India. The CSV includes current screening outcomes for companies assessed or reviewed that week, evidence coverage and provider use. Queue and worker availability are measured at download.</p>
        <form className="row-form" onSubmit={event => {
          event.preventDefault();
          void action.run(async () => {
            const report = await invoke<Report>(ctx, "research-export", {kind: "weekly_operations", week_of: day});
            downloadText(weeklyCsv(report), "text/csv;charset=utf-8", `scout-weekly-${report.week_start}.csv`);
          });
        }}>
          <label>Week containing<input type="date" value={day} onChange={e => setDay(e.target.value)} required max={today} /></label>
          <button disabled={action.busy}><Download size={15} /> Download weekly CSV</button>
        </form>
        <Feedback {...action} />
      </div>
    </Panel>
  );
}
