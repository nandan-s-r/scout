import { useEffect, useState } from "react";
import {
  human,
  rows,
  safeUrl,
  showValue,
  table,
  useLoad,
  when,
  type Context,
} from "./data";
import { Empty, Load, Pager } from "./ui";

type Option = {
  id: string;
  field_path: string;
  value: unknown;
  source_role: string;
  origin_company_id?: string;
  origin_name?: string;
  origin_family: string | null;
  status: string;
  quote: string;
  canonical_url: string;
  retrieved_at: string;
};
const fields =
  "id,field_path,value,source_role,origin_family,status,quote,canonical_url,retrieved_at";
export function EvidenceSelection({
  ctx,
  company,
  ids,
  onChange,
  dimension,
  topicAssessment,
  positiveTopicOnly,
  label,
}: {
  ctx: Context;
  company: string;
  ids: string[];
  onChange?: (ids: string[]) => void;
  dimension?: string;
  topicAssessment?: string;
  positiveTopicOnly?: boolean;
  label: string;
}) {
  const [page, setPage] = useState(0);
  const [open, setOpen] = useState(false);
  const [filter, setFilter] = useState("");
  const [fieldQuery, setFieldQuery] = useState("");
  useEffect(() => {
    const timer = setTimeout(() => { setPage(0); setFieldQuery(filter.trim()); }, 200);
    return () => clearTimeout(timer);
  }, [filter]);
  const data = useLoad(async () => {
    if (!open || (!onChange && !ids.length)) return [];
    const q = table(
      ctx,
      topicAssessment ? "assessment_topic_evidence" : dimension ? "qualification_evidence_options" : "profile_evidence_options",
      dimension ? fields + ",origin_company_id,origin_name" : fields,
    )
      .eq("company_id", company)
      .order("field_path")
      .order("id");
    if (topicAssessment) q.eq("assessment_id", topicAssessment);
    if (positiveTopicOnly) q.eq("supports_positive",true);
    if (dimension) q.eq("dimension", dimension);
    if (onChange && fieldQuery) {
      const words = fieldQuery.toLowerCase().split(/[^a-z0-9]+/).filter(Boolean);
      if (words.length) q.ilike("field_path", "%" + words.join("%") + "%");
    }
    return rows<Option>(
      onChange ? q.range(page * 8, page * 8 + 8) : q.in("id", ids),
    );
  }, [
    ctx.workspace,
    company,
    dimension,
    topicAssessment,
    positiveTopicOnly,
    fieldQuery,
    page,
    open,
    Boolean(onChange),
    onChange ? "" : ids.join(","),
  ]);
  return (
    <details className="padded" onToggle={(e) => setOpen(e.currentTarget.open)}>
      <summary>
        {label} · {ids.length} selected
      </summary>
      {onChange && open && <label>
        Filter evidence fields
        <input type="search" value={filter} onChange={event => setFilter(event.target.value)}
          onKeyDown={event => { if (event.key === "Enter") event.preventDefault(); }} />
      </label>}
      <Load state={data}>
        {(items) => (
          <>
            {items.length === 0 && <Empty>No linked evidence available.</Empty>}
            {(onChange ? items.slice(0, 8) : items).map((x) => (
              <article className="padded" key={x.id}>
                {onChange && (
                  <input
                    type="checkbox"
                    aria-label={label + " · " + human(x.field_path)}
                    checked={ids.includes(x.id)}
                    disabled={!ids.includes(x.id) && ids.length >= 20}
                    onChange={(e) =>
                      onChange(
                        e.target.checked
                          ? [...ids, x.id]
                          : ids.filter((id) => id !== x.id),
                      )
                    }
                  />
                )}{" "}
                <strong>{human(x.field_path)}</strong> · {showValue(x.value)}
                {x.origin_company_id && x.origin_company_id !== company && (
                  <p>Recorded on <a href={"#/company/" + x.origin_company_id}>{x.origin_name}</a></p>
                )}
                <blockquote>{x.quote}</blockquote>
                <small>
                  {human(x.source_role)} · {x.origin_family || "Origin unknown"}{" "}
                  · {human(x.status)} · {when(x.retrieved_at)}
                </small>{" "}
                {safeUrl(x.canonical_url) && (
                  <a
                    href={safeUrl(x.canonical_url)}
                    target="_blank"
                    rel="noreferrer"
                  >
                    Source
                  </a>
                )}
              </article>
            ))}
            {!onChange && ids.length > items.length && (
              <p>Some cited evidence is unavailable.</p>
            )}
            {onChange && (
              <Pager page={page} set={setPage} more={items.length > 8} />
            )}
          </>
        )}
      </Load>
    </details>
  );
}
