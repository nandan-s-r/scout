"""Collect and commit one permitted directory or award listing under the current discovery lease."""

import hashlib
import json
import time
from datetime import UTC, datetime
from pathlib import Path
from uuid import UUID, uuid5

from .collectors.discovery import bounded_rows, listing_parser, listing_text, screen_listing
from .contracts import (
    CheckpointRequest,
    CommitBatchRequest,
    CommitResult,
    HeartbeatRequest,
    JobStep,
    ReserveUsageRequest,
    ReserveUsageResult,
    ResourceAmount,
    UsageReceipt,
)
from .qualification.listing import listing_assessments
from .retrieval.cache import Cache, refresh_timestamp, source_refresh_time
from .retrieval.http_fetch import fetch
from .retrieval.text import MAX_CHARS, Extraction


def digest(value: dict) -> str:
    canonical = json.dumps(value, sort_keys=True, ensure_ascii=False, separators=(",", ":"))
    return hashlib.sha256(canonical.encode()).hexdigest()


def page_receipt(key: str, fetch_status: str, source_not_before: str | None = None) -> UsageReceipt:
    # Collection disables redirects and retries, so policy rejection precedes any GET.
    if fetch_status == "disallowed_by_policy":
        outcome = "not_charged"
    elif fetch_status in {"network_error", "timeout"}:
        outcome = "unknown"
    else:
        outcome = "charged"
    return UsageReceipt(
        attempt_id=key, provider="http", resource="page_fetch",
        units=0 if outcome == "not_charged" else 1, outcome=outcome,
        **({"source_not_before": source_not_before} if source_not_before else {}),
    )


class WaitingQuota(Exception):
    """The server parked this job until a free budget window opens."""


def observe_source(client, lease, job, source, cache, key, deadline, parse, *, planned_phrases=None):
    # Replay from the original observation even if the server already counted the GET.
    control = client.call(HeartbeatRequest(op="heartbeat", **lease))
    if control.cancel_requested:
        return None, [], "Cancellation requested"
    budgets = control.budgets
    max_chars = min(MAX_CHARS, job.limits.max_extracted_chars)
    seconds = min(deadline - time.monotonic(), job.limits.fetch_timeout_seconds)
    has_budget = (
        budgets is not None
        and min(budgets.run_pages_remaining, job.limits.max_pages) > 0
        and min(seconds, budgets.run_seconds_remaining) > 0
        and job.limits.max_fetch_bytes > 0
        and max_chars > 0
    )
    state, snapshot_id = cache.reserve_collection(
        key,
        source,
        datetime.now(UTC),
        job_id=job.job_id,
        page_limit=job.limits.max_pages,
        allow_new=has_budget,
    )
    if state == "budget":
        return None, [], "Insufficient page or time budget for a live collection"
    if state == "cooldown":
        refresh = refresh_timestamp(source_refresh_time(cache.path, source))
        reason = f"Source refresh interval ends at {refresh}" if refresh else "Source refresh interval exceeds the supported date range"
        return None, [], reason
    if state == "interrupted":
        return None, [], "Previous source request was interrupted before its observation was saved"

    if state == "reserved":
        try:
            reservation = client.call(ReserveUsageRequest(
                op="reserve_usage", **lease, attempt_id=key, provider="http",
                **({"source_id": source.id} if source.family != "founder_provided" else {}),
                resources=[ResourceAmount(resource="page_fetch", units=1)],
            ))
            if not isinstance(reservation.result, ReserveUsageResult):
                raise TypeError("Expected budget reservation result")
        except Exception:
            # No source GET has started. The server fences any ambiguous reservation on retry.
            cache.release_unused(key)
            raise
        if reservation.cancel_requested:
            cache.release_unused(key)
            return None, [], "Cancellation requested"
        if reservation.result.decision != "granted":
            cache.release_unused(key)
            if reservation.result.decision == "waiting_quota":
                raise WaitingQuota()
            if reservation.result.decision == "source_cooldown":
                return None, [], f"Workspace source refresh interval ends at {reservation.result.retry_at}"
            if reservation.result.decision == "source_unavailable":
                return None, [], "Workspace source policy unavailable or conflicting"
            if reservation.result.decision == "run_limit":
                return None, [], "Run or research cycle budget exhausted"
            return None, [], "A previous lease already attempted this request"
        # Redirects and retries would each need another rate and budget slot.
        observation = fetch(
            source,
            source.url,
            timeout=min(seconds, budgets.run_seconds_remaining),
            max_bytes=job.limits.max_fetch_bytes,
            max_redirects=0,
            max_retries=0,
        )
        fields = []
        if observation.status == "ok" and observation.response:
            try:
                fields = bounded_rows(parse(observation.response.body, observation.final_url), max_chars)
            except ValueError:
                pass
        extraction = Extraction("ok", listing_text(fields)) if fields else Extraction("unavailable")
        snapshot_id = cache.record(source, observation, extraction, attempt_key=key, listing_fields=fields, planned_phrases=planned_phrases)
    saved = cache.get(snapshot_id)
    if saved is None:
        return None, [], "Original source observation is unavailable"
    return saved, cache.listing_fields(key), None


def collect_listing(client, lease, job, source, cache_path: Path, deadline: float, *, planned_phrases=None):
    """Return the outstanding work and a human-readable summary for this job."""
    missing = "Company identity, India base, incorporation date and current stage need research"
    versions = {
        "step_key": f"listing:{source.id}:v1",
        "policy_version": "listing-v1",
        "schema_version": "1.0",
        "input_hash": digest(
            {
                "source": source.model_dump(
                    mode="json", exclude={"last_attempt", "last_success", "error_state"}
                ),
                "job": job.model_dump(mode="json", exclude={"completed_steps", "state"}),
            }
        ),
    }

    def checkpoint(status, **fields):
        step = JobStep(**versions, status=status, **fields)
        return client.call(CheckpointRequest(op="checkpoint", **lease, step=step)).cancel_requested

    key = str(uuid5(UUID(job.job_id), f"{versions['step_key']}:{versions['input_hash']}"))
    cache_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    cache = Cache(cache_path)
    if any(
        step.status == "completed" and all(getattr(step, k) == v for k, v in versions.items())
        for step in job.completed_steps
    ):
        return cache.outcome(key) or (missing, "Previously committed source evidence is available.")
    if (
        job.mandate
        and source.published_at
        and source.published_at.date().isoformat() > job.mandate.research_as_of
    ):
        return "Source publication falls after the research cutoff", None
    if source.permitted_retention not in {"body_allowed", "listing_fields_only"}:
        return "Source policy does not permit retaining listing evidence", None
    if checkpoint("running"):
        return "Cancellation requested", None
    saved, observed, error = observe_source(
        client, lease, job, source, cache, key, deadline, listing_parser(source), planned_phrases=planned_phrases
    )
    if error:
        return error, None
    snapshot = saved.as_snapshot(from_cache=False)
    if source.published_at:
        snapshot.published_at = source.published_at.isoformat()
    claims = []
    fields, assessed_at, match_version, phrases = observed
    if fields:
        listing = screen_listing(
            fields, job, snapshot.snapshot_id, source.id, source.parser_version, match_version=match_version, planned_phrases=phrases
        )
        snapshot.excerpt = listing.excerpt
        claims = listing.claims
        if source.listing_format == "rss_atom":
            missing = "Feed entries retained as source leads; company identities require evidence"
        elif not claims:
            missing = "No candidate matched the requested topic in the permitted listing"
        elif listing.matched > listing.included:
            missing += " (additional matches exceeded the result or batch limit)"
    elif saved.fetch_status != "ok":
        missing = f"Source retrieval returned {saved.fetch_status}"
    else:
        missing = "Listing content unavailable or layout unrecognised"

    assessments = listing_assessments(job, claims, assessed_at, match_version=match_version) if assessed_at else []
    evidence = {
        "snapshots": [snapshot.model_dump(mode="json", exclude_unset=True)],
        "candidate_claims": [c.model_dump(mode="json", exclude_unset=True) for c in claims],
        "qualification_assessments": [a.model_dump(mode="json", exclude_unset=True) for a in assessments],
    }
    output_hash = digest(evidence)
    if client.call(HeartbeatRequest(op="heartbeat", **lease)).cancel_requested:
        return "Cancellation requested", None
    committed = client.call(
        CommitBatchRequest(
            op="commit_batch",
            **lease,
            step_key=versions["step_key"],
            idempotency_key=key,
            usage_receipts=[page_receipt(key, saved.fetch_status, cache.source_not_before(key))],
            output_hash=output_hash,
            **evidence,
        )
    )
    if committed.cancel_requested:
        return "Cancellation requested", None
    result = committed.result
    if not isinstance(result, CommitResult):
        raise TypeError("Expected a commit result")
    accepted = {c.claim_key for c in result.accepted_claims}
    companies = sum(c.field_path == "name" and c.claim_key in accepted for c in claims)
    if result.rejected_claims:
        missing = f"{len(result.rejected_claims)} listing claims rejected. {missing}"
    summary = f"{source.id}: {companies} candidate names and {len(accepted)} evidence claims accepted."
    cache.save_outcome(key, missing, summary)
    if checkpoint("completed", output_hash=output_hash, output_refs=result.snapshot_ids):
        return "Cancellation requested", None
    return missing, summary
