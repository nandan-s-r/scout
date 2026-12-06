import uuid
from datetime import datetime, timedelta, timezone

from psycopg.types.json import Jsonb

from test_db import db, expect_error, q, world
from test_quota import lease, reservation, reserve, settle


def report(db, world):
    entries = [
        dict(
            id=source,
            origin="https://publisher.example",
            family="company_site",
            terms="allowed",
            robots="allowed",
            retention="listing_fields_only",
            readiness="ready",
            interval_seconds=60,
        )
        for source in ("cohort", "other")
    ]
    q(db, "select worker_claim_with_sources(%s,%s)", world["worker"], Jsonb(entries))


def req(job, source):
    return reservation(job, provider="http", page_fetch=1) | {"source_id": source}


def test_repeat_grant_separate_sources_and_cooldown(db, world):
    report(db, world)
    job = lease(db, world)
    a = req(job, "cohort")
    assert reserve(db, world, a) == reserve(db, world, a) == "granted"
    expect_error(
        db,
        "idempotency_conflict",
        "select worker_reserve_usage(%s,%s)",
        world["worker"],
        Jsonb(a | {"source_id": "other"}),
    )
    assert reserve(db, world, req(job, "cohort")) == "source_cooldown"
    assert reserve(db, world, req(job, "other")) == "granted"
    assert reserve(db, world, req(job, "unreported")) == "source_unavailable"
    assert q(db, "select usage_pages from research_jobs where id=%s", job["job_id"]) == [(2,)]
    # Settlement preserves the publisher hold; expiring only the lease cannot open it.
    settle(db, world, a, "charged", 1)
    assert reserve(db, world, a) == "already_attempted"
    assert reserve(db, world, req(job, "cohort")) == "source_cooldown"
    q(
        db,
        "update usage_attempts set http_reserved_at=now()-interval '2 minutes',http_not_before=now()-interval '1 minute' where attempt_id=%s",
        a["attempt_id"],
    )
    assert reserve(db, world, req(job, "cohort")) == "granted"


def test_original_untagged_worker_and_http_retry_after(db, world):
    report(db, world)
    job = lease(db, world)
    old = reservation(job, provider="http", page_fetch=1)
    assert reserve(db, world, old) == "granted"
    assert reserve(db, world, reservation(job, provider="http", page_fetch=1)) == "run_limit"
    assert reserve(db, world, req(job, "cohort")) == "source_cooldown"
    hold = (datetime.now(timezone.utc) + timedelta(days=2)).isoformat()
    receipt = dict(
        provider="http",
        resource="page_fetch",
        units=1,
        outcome="charged",
        attempt_id=old["attempt_id"],
        source_not_before=hold,
    )
    body = job | dict(
        idempotency_key=str(uuid.uuid4()),
        output_hash="a" * 64,
        step_key="source",
        usage_receipts=[receipt],
        snapshots=[],
        candidate_claims=[],
    )
    q(db, "select worker_commit_batch(%s,%s)", world["worker"], Jsonb(body))
    q(db, "select worker_commit_batch(%s,%s)", world["worker"], Jsonb(body))
    for item in ("cohort", "other"):
        env = q(db, "select worker_reserve_usage(%s,%s)", world["worker"], Jsonb(req(job, item)))[0][0]
        assert env["result"]["decision"] == "source_cooldown"
        assert datetime.fromisoformat(env["result"]["retry_at"]) == datetime.fromisoformat(hold)


def test_quota_denied_never_consumes_source_slot(db, world):
    report(db, world)
    job = lease(db, world)
    q(db, "update research_jobs set limits=limits||'{\"max_pages\":0}'::jsonb where id=%s", job["job_id"])
    a = req(job, "cohort")
    assert reserve(db, world, a) == "run_limit"
    assert q(db, "select count(*) from usage_attempts where attempt_id=%s", a["attempt_id"]) == [(0,)]
    q(db, "update research_jobs set limits=limits||'{\"max_pages\":1}'::jsonb where id=%s", job["job_id"])
    assert reserve(db, world, a) == "granted"


def test_untagged_unknown_source_cannot_proceed_with_two_workers(db, world):
    job = lease(db, world)
    q(db, "insert into worker_nodes(workspace_id,name) values(%s,'second notebook')", world["ws"])
    assert reserve(db, world, reservation(job, provider="http", page_fetch=1)) == "run_limit"
    assert q(db, "select usage_pages from research_jobs where id=%s", job["job_id"]) == [(0,)]


def test_single_untagged_worker_respects_hold_after_catalog_withdrawal(db, world):
    report(db, world)
    job = lease(db, world)
    assert reserve(db, world, req(job, "cohort")) == "granted"
    q(db, "update worker_nodes set source_catalog=null where id=%s", world["worker"])
    assert reserve(db, world, reservation(job, provider="http", page_fetch=1)) == "run_limit"
