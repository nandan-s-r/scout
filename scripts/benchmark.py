"""Freeze a discovery sample through Scout's authenticated exports and score independent labels."""

import argparse
import csv
import hashlib
import json
import os
import re
import tempfile
from datetime import UTC, date, datetime
from pathlib import Path
from urllib.error import HTTPError
from urllib.parse import urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener
from uuid import UUID

DIMENSIONS = (
    "company_identity",
    "india_base",
    "incorporation_age",
    "current_stage",
    "subtheme_relevance",
    "product_startup",
)
SIGNOFF = ["as_of", "reviewer", "reviewed_on", "source_url", "source_date", "rationale"]
DECISIONS = {"Reviewed qualified": "positive", "Outside mandate": "negative"}


def csv_rows(path):
    with path.open(encoding="utf-8-sig", newline="") as f:
        return list(csv.DictReader(f))


def write_csv(path, fields, rows):
    with path.open("x", encoding="utf-8", newline="") as f:
        writer = csv.DictWriter(f, fields)
        writer.writeheader()
        writer.writerows(rows)


def valid_url(value):
    parts = urlsplit(value)
    return parts.scheme in {"http", "https"} and bool(parts.hostname)


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class ProfileChanged(ValueError):
    pass


class Session:
    def __init__(self, base, key, token, workspace):
        parts = urlsplit(base)
        if not (
            parts.scheme == "https"
            or (parts.scheme == "http" and parts.hostname in {"localhost", "127.0.0.1", "::1"})
        ):
            raise ValueError("Use HTTPS or a loopback development endpoint")
        self.base = base.rstrip("/")
        self.headers = {
            "apikey": key,
            "authorization": "Bearer " + token,
            "x-workspace-id": str(UUID(workspace)),
            "content-type": "application/json",
        }
        self.workspace = workspace
        self.client = build_opener(NoRedirect())

    def call(self, path, payload=None):
        req = Request(
            self.base + path,
            data=json.dumps(payload).encode() if payload is not None else None,
            headers=self.headers,
        )
        try:
            with self.client.open(req, timeout=40) as result:
                return json.load(result)
        except HTTPError as exc:
            if exc.code == 409 and path == "/functions/v1/research-export":
                try:
                    code = json.loads(exc.read(8192)).get("error", {}).get("code")
                except (ValueError, AttributeError):
                    code = None
                if code == "idempotency_conflict":
                    raise ProfileChanged("Profile changed during export") from None
            raise ValueError(f"Scout returned HTTP {exc.code} at {path.split('?')[0]}") from None

    def rows(self, table, fields, **filters):
        rows = []
        while True:
            query = {
                "select": fields,
                "workspace_id": "eq." + self.workspace,
                "order": "id",
                "offset": len(rows),
                "limit": 100,
                **filters,
            }
            page = self.call(f"/rest/v1/{table}?" + urlencode(query))
            rows.extend(page)
            if len(page) < 100:
                return rows

    def export(self, kind, **fields):
        return self.call("/functions/v1/research-export", {"kind": kind, **fields})


def complete_profile(session, company_id):
    for attempt in range(3):
        cursor = None
        seen = set()
        try:
            result = page = session.export("profile", company_id=company_id)
            while True:
                if page["company"]["id"] != company_id or page.get("total_claims") != result.get("total_claims"):
                    raise ValueError("Profile export changed identity or claim count")
                for claim in page["claims"]:
                    cid = claim["claim_id"]
                    if not cid or cid in seen:
                        raise ValueError("Duplicate or missing claim in profile export")
                    seen.add(cid)
                if page is not result:
                    result["claims"].extend(page["claims"])
                if not page["additional_claims_available"]:
                    if "total_claims" in result and len(seen) != result["total_claims"]:
                        raise ValueError("Profile export is incomplete")
                    result.pop("next_cursor", None)
                    result["additional_claims_available"] = False
                    return result
                next_cursor = page.get("next_cursor") or {}
                if (not page["claims"] or not next_cursor.get("revision") or next_cursor.get("offset") != len(seen)
                        or (cursor is not None and cursor["revision"] != next_cursor["revision"])):
                    raise ValueError("Profile export is incomplete: missing or invalid next page")
                cursor = next_cursor
                page = session.export("profile", company_id=company_id, cursor=cursor)
        except ProfileChanged:
            if cursor is None or attempt == 2:
                raise


def session_for(args):
    if args.local_state:
        from local import API, request, settings

        account = json.loads((args.local_state / "login.json").read_text())
        key = settings()["PUBLISHABLE_KEY"]
        token = request(
            "/auth/v1/token?grant_type=password", {k: account[k] for k in ("email", "password")}, key
        )["access_token"]
        return Session(API, key, token, account["workspace_id"])
    if not args.workspace:
        raise ValueError("--workspace is required for a hosted session")
    return Session(
        os.environ["SCOUT_SUPABASE_URL"],
        os.environ["SCOUT_PUBLISHABLE_KEY"],
        os.environ["SCOUT_USER_ACCESS_TOKEN"],
        args.workspace,
    )


def source_manifest(path):
    rows = csv_rows(path)
    keys = set()
    for row in rows:
        if (
            not row["entity_key"]
            or row["entity_key"] in keys
            or not row["name"]
            or not valid_url(row["source_url"])
        ):
            raise ValueError("Manifest requires unique entity keys, names and source URLs")
        date.fromisoformat(row["source_date"])
        keys.add(row["entity_key"])
    return rows


def snapshot(session, job, universe):
    parents = session.rows("research_jobs", "id,kind,state", id="eq." + job)
    if (
        len(parents) != 1
        or parents[0]["kind"] != "discovery"
        or parents[0]["state"] not in {"completed", "partial"}
    ):
        raise ValueError("Select a finished discovery job visible to this analyst")
    children = session.rows("research_jobs", "id,company_id,state", parent_job_id="eq." + job)
    if any(c["state"] not in {"completed", "partial", "cancelled", "failed"} for c in children):
        raise ValueError("Wait for the child screens to finish before freezing the sample")
    names = session.rows(
        "claims",
        "id,subject_id",
        job_id="eq." + job,
        subject_type="eq.company",
        field_path="eq.name",
        status="in.(excerpt_grounded,analyst_confirmed,disputed,rejected)",
    )
    ids = sorted({row["subject_id"] for row in names} | {row["company_id"] for row in children})
    companies = []
    claims = {}
    for start in range(0, len(ids), 100):
        requested = ids[start : start + 100]
        batch = session.export("companies", company_ids=requested)
        if sorted(row["company_id"] for row in batch) != requested:
            raise ValueError("Company export does not match the discovery cohort; no sample was frozen")
        companies.extend(batch)
    for company in companies:
        cid = company["company_id"]
        profile = complete_profile(session, cid)
        if "screening" in profile:
            # The company list may predate this profile. Freeze its visible status,
            # effective dimensions and identity from the same export snapshot.
            summary = profile["screening"]
            company.update(name=profile["company"]["name"], domain=profile["company"]["domain"],
                updated_at=profile["company"]["updated_at"], status=summary["status"],
                assessment_date=summary["assessment_date"], dimensions=summary["dimensions"])
        else:
            company["dimensions"] = (profile["latest_assessment"] or {}).get("dimensions", {})
        for claim in profile["claims"]:
            if claim["status"] == "rejected":
                continue
            entry = claims.setdefault(claim["claim_id"], {**claim, "companies": []})
            entry["companies"].append(cid)
    now = datetime.now(UTC)
    return {
        "version": 1,
        "captured_at": now.isoformat(),
        "as_of": now.date().isoformat(),
        "workspace_id": session.workspace,
        "discovery_job_id": job,
        "universe": universe,
        "companies": companies,
        "claims": list(claims.values()),
    }


def claim_type(c):
    field = c["field"].lower()
    if (
        field == "samarth.selection"
        or c["subject_type"] == "funding_event"
        or (c.get("value") or {}).get("kind") == "money"
        or re.search(
            r"funding|finance|financial|revenue|valuation|investment|grant|round|debt|equity|raised|capital",
            field,
        )
    ):
        return "finance"
    if "founder" in field or c["subject_type"] in {"person", "company_person_role"}:
        return "founder"
    return "other"


def export_sample(args):
    if args.out.exists():
        raise ValueError("Choose a fresh output directory to preserve the frozen sample and its labels")
    sample = snapshot(session_for(args), str(UUID(args.job)), source_manifest(args.manifest))
    args.out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.out.parent) as temp:
        tmp = Path(temp) / "sample"
        tmp.mkdir(mode=0o700)
        raw = (json.dumps(sample, indent=2) + "\n").encode("utf-8")
        (tmp / "sample.json").write_bytes(raw)
        (tmp / "sample.sha256").write_text(hashlib.sha256(raw).hexdigest() + "\n")
        # This packet omits Scout's eligibility decisions to allow a separate reviewer.
        packet = {
            "as_of": sample["as_of"],
            "companies": [
                {"id": c["company_id"], "name": c["name"], "domain": c["domain"]} for c in sample["companies"]
            ],
            "claims": [
                {
                    k: fact.get(k)
                    for k in ("claim_id", "companies", "subject_type", "subject_id", "field", "value", "event_date", "valid_from", "citations")
                }
                for fact in sample["claims"]
            ],
        }
        (tmp / "review_packet.json").write_text(json.dumps(packet, indent=2) + "\n")
        base = {"as_of": sample["as_of"]}
        write_csv(
            tmp / "labels.csv",
            ["company_id", "name", "eligibility", "false_merge", "legal_entity", *SIGNOFF],
            (
                {
                    "company_id": c["company_id"],
                    "name": c["name"],
                    "eligibility": "pending",
                    "false_merge": "pending",
                    **base,
                }
                for c in sample["companies"]
            ),
        )
        write_csv(
            tmp / "claim_labels.csv",
            ["claim_id", "field", "kind", "support", *SIGNOFF],
            (
                {
                    "claim_id": c["claim_id"],
                    "field": c["field"],
                    "kind": claim_type(c),
                    "support": "pending",
                    **base,
                }
                for c in sample["claims"]
            ),
        )
        write_csv(
            tmp / "source_labels.csv",
            ["entity_key", "name", "match", "company_id", *SIGNOFF],
            (
                {
                    "entity_key": r["entity_key"],
                    "name": r["name"],
                    "match": "pending",
                    "source_url": r["source_url"],
                    "source_date": r["source_date"],
                    **base,
                }
                for r in sample["universe"]
            ),
        )
        tmp.rename(args.out)
    return score(args.out)


def keyed(rows, key, expected):
    result = {r[key]: r for r in rows}
    if len(rows) != len(result) or set(result) != expected:
        raise ValueError(f"Missing, duplicate, or unexpected {key} rows")
    return result


def label(row, col, allowed, as_of):
    value = row[col]
    if value == "pending":
        return value
    if value not in allowed:
        raise ValueError(f"Invalid {col} {value!r}")
    if (
        any(not row.get(k, "").strip() for k in SIGNOFF)
        or row["as_of"] != as_of
        or not valid_url(row["source_url"])
    ):
        raise ValueError(f"{col} requires a reviewer, dated source, matching as-of date and rationale")
    if (
        not date.fromisoformat(row["source_date"])
        <= date.fromisoformat(as_of)
        <= date.fromisoformat(row["reviewed_on"])
    ):
        raise ValueError(f"Invalid review or source chronology for {col}")
    return value


def rate(n, d):
    return {"count": n, "denominator": d, "fraction": n / d if d else None}


def score(folder):
    raw = (folder / "sample.json").read_bytes()
    if hashlib.sha256(raw).hexdigest() != (folder / "sample.sha256").read_text().strip():
        raise ValueError("Frozen sample checksum differs")
    sample = json.loads(raw)
    if sample["version"] != 1:
        raise ValueError("Unsupported sample version")
    companies = {c["company_id"]: c for c in sample["companies"]}
    facts = {c["claim_id"]: c for c in sample["claims"]}
    labels = keyed(csv_rows(folder / "labels.csv"), "company_id", set(companies))
    supports = keyed(csv_rows(folder / "claim_labels.csv"), "claim_id", set(facts))
    matches = keyed(
        csv_rows(folder / "source_labels.csv"), "entity_key", {u["entity_key"] for u in sample["universe"]}
    )
    as_of = sample["as_of"]
    tp = judged_pos = pred_pos = abstain = covered = decided = merges = merge_judged = reviewed = 0
    eligible_outcomes = {"positive": 0, "negative": 0, "abstain": 0}
    ambiguous_pos = 0
    for cid, c in companies.items():
        r = labels[cid]
        eligibility = label(r, "eligibility", {"eligible", "ineligible", "ambiguous"}, as_of)
        merge = label(r, "false_merge", {"yes", "no", "unclear"}, as_of)
        if (eligibility != "pending" or merge != "pending") and not r["legal_entity"].strip():
            raise ValueError("Enter the reviewed legal identity or explain why it remains unresolved")
        reviewed += eligibility != "pending"
        decision = DECISIONS.get(c["status"], "abstain")
        if eligibility == "eligible":
            eligible_outcomes[decision] += 1
        abstain += decision == "abstain"
        if decision == "positive":
            pred_pos += 1
            tp += eligibility == "eligible"
            judged_pos += eligibility in {"eligible", "ineligible"}
            ambiguous_pos += eligibility == "ambiguous"
        merges += merge == "yes"
        merge_judged += merge in {"yes", "no"}
        for dim in DIMENSIONS:
            result = c["dimensions"].get(dim, {})
            covered += bool(result.get("evidence_claim_keys"))
            decided += result.get("state") in {"pass", "fail"}
    claim_counts = {
        k: {"total": 0, "supported": 0, "unsupported": 0, "unclear": 0, "pending": 0}
        for k in ("finance", "founder", "other")
    }
    for r in supports.values():
        kind = r["kind"]
        if kind not in claim_counts:
            raise ValueError("Claim kind must be finance, founder or other")
        verdict = label(r, "support", {"supported", "unsupported", "unclear"}, as_of)
        claim_counts[kind]["total"] += 1
        claim_counts[kind][verdict] += 1
    found = missing = unclear = pending = 0
    mapped_companies = {}
    for r in matches.values():
        verdict = label(r, "match", {"found", "missing", "unclear"}, as_of)
        if verdict == "found":
            if r["company_id"] not in companies:
                raise ValueError("A source match must cite an exported company ID")
            found += 1
            mapped_companies[r["company_id"]] = mapped_companies.get(r["company_id"], 0) + 1
        elif r["company_id"]:
            raise ValueError("Only confirmed matches can specify a company ID")
        missing += verdict == "missing"
        pending += verdict == "pending"
        unclear += verdict == "unclear"
    total = len(companies)
    claimed = sum(v["supported"] for v in claim_counts.values())
    rejected = sum(v["unsupported"] for v in claim_counts.values())
    financials = claim_counts["finance"]
    financial_reviews = financials["supported"] + financials["unsupported"]
    founders = claim_counts["founder"]
    return {
        "as_of": as_of,
        "companies": total,
        "claims": len(facts),
        "eligibility_labels_complete": rate(reviewed, total),
        "reviewed_qualified": pred_pos,
        "reviewed_qualified_with_ambiguous_label": ambiguous_pos,
        "precision_on_adjudicated_qualified": rate(tp, judged_pos),
        "independently_eligible_profile_outcomes": eligible_outcomes,
        "qualification_rate_among_labeled_eligible_profiles": rate(tp, sum(eligible_outcomes.values())),
        "adjudicated_qualified_coverage": rate(judged_pos, pred_pos),
        "system_abstention": rate(abstain, total),
        "dimensions_with_evidence": rate(covered, 6 * total),
        "dimensions_pass_or_fail": rate(decided, 6 * total),
        "false_merges_among_adjudicated_profiles": rate(merges, merge_judged),
        "false_merge_adjudication_coverage": rate(merge_judged, total),
        "claim_reviews": claim_counts,
        "supported_among_adjudicated_claims": rate(claimed, claimed + rejected),
        "unsupported_financial_statements": rate(financials["unsupported"], financial_reviews),
        "financial_review_coverage": rate(financial_reviews, financials["total"]),
        "supported_founder_statements": rate(
            founders["supported"], founders["supported"] + founders["unsupported"]
        ),
        "distinct_source_entities_mapped_to_one_company": sum(n > 1 for n in mapped_companies.values()),
        "source_universe": {
            "total": len(matches),
            "found": found,
            "missing": missing,
            "unclear": unclear,
            "pending": pending,
            "bounded_recall": None if unclear or pending else rate(found, len(matches)),
        },
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    export = sub.add_parser("export")
    export.add_argument("--job", required=True)
    export.add_argument("--manifest", type=Path, required=True)
    export.add_argument("--out", type=Path, required=True)
    auth = export.add_mutually_exclusive_group(required=True)
    auth.add_argument("--workspace")
    auth.add_argument("--local-state", type=Path)
    summarize = sub.add_parser("score")
    summarize.add_argument("folder", type=Path)
    args = parser.parse_args()
    try:
        result = export_sample(args) if args.command == "export" else score(args.folder)
    except (ValueError, KeyError, OSError) as err:
        parser.exit(1, f"Benchmark failed: {err}\n")
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
