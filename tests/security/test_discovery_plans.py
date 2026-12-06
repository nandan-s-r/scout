import uuid

from psycopg.types.json import Jsonb
from test_db import as_admin_role, as_user, claim, db, expect_error, q, submit, world


def test_leased_worker_freezes_one_private_plan_across_reassignment(db, world):
    job = submit(db, world)["job_id"]
    leased = claim(db, world)["result"]["job"]
    proposal = {
        "version": 1, "topic": "optical interconnects", "phrases": ["optical links"],
        "source_targets": [{"source_id": "cohort", "config_hash": "a" * 64}],
        "evidence_questions": ["What did the company demonstrate?"], "vocabulary_version": "v1",
        "page_limit": 3, "search_limit": 1,
    }
    sql = "select worker_discovery_plan(%s,%s,%s,%s,%s)"
    lease = (world["worker"], job, leased["lease_id"], leased["fence"])
    assert q(db, sql, *lease, None)[0][0]["result"]["plan"] is None
    expect_error(db, "invalid_contract", sql, *lease, Jsonb(proposal | {"page_limit": 99}))
    expect_error(db, "invalid_contract", sql, *lease, Jsonb(proposal | {"source_targets": proposal["source_targets"] * 2}))
    assert q(db, sql, *lease, Jsonb(proposal))[0][0]["result"]["plan"] == proposal
    q(db, "update research_jobs set lease_expires_at=now()-interval '1 minute' where id=%s", job)
    second = q(db, "select admin_register_worker(%s,%s,'replacement',%s)",
               world["ids"]["admin"], world["ws"], uuid.uuid4().hex * 2)[0][0]["worker_id"]
    fresh = claim(db, world, worker=second)["result"]["job"]
    expect_error(db, "stale_lease", sql, *lease, Jsonb(proposal))
    updated = proposal | {"phrases": ["changed"], "source_targets": []}
    assert q(db, sql, second, job, fresh["lease_id"], fresh["fence"], Jsonb(updated))[0][0]["result"]["plan"] == proposal
    as_user(db, world["ids"]["viewer"])
    assert q(db, "select plan from discovery_plans where job_id=%s", job) == [(proposal,)]
    expect_error(db, "permission denied", "delete from discovery_plans where job_id=%s", job)
    as_admin_role(db)
    q(db, "update research_jobs set visibility='private',owner_id=%s where id=%s", world["ids"]["analyst"], job)
    as_user(db, world["ids"]["viewer"])
    assert not q(db, "select plan from discovery_plans where job_id=%s", job)
    as_admin_role(db)
    as_user(db, world["ids"]["analyst"])
    assert q(db, "select plan from discovery_plans where job_id=%s", job) == [(proposal,)]
    as_admin_role(db)
    as_user(db, world["ids"]["outsider"])
    assert q(db, "select plan from discovery_plans where job_id=%s", job) == []
