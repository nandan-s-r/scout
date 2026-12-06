import { Download } from "lucide-react";
import { AnalystRequestError, invoke, useAction, type Context } from "./data";
import { Feedback } from "./ui";

export function downloadText(body: string, mime: string, filename: string) {
  const url = URL.createObjectURL(new Blob([body], { type: mime }));
  const link = document.createElement("a");
  link.href = url;
  link.download = filename;
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}

export function csvCell(value: unknown) {
  const text = String(value ?? "");
  // Spreadsheet apps interpret leading formula markers even inside a quoted CSV field.
  const safe = /^[\s]*[=+@-]|^[\t\r\n]/.test(text) ? "'" + text : text;
  return '"' + safe.replaceAll('"', '""') + '"';
}

export function ExportCompanies({
  ctx,
  companyIds,
}: {
  ctx: Context;
  companyIds: string[];
}) {
  const action = useAction();
  async function exportPage() {
    const records = await invoke<Record<string, unknown>[]>(
      ctx,
      "research-export",
      {
        kind: "companies",
        company_ids: companyIds,
      },
    );
    const fields = [
      "company_id",
      "name",
      "domain",
      "status",
      "assessment_date",
      "updated_at",
    ];
    const lines = [
      fields.join(","),
      ...records.map((row) => fields.map((f) => csvCell(row[f])).join(",")),
    ];
    downloadText(
      lines.join("\r\n") + "\r\n",
      "text/csv;charset=utf-8",
      "scout-companies.csv",
    );
  }
  return (
    <div>
      <button
        disabled={action.busy || !companyIds.length}
        onClick={() => action.run(exportPage)}
      >
        <Download size={15} /> Export page as CSV
      </button>
      <Feedback {...action} />
    </div>
  );
}

type ProfileCursor = { revision: string; offset: number };
type ProfilePage = {
  company: { id: string };
  claims: { claim_id: string }[];
  additional_claims_available: boolean;
  total_claims?: number;
  next_cursor?: ProfileCursor;
};

async function completeProfile(ctx: Context, companyId: string) {
  const input = { kind: "profile", company_id: companyId };
  for (let attempt = 1; ; attempt++) {
    let cursor: ProfileCursor | undefined;
    const seen = new Set<string>();
    try {
      const result = await invoke<ProfilePage>(ctx, "research-export", input);
      let page = result;
      for (;;) {
        if (page.company.id !== companyId || page.total_claims !== result.total_claims)
          throw new Error("Profile changed during download. Export again.");
        for (const { claim_id } of page.claims) {
          if (!claim_id || seen.has(claim_id)) throw new Error("Duplicate or missing claim in profile export.");
          seen.add(claim_id);
        }
        if (page !== result) result.claims.push(...page.claims);
        if (!page.additional_claims_available) {
          if (result.total_claims !== undefined && seen.size !== result.total_claims)
            throw new Error("The profile export is incomplete.");
          delete result.next_cursor;
          result.additional_claims_available = false;
          return result;
        }
        const next = page.next_cursor;
        if (!page.claims.length || !next?.revision || next.offset !== seen.size
          || (cursor && cursor.revision !== next.revision))
          throw new Error("The server returned an incomplete profile without a valid next page.");
        cursor = next;
        page = await invoke<ProfilePage>(ctx, "research-export", { ...input, cursor });
      }
    } catch (error) {
      if (!cursor || attempt >= 3 || !(error instanceof AnalystRequestError) || error.code !== "idempotency_conflict")
        throw error;
    }
  }
}

export function ExportProfile({
  ctx,
  companyId,
}: {
  ctx: Context;
  companyId: string;
}) {
  const action = useAction();
  async function exportProfile() {
    const profile = await completeProfile(ctx, companyId);
    downloadText(
      JSON.stringify(profile, null, 2),
      "application/json",
      "scout-profile-" + companyId + ".json",
    );
  }
  return (
    <div>
      <button disabled={action.busy} onClick={() => action.run(exportProfile)}>
        <Download size={15} /> Export evidence
      </button>
      <Feedback {...action} />
    </div>
  );
}
