"""Budget reservation and receipt transitions against the real worker RPCs."""

import uuid
from psycopg.types.json import Jsonb
from test_db import claim, db, expect_error, q, submit, world


def lease(db, world):
    submit(db, world)
    job = claim(db, world)["result"]["job"]
    return dict(
        job_id=job["job"]["job_id"], lease_id=job["lease_id"], fence=job["fence"]
    )


def reservation(leased, provider="tavily", **amounts):
    return {
        **leased,
        "attempt_id": str(uuid.uuid4()),
        "provider": provider,
        "resources": [
            {"resource": key, "units": value} for key, value in amounts.items()
        ],
    }


def reserve(db, world, body):
    return q(db, "select worker_reserve_usage(%s,%s)", world["worker"], Jsonb(body))[0][
        0
    ]["result"]["decision"]


def settle(db, world, body, status, units):
    receipt = {
        "resource": body["resources"][0]["resource"],
        "attempt_id": body["attempt_id"],
        "provider": body["provider"],
        "outcome": status,
        "units": units,
    }
    commit = {k: body[k] for k in ("job_id", "lease_id", "fence")}
    commit.update(
        idempotency_key=str(uuid.uuid4()),
        step_key="usage",
        snapshots=[],
        candidate_claims=[],
        usage_receipts=[receipt],
        output_hash="0" * 64,
    )
    return q(db, "select worker_commit_batch(%s,%s)", world["worker"], Jsonb(commit))


def test_reservation_replay_bounded_cycle_and_expiry(db, world):
    live = lease(db, world)
    body = reservation(live, search_call=2)
    assert reserve(db, world, body) == reserve(db, world, body) == "granted"
    assert reserve(db, world, reservation(live, search_call=1)) == "run_limit"
    assert q(
        db, "select searches_used from research_cycles where company_id=%s", world["co"]
    ) == [(2,)]
    changed = {**body, "resources": [{"resource": "search_call", "units": 1}]}
    expect_error(
        db,
        "idempotency_conflict",
        "select worker_reserve_usage(%s,%s)",
        world["worker"],
        Jsonb(changed),
    )
    q(
        db,
        "update usage_attempts set expires_at=now()-interval '1 second' where attempt_id=%s",
        body["attempt_id"],
    )
    claim(db, world)
    counts = "select reserved_units,used_units from usage_budget_windows where workspace_id=%s"
    assert q(db, counts, world["ws"]) == [(0, 2)]
    assert reserve(db, world, body) == "already_attempted"
    settle(db, world, body, "charged", 1)
    settle(db, world, body, "charged", 1)
    assert q(db, counts, world["ws"]) == [(0, 1)]
    assert q(
        db, "select searches_used from research_cycles where company_id=%s", world["co"]
    ) == [(2,)]


def test_overlapping_windows_and_atomic_multi_resource_denial(db, world):
    live = lease(db, world)
    q(
        db,
        """insert into usage_budget_windows(workspace_id,provider,resource,window_start,window_end,cap_units)
             values(%s,'tavily','search_call',now()-interval '1 second',now()+interval '1 minute',1)""",
        world["ws"],
    )
    assert reserve(db, world, reservation(live, search_call=1)) == "granted"
    assert q(
        db,
        "select reserved_units from usage_budget_windows where workspace_id=%s",
        world["ws"],
    ) == [(1,), (1,)]
    assert reserve(db, world, reservation(live, search_call=1)) == "waiting_quota"
    assert q(
        db, "select state,lease_id from research_jobs where id=%s", live["job_id"]
    ) == [("waiting_quota", None)]
    assert claim(db, world)["result"]["job"] is None
    q(db, "update research_jobs set quota_retry_at=now() where id=%s", live["job_id"])
    renewed = claim(db, world)["result"]["job"]
    live.update(lease_id=renewed["lease_id"], fence=renewed["fence"])
    q(
        db,
        "update usage_budget_windows set cap_units=10 where workspace_id=%s",
        world["ws"],
    )
    # Token dimension lacks a window. The accompanying search reservation is rolled back.
    multi = reservation(live, search_call=1, input_tokens=20)
    assert reserve(db, world, multi) == "waiting_quota"
    assert q(
        db,
        "select count(*) from usage_attempts where attempt_id=%s",
        multi["attempt_id"],
    ) == [(0,)]
    q(db, "select cancel_research(%s,%s)", world["ids"]["admin"], live["job_id"])
    assert q(db, "select state from research_jobs where id=%s", live["job_id"]) == [
        ("cancelled",)
    ]


def test_unreserved_receipt_rejected_and_previous_lease_cannot_respend(db, world):
    live = lease(db, world)
    body = reservation(live, provider="http", page_fetch=1)
    with db.transaction(force_rollback=True):
        import pytest, psycopg

        with pytest.raises(psycopg.Error, match="invalid_contract"):
            settle(db, world, body, "charged", 1)
    assert reserve(db, world, body) == "granted"
    q(
        db,
        "update research_jobs set lease_expires_at=now()-interval '1 second' where id=%s",
        live["job_id"],
    )
    renewed = claim(db, world)["result"]["job"]
    body.update(lease_id=renewed["lease_id"], fence=renewed["fence"])
    assert reserve(db, world, body) == "already_attempted"
    assert q(
        db, "select pages_used from research_cycles where company_id=%s", world["co"]
    ) == [(1,)]


def test_two_workers_race_for_last_provider_unit():
    from concurrent.futures import ThreadPoolExecutor
    from threading import Barrier

    import psycopg
    from test_db import DSN

    ws, user = uuid.uuid4(), uuid.uuid4()
    args = []
    gate = Barrier(2)

    def take_last_unit(pair):
        w, body = pair
        with psycopg.connect(DSN) as conn:
            gate.wait(timeout=8)
            return reserve(conn, {"worker": w}, body)

    try:
        with psycopg.connect(DSN) as setup:
            q(
                setup,
                "insert into auth.users(id,email) values(%s,%s)",
                user,
                f"{user}@test.invalid",
            )
            q(
                setup,
                "insert into workspaces(id,name) values(%s,'reservation concurrency')",
                ws,
            )
            q(
                setup,
                "insert into workspace_members(workspace_id,user_id,role) values(%s,%s,'admin')",
                ws,
                user,
            )
            q(
                setup,
                "insert into mandate_versions(workspace_id,is_current) values(%s,true)",
                ws,
            )
            q(
                setup,
                """insert into usage_budget_windows(workspace_id,provider,resource,window_start,window_end,cap_units)
                       values(%s,'tavily','search_call',now(),now()+interval '1 hour',1)""",
                ws,
            )
            for _ in range(2):
                w = q(
                    setup,
                    "insert into worker_nodes(workspace_id,name) values(%s,'test worker') returning id",
                    ws,
                )[0][0]
                payload = {
                    "request_type": "live_discovery",
                    "depth": "quick_screen",
                    "query": "photonics",
                    "idempotency_key": str(uuid.uuid4()),
                }
                q(setup, "select submit_research(%s,%s,%s)", user, ws, Jsonb(payload))
                job = claim(setup, {"worker": w})["result"]["job"]
                body = reservation(
                    dict(
                        job_id=job["job"]["job_id"],
                        lease_id=job["lease_id"],
                        fence=job["fence"],
                    ),
                    search_call=1,
                )
                args.append((w, body))
        with ThreadPoolExecutor(max_workers=2) as clients:
            assert sorted(clients.map(take_last_unit, args)) == [
                "granted",
                "waiting_quota",
            ]
        with psycopg.connect(DSN) as check:
            assert q(
                check,
                "select reserved_units,used_units from usage_budget_windows where workspace_id=%s",
                ws,
            ) == [(1, 0)]
    finally:
        # Both independent sessions must see the test setup, so these rows were committed.
        with psycopg.connect(DSN) as cleanup:
            q(
                cleanup,
                "delete from usage_ledger where budget_window_id in (select id from usage_budget_windows where workspace_id=%s)",
                ws,
            )
            for table in (
                "usage_attempts",
                "usage_budget_windows",
                "job_events",
                "research_jobs",
                "research_requests",
                "worker_nodes",
                "audit_events",
                "mandate_versions",
                "workspace_members",
            ):
                q(cleanup, f"delete from public.{table} where workspace_id=%s", ws)
            q(cleanup, "delete from workspaces where id=%s", ws)
            q(cleanup, "delete from auth.users where id=%s", user)
