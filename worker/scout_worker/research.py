"""Research one canonical company from its leased evidence and permitted first-party sites."""

from pathlib import Path
from uuid import UUID, uuid5

from .collection import digest, observe_source, page_receipt
from .collectors.catalog import company_page_ready
from .collectors.company import hostname, organisation_fields
from .collectors.discovery import listing_text
from .collectors.funding import grant_claims
from .contracts import (
    CheckpointRequest,
    Claim,
    ClaimSupport,
    CommitBatchRequest,
    CommitResult,
    ExistingEvidence,
    HeartbeatRequest,
    JobStep,
    TextValue,
    UrlValue,
)
from .providers import company_public_text, propose_claims
from .qualification.company import assessment
from .retrieval.cache import Cache


def domain_hints(context):
    domains = {context.primary_domain.lower()} if context.primary_domain else set()
    for item in context.evidence:
        if (
            item.field_path == "website"
            and item.status in {"excerpt_grounded", "analyst_confirmed"}
            and isinstance(item.value, UrlValue)
            and (domain := hostname(item.value.url))
        ):
            domains.add(domain)
    return domains


def company_research(client, lease, job, sources, cache_path: Path, deadline, *, plan=None):
    if not (job.company_context and job.company_id and job.mandate):
        return ["Company context or mandate missing from the lease"], None
    context = job.company_context
    evidence = list(context.evidence)
    domains = domain_hints(context)
    candidates = [
        s
        for s in sources.values()
        if company_page_ready(s)
        and hostname(s.url) in domains
    ]
    gaps = []
    model_summaries = []
    disputed_domain = any(c.field_path == "website" and c.status == "disputed" for c in evidence)
    if len(domains) > 1 or disputed_domain:
        candidates = []
        gaps.append("Conflicting or disputed company domains require analyst review")
    if not candidates and not gaps:
        gaps.append("No policy-approved first-party page matches the company's evidenced domain")
    cache_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    cache = Cache(cache_path)
    job_inputs = job.model_dump(mode="json", exclude={"state", "completed_steps"})
    for source in candidates:
        if source.published_at and source.published_at.date().isoformat() > job.mandate.research_as_of:
            gaps.append(f"{source.id}: Source publication falls after the research cutoff")
            continue
        step_key = f"company_site:{source.id}:v2"
        source_inputs = source.model_dump(
            mode="json", exclude={"last_attempt", "last_success", "error_state"}
        )
        key = str(
            uuid5(UUID(job.job_id), digest({"job": job_inputs, "source": source_inputs, "step": step_key}))
        )
        def parse(body, url):
            fields = organisation_fields(body, url, context.display_name)
            if source.public_model_processing_allowed and job.depth == "researched_profile":
                text = company_public_text(body, context.display_name)
                if text:
                    fields.append({"_public_excerpt": text})
            return fields

        saved, observed, error = observe_source(
            client,
            lease,
            job,
            source,
            cache,
            key,
            deadline,
            parse,
        )
        if error == "Cancellation requested":
            return [error], None
        if error:
            gaps.append(f"{source.id}: {error}"[:200])
            continue
        rows, _, _, _ = observed
        public_excerpt = next((r["_public_excerpt"] for r in rows if "_public_excerpt" in r), "")
        rows = [r for r in rows if "_public_excerpt" not in r]
        snapshot = saved.as_snapshot(from_cache=False)
        if source.published_at:
            publication = cache.collection_publication(key)
            if publication:
                snapshot.published_at = publication
        # All submitted quotes are visible in the excerpt and bounded by the same 2000-character contract.
        kept = []
        offset = 0
        claims = []
        for idx, row in enumerate(rows):
            field, value = next(iter(row.items()))
            if len(claims) >= 50 or offset + len(value) > 2000:
                break
            kept.append(row)
            if field.startswith("_monetary_grant_"):
                grant = grant_claims(value, source, idx, snapshot, offset)
                if len(claims) + len(grant) > 50:
                    break
                claims.extend(grant)
                offset += len(value) + 1
                continue
            claim = Claim(
                claim_key=f"{source.id}:{idx}",
                subject_type="company",
                subject_ref=job.company_id,
                field_path=field,
                value=(
                    UrlValue(kind="url", url=value)
                    if field == "website"
                    else TextValue(kind="text", text=value)
                ),
                status="excerpt_grounded",
                source_role="first_party",
                origin_family=hostname(source.url),
                extractor_version="company-jsonld-v1",
                support=[
                    ClaimSupport(
                        snapshot_id=snapshot.snapshot_id,
                        quote=value,
                        start_offset=offset,
                        end_offset=offset + len(value),
                    )
                ],
            )
            claims.append(claim)
            offset += len(value) + 1
        if kept:
            snapshot.excerpt = listing_text(kept)
        else:
            gaps.append(f"{source.id}: no matching organization facts ({snapshot.fetch_status})"[:200])
        if public_excerpt:
            prefix = (snapshot.excerpt + " ") if snapshot.excerpt else ""
            public_excerpt = public_excerpt[:max(0, 2000 - len(prefix))]
            snapshot.excerpt = prefix + public_excerpt
        body = {
            "snapshots": [snapshot.model_dump(mode="json", exclude_unset=True)],
            "candidate_claims": [c.model_dump(mode="json", exclude_unset=True) for c in claims],
        }
        if client.call(HeartbeatRequest(op="heartbeat", **lease)).cancel_requested:
            return ["Cancellation requested"], None
        committed = client.call(
            CommitBatchRequest(
                op="commit_batch",
                **lease,
                step_key=step_key,
                idempotency_key=key,
                output_hash=digest(body),
                **body,
                usage_receipts=[page_receipt(key, saved.fetch_status, cache.source_not_before(key))],
            )
        )
        if committed.cancel_requested:
            return ["Cancellation requested"], None
        if not isinstance(committed.result, CommitResult):
            raise TypeError("Expected company evidence commit")
        accepted = {c.claim_key: c.claim_id for c in committed.result.accepted_claims}
        for c in claims:
            if c.subject_type == "company" and c.claim_key in accepted:
                evidence.append(
                    ExistingEvidence(
                        claim_id=accepted[c.claim_key],
                        subject_type="company",
                        subject_id=job.company_id,
                        field_path=c.field_path,
                        value=c.value,
                        valid_from=None,
                        status="excerpt_grounded",
                        snapshot_id=snapshot.snapshot_id,
                    )
                )
        if source.public_model_processing_allowed and job.depth == "researched_profile" and public_excerpt:
            reason, summary = propose_claims(client, lease, job, cache_path, deadline, snapshot, public_excerpt)
            if reason == "Cancellation requested":
                return [reason], None
            if reason:
                gaps.append(reason)
            if summary:
                model_summaries.append(summary)
        if committed.result.rejected_claims:
            gaps.append(f"{source.id}: {len(committed.result.rejected_claims)} claims rejected"[:200])

    report = assessment(job, evidence, plan=plan)
    step_key = f"qualification:{job.company_id}:v1"
    body = {
        "snapshots": [],
        "candidate_claims": [],
        "qualification_assessments": [report.model_dump(mode="json")],
    }
    output_hash = digest(body)
    versions = {
        "step_key": step_key,
        "input_hash": digest(job_inputs),
        "policy_version": report.rules_version,
        "schema_version": "1.0",
    }
    key = str(uuid5(UUID(job.job_id), f"{step_key}:{output_hash}"))
    if client.call(HeartbeatRequest(op="heartbeat", **lease)).cancel_requested:
        return ["Cancellation requested"], None
    if not any(
        s.step_key == step_key and s.status == "completed" and s.output_hash == output_hash
        for s in job.completed_steps
    ):
        commit = client.call(
            CommitBatchRequest(
                op="commit_batch",
                **lease,
                step_key=step_key,
                idempotency_key=key,
                output_hash=output_hash,
                **body,
                usage_receipts=[],
            )
        )
        if commit.cancel_requested:
            return ["Cancellation requested"], None
        step = JobStep(**versions, status="completed", output_hash=output_hash)
        if client.call(CheckpointRequest(op="checkpoint", **lease, step=step)).cancel_requested:
            return ["Cancellation requested"], None
    states = report.dimensions.model_dump()
    for name, dimension in states.items():
        if dimension["state"] in {"unknown", "review"}:
            gaps.append(f"{name}: {dimension['reasons'][0]}")
    if job.depth == "researched_profile" and not any(
        c.field_path == "team.reported_founder" and c.status in {"excerpt_grounded", "analyst_confirmed"}
        for c in evidence
    ):
        gaps.append("Founder role and professional evidence missing")
    return (
        gaps,
        (f"Assessed {context.display_name} across six mandate dimensions using {len(evidence)} evidence records. " + " ".join(model_summaries)).strip()[
            :1000
        ],
    )
