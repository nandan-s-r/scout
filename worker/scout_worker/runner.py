"""Run one leased job and checkpoint work in the cloud ledger."""

import time
import os
from pathlib import Path
from uuid import UUID, uuid5

from .collection import WaitingQuota, collect_listing, digest
from .collectors.registry import load_sources
from .collectors.catalog import listing_ready, source_catalog
from .contracts import (
    CheckpointRequest,
    ClaimRequest,
    ClaimResult,
    CommitBatchRequest,
    CompleteRequest,
    HeartbeatRequest,
    JobStep,
    PlanRequest,
    PlanResult,
)
from .control_client import ControlClient, ControlError
from .providers import search_leads
from .research import company_research
from .planner import authorized_targets, draft_plan


def run_once(client: ControlClient, sources_dir: Path, *, cache_path: Path | None = None) -> str:
    state, _ = poll_once(client, sources_dir, cache_path=cache_path)
    return state


def poll_once(client: ControlClient, sources_dir: Path, *, cache_path: Path | None = None) -> tuple[str, int]:
    if not sources_dir.is_dir():
        raise ValueError("Source configuration directory missing")
    sources = load_sources(sources_dir)
    catalog = source_catalog(sources)
    catalog_hash = digest({"sources": [entry.model_dump() for entry in catalog]})
    changed = client.reported_source_digest != catalog_hash
    claim = client.call(ClaimRequest(
        op="claim", schema_version="1.0", worker_version="0.1.0", capabilities=["http_text"],
        **({"source_catalog": catalog} if changed else {}),
    ))
    client.reported_source_digest = catalog_hash
    if not isinstance(claim.result, ClaimResult):
        raise TypeError("Expected a claim response")
    leased = claim.result.job
    if leased is None:
        if os.environ.get("SCOUT_LITERATURE_ENABLED") == "1":
            from .literature import poll_literature
            try:
                state = poll_literature(client, cache_path or Path.home() / ".scout" / "observations.sqlite3")
            except ValueError:
                return "Literature integration unavailable; check deployment and worker access", 30
            if state != "empty":
                return state, 0
        return "empty", claim.result.poll_after_seconds or 30
    job = leased.job
    lease = {
        "schema_version": "1.0",
        "job_id": job.job_id,
        "lease_id": leased.lease_id,
        "fence": leased.fence,
    }

    deadline = time.monotonic() + job.limits.max_active_seconds

    def finish(reason: str | list[str], summary: str | None = None):
        outcome = "partial" if reason else "completed"
        completion = client.call(
            CompleteRequest(
                op="complete",
                **lease,
                outcome=outcome,
                missing_work=[reason] if isinstance(reason, str) else reason,
                summary=summary,
            )
        )
        return ("cancelled" if completion.cancel_requested else outcome), 0

    path = cache_path or Path.home() / ".scout" / "observations.sqlite3"
    try:
        if claim.cancel_requested or client.call(HeartbeatRequest(op="heartbeat", **lease)).cancel_requested:
            return finish("Cancellation requested")
        plan = None
        planning_gaps = []
        legacy_key = f"source_plan:{job.job_id}:v1"
        legacy = any(step.step_key == legacy_key and step.status == "completed" for step in job.completed_steps)
        if not legacy and (job.kind == "discovery" or job.company_context is not None):
            path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            read = client.call(PlanRequest(op="discovery_plan", **lease))
            if read.cancel_requested:
                return finish("Cancellation requested")
            if not isinstance(read.result, PlanResult):
                raise TypeError("Expected a discovery plan response")
            plan = read.result.plan
            if plan is None:
                try:
                    proposed = draft_plan(job, sources, sources_dir.parent / "subthemes.yaml")
                except (OSError, ValueError):
                    return finish("Subtheme configuration unavailable or invalid; check the worker vocabulary")
                if read.budgets:
                    proposed.page_limit = min(proposed.page_limit, max(0, read.budgets.run_pages_remaining))
                    proposed.search_limit = min(proposed.search_limit, max(0, read.budgets.run_searches_remaining))
                accepted = client.call(PlanRequest(op="discovery_plan", plan=proposed, **lease))
                if accepted.cancel_requested:
                    return finish("Cancellation requested")
                if not isinstance(accepted.result, PlanResult) or accepted.result.plan is None:
                    raise TypeError("Expected a saved discovery plan")
                plan = accepted.result.plan
            sources, planning_gaps = authorized_targets(plan, sources)
            step_key = f"source_plan:{job.job_id}:v2"
            input_hash = digest({"job":job.model_dump(mode="json",exclude={"state","completed_steps"}),
                                 "plan":plan.model_dump(mode="json")})
        else:
            step_key = f"source_plan:{job.job_id}:v1"
            input_hash = digest(
                {
                    "job": job.model_dump(mode="json", exclude={"completed_steps", "state"}, exclude_unset=True),
                    "sources": [
                        s.model_dump(mode="json", exclude={"last_attempt", "last_success", "error_state"})
                        for s in sources.values()
                    ],
                }
            )
        versions = {
            "step_key": step_key,
            "input_hash": input_hash,
            "policy_version": "subthemes-v1" if plan else "registry-v1",
            "schema_version": "1.0",
        }
        finished = any(
            s.status == "completed" and all(getattr(s, k) == v for k, v in versions.items())
            for s in job.completed_steps
        )
        if not finished:
            step = JobStep(**versions, status="running")
            if client.call(CheckpointRequest(op="checkpoint", **lease, step=step)).cancel_requested:
                return finish("Cancellation requested")
            output_hash = digest(plan.model_dump(mode="json")) if plan else None
            if plan is None:
                evidence = {"snapshots": [], "candidate_claims": [], "qualification_assessments": []}
                output_hash = digest(evidence)
                batch_key = str(uuid5(UUID(job.job_id), f"{step_key}:{input_hash}"))
                commit = CommitBatchRequest(
                    op="commit_batch",
                    **lease,
                    step_key=step_key,
                    idempotency_key=batch_key,
                    output_hash=output_hash,
                    usage_receipts=[],
                    **evidence,
                )
                if client.call(commit).cancel_requested:
                    return finish("Cancellation requested")
            completed = JobStep(**versions, status="completed", output_hash=output_hash)
            if client.call(CheckpointRequest(op="checkpoint", **lease, step=completed)).cancel_requested:
                return finish("Cancellation requested")
        active = [source for source in sources.values() if listing_ready(source)]
        if job.kind == "discovery" and (active or job.public_search_query or planning_gaps):
            gaps, summaries = list(planning_gaps), []
            for listing in active:
                reason, summary = collect_listing(client, lease, job, listing, path, deadline, planned_phrases=plan.phrases if plan else None)
                if reason == "Cancellation requested":
                    return finish(reason)
                gaps.append(f"{listing.id}: {reason}"[:200])
                if summary:
                    summaries.append(summary)
            if job.public_search_query:
                reason, summary = search_leads(client, lease, job, path, deadline)
                if reason == "Cancellation requested":
                    return finish(reason)
                gaps.append(reason or "Search leads require independent source review")
                if summary:
                    summaries.append(summary)
            return finish(gaps, " ".join(summaries)[:1000] or None)
        if job.kind == "company_research":
            gaps, summary = company_research(client, lease, job, sources, path, deadline, plan=plan)
            return finish([*planning_gaps, *gaps], summary)
        return finish("No policy-approved source enabled")
    except WaitingQuota:
        return "waiting_quota", 0
    except ControlError as exc:
        if exc.error.code in {"cancelled", "stale_lease"}:
            return exc.error.code, 0
        raise
