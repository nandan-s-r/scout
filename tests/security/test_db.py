"""Private-access (RLS) and durable-queue tests against a real Postgres with Supabase roles.

Run:  SCOUT_TEST_DB=postgresql://postgres:postgres@127.0.0.1:54432/postgres \
      uv run --with 'psycopg[binary]' --with pytest pytest tests/security -q
The DB must have supabase/migrations applied (tests/security/run.sh does this in a throwaway container).
Each test runs in a transaction that is rolled back.
"""
import copy, hashlib, json, os, pathlib, uuid

import psycopg
import pytest
from psycopg.types.json import Jsonb

ROOT = pathlib.Path(__file__).resolve().parents[2]
DSN = os.environ.get("SCOUT_TEST_DB", "postgresql://postgres:postgres@127.0.0.1:54432/postgres")
FIX = ROOT / "packages/contracts/fixtures/valid"


def canon_hash(o):
    return hashlib.sha256(json.dumps(o, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()).hexdigest()


@pytest.fixture
def db():
    conn = psycopg.connect(DSN, autocommit=False)
    try:
        yield conn
    finally:
        conn.rollback()
        conn.close()


def q(conn, sql, *args):
    with conn.cursor() as cur:
        cur.execute(sql, args)
        return cur.fetchall() if cur.description else None


def as_user(conn, uid):
    q(conn, "set local role authenticated")
    claims = json.dumps({"sub": str(uid), "role": "authenticated"})
    q(conn, "select set_config('request.jwt.claims', %s, true), set_config('request.jwt.claim.sub', %s, true)", claims, str(uid))


def as_admin_role(conn):
    q(conn, "reset role")


def sp(conn, name):
    q(conn, f"savepoint {name}")


def expect_error(conn, code_substr, sql, *args):
    sp(conn, "e")
    with pytest.raises(psycopg.Error) as ei:
        q(conn, sql, *args)
    q(conn, "rollback to savepoint e")
    assert code_substr in str(ei.value), str(ei.value)


@pytest.fixture
def world(db):
    """Workspace with admin, analyst, viewer, a nonmember, a second workspace, mandate and one worker."""
    ids = {k: uuid.uuid4() for k in ["admin", "analyst", "viewer", "outsider", "analyst2"]}
    for k, u in ids.items():
        q(db, "insert into auth.users (id, email, aud, role) values (%s, %s, 'authenticated', 'authenticated')", u, f"{k}@test.invalid")
    ws = q(db, "insert into workspaces (name) values ('247VC test') returning id")[0][0]
    ws2 = q(db, "insert into workspaces (name) values ('other fund') returning id")[0][0]
    for k, role in [("admin", "admin"), ("analyst", "analyst"), ("viewer", "viewer")]:
        q(db, "insert into workspace_members (workspace_id, user_id, role) values (%s,%s,%s)", ws, ids[k], role)
    q(db, "insert into workspace_members (workspace_id, user_id, role) values (%s,%s,'analyst')", ws2, ids["analyst2"])
    q(db, "insert into mandate_versions (workspace_id, is_current) values (%s, true)", ws)
    q(db, "insert into mandate_versions (workspace_id, is_current) values (%s, true)", ws2)
    co = q(db, "insert into companies (workspace_id, display_name) values (%s, 'Lumen Photonics') returning id", ws)[0][0]
    co2 = q(db, "insert into companies (workspace_id, display_name) values (%s, 'Other Co') returning id", ws2)[0][0]
    token_hash = hashlib.sha256(b"test-worker-token").hexdigest()
    w = q(db, "select admin_register_worker(%s,%s,'spare-laptop',%s)", ids["admin"], ws, token_hash)[0][0]["worker_id"]
    q(db, "insert into usage_budget_windows (workspace_id, provider, resource, window_start, window_end, cap_units) "
          "values (%s,'tavily','search_call', date_trunc('month', now()), date_trunc('month', now()) + interval '1 month', 1000)", ws)
    return dict(ids=ids, ws=ws, ws2=ws2, co=co, co2=co2, worker=uuid.UUID(w), token_hash=token_hash)


def submit(db, world, user="analyst", **over):
    req = {"schema_version": "1.0", "request_type": "company_research", "query": "photonics optical interconnects",
           "depth": "quick_screen", "company_id": str(world["co"]), "idempotency_key": str(uuid.uuid4())} | over
    return q(db, "select submit_research(%s,%s,%s)", world["ids"][user], world["ws"], Jsonb(req))[0][0]


def claim(db, world, worker=None):
    return q(db, "select worker_claim(%s)", worker or world["worker"])[0][0]


def commit_body(job_id, lease_id, fence, company_id):
    body = copy.deepcopy(json.loads((FIX / "wc_commit_batch_request.json").read_text())["data"])
    body["usage_receipts"] = []
    body.update(job_id=str(job_id), lease_id=str(lease_id), fence=fence, idempotency_key=str(uuid.uuid4()))
    for c in body["candidate_claims"]:
        if c["subject_ref"] == "00000000-0000-4000-8000-000000000005":
            c["subject_ref"] = str(company_id)
    body["qualification_assessments"][0]["subject_ref"] = str(company_id)
    body["snapshots"][0]["snapshot_id"] = sid = str(uuid.uuid4())
    for c in body["candidate_claims"]:
        for s in c["support"]:
            s["snapshot_id"] = sid
    payload = {k: body[k] for k in ("snapshots", "candidate_claims", "qualification_assessments")}
    body["output_hash"] = canon_hash(payload)
    return body


# ============================================================== private access
def test_anon_cannot_read_anything(db, world):
    q(db, "set local role anon")
    for t in ["companies", "claims", "source_snapshots", "research_jobs", "workspace_members", "worker_tokens"]:
        expect_error(db, "permission denied", f"select count(*) from public.{t}")


def test_nonmember_sees_nothing(db, world):
    as_user(db, world["ids"]["outsider"])
    assert q(db, "select count(*) from companies")[0][0] == 0
    assert q(db, "select count(*) from workspaces")[0][0] == 0


def test_member_sees_only_own_workspace(db, world):
    as_user(db, world["ids"]["analyst"])
    names = {r[0] for r in q(db, "select display_name from companies")}
    assert names == {"Lumen Photonics"}
    # workspace_members exposes only the caller's own row
    assert q(db, "select count(*) from workspace_members")[0][0] == 1


def test_browser_cannot_write(db, world):
    as_user(db, world["ids"]["admin"])
    expect_error(db, "permission denied", "insert into companies (workspace_id, display_name) values (%s, 'x')", world["ws"])
    expect_error(db, "permission denied", "update companies set display_name = 'x'")
    expect_error(db, "permission denied", "delete from claims")


def test_secret_tables_invisible_even_to_admin(db, world):
    as_user(db, world["ids"]["admin"])
    for t in ["worker_tokens", "job_batches", "usage_ledger", "audit_events"]:
        assert q(db, f"select count(*) from {t}")[0][0] == 0, t


def test_browser_cannot_call_service_rpcs(db, world):
    # Asserted via catalog privileges: the standalone supabase/postgres test image segfaults on ANY
    # denied function call (missing supautils config outside the full stack), so we don't invoke them.
    fns = [r[0] for r in q(db, """select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                                   where n.nspname = 'public' and (p.proname like 'worker\\_%%' or p.proname like 'admin\\_%%'
                                   or p.proname like '\\_%%' or p.proname in ('submit_research','cancel_research'))""")]
    assert len(fns) >= 20, fns
    for role in ("anon", "authenticated"):
        for f in fns:
            assert q(db, "select has_function_privilege(%s, %s, 'execute')", role, f)[0][0] is False, (role, f)
    assert q(db, "select has_function_privilege('authenticated', 'public.is_member(uuid,text[])', 'execute')")[0][0] is True


def test_revocation_blocks_reads_immediately(db, world):
    q(db, "select admin_set_member(%s,%s,%s,'analyst','revoked')", world["ids"]["admin"], world["ws"], world["ids"]["analyst"])
    as_user(db, world["ids"]["analyst"])
    assert q(db, "select count(*) from companies")[0][0] == 0


def test_viewer_cannot_submit_and_nonadmin_cannot_admin(db, world):
    expect_error(db, "forbidden", "select submit_research(%s,%s,%s)", world["ids"]["viewer"], world["ws"],
                 Jsonb({"request_type": "live_discovery", "depth": "quick_screen", "query": "x", "idempotency_key": str(uuid.uuid4())}))
    expect_error(db, "forbidden", "select admin_set_member(%s,%s,%s,'admin','active')", world["ids"]["analyst"], world["ws"], world["ids"]["analyst"])
    expect_error(db, "forbidden", "select admin_register_worker(%s,%s,'w','h')", world["ids"]["analyst"], world["ws"])


def test_cross_workspace_company_rejected(db, world):
    expect_error(db, "not_found", "select submit_research(%s,%s,%s)", world["ids"]["analyst"], world["ws"],
                 Jsonb({"request_type": "company_research", "depth": "quick_screen", "query": "x",
                        "company_id": str(world["co2"]), "idempotency_key": str(uuid.uuid4())}))


def test_deep_diligence_and_stored_filter_rejected(db, world):
    expect_error(db, "invalid_contract", "select submit_research(%s,%s,%s)", world["ids"]["analyst"], world["ws"],
                 Jsonb({"request_type": "live_discovery", "depth": "deep_diligence", "query": "x", "idempotency_key": str(uuid.uuid4())}))
    expect_error(db, "invalid_contract", "select submit_research(%s,%s,%s)", world["ids"]["analyst"], world["ws"],
                 Jsonb({"request_type": "stored_filter", "depth": "quick_screen", "query": "x", "idempotency_key": str(uuid.uuid4())}))


# ============================================================== worker auth
def test_worker_token_auth_and_rotation(db, world):
    assert q(db, "select worker_id from worker_authenticate(%s)", world["token_hash"])[0][0] == world["worker"]
    q(db, "select admin_rotate_worker_token(%s,%s,%s)", world["ids"]["admin"], world["worker"], "f" * 64)
    assert q(db, "select count(*) from worker_authenticate(%s)", world["token_hash"])[0][0] == 0
    assert q(db, "select count(*) from worker_authenticate(%s)", "f" * 64)[0][0] == 1


# ============================================================== queue
def test_submit_is_idempotent(db, world):
    k = str(uuid.uuid4())
    a = submit(db, world, idempotency_key=k)
    b = submit(db, world, idempotency_key=k)
    assert a["job_id"] == b["job_id"] and b["replayed"] is True


def test_claim_empty_queue(db, world):
    r = claim(db, world)
    assert r["result"] == {"kind": "claim", "job": None, "poll_after_seconds": 30}


def test_claim_payload_and_one_active_job(db, world):
    submit(db, world)
    r = claim(db, world)
    leased = r["result"]["job"]
    assert leased["fence"] == 1
    job = leased["job"]
    assert job["mandate"]["geography"] == "IN" and job["mandate"]["max_incorporation_age_years"] == 10
    assert job["limits"]["max_pages"] == 6 and job["company_id"] == str(world["co"])
    assert r["budgets"]["month_searches_remaining"] == 1000
    # second company job exists but worker already holds one active lease
    co_b = q(db, "insert into companies (workspace_id, display_name) values (%s, 'B') returning id", world["ws"])[0][0]
    submit(db, world, company_id=str(co_b))
    assert claim(db, world)["result"]["job"] is None


def test_commit_replay_and_conflict(db, world):
    submit(db, world)
    leased = claim(db, world)["result"]["job"]
    body = commit_body(leased["job"]["job_id"], leased["lease_id"], leased["fence"], world["co"])
    receipt = {"attempt_id": str(uuid.uuid4()), "provider": "http", "resource": "page_fetch", "units": 1, "outcome": "not_charged"}
    reserve = {k:body[k] for k in ("job_id","lease_id","fence")}
    reserve.update(attempt_id=receipt["attempt_id"],provider="http",resources=[{"resource":"page_fetch","units":1}])
    q(db, "select worker_reserve_usage(%s,%s)", world["worker"], Jsonb(reserve))
    body["usage_receipts"] = [receipt]
    r1 = q(db, "select worker_commit_batch(%s,%s)", world["worker"], Jsonb(body))[0][0]["result"]
    assert r1["replayed"] is False and len(r1["accepted_claims"]) == 2 and r1["rejected_claims"] == []
    # lost response -> same key + same hash -> original result
    r2 = q(db, "select worker_commit_batch(%s,%s)", world["worker"], Jsonb(body))[0][0]["result"]
    assert r2["replayed"] is True and r2["commit_id"] == r1["commit_id"]
    assert q(db, "select count(*) from claims where commit_id = %s", r1["commit_id"])[0][0] == 2
    # same key, different payload hash -> conflict, nothing committed
    bad = copy.deepcopy(body); bad["output_hash"] = "0" * 64
    expect_error(db, "idempotency_conflict", "select worker_commit_batch(%s,%s)", world["worker"], Jsonb(bad))
    # tmp funding_event ref created a row; qualification stored
    assert q(db, "select count(*) from funding_events where workspace_id = %s", world["ws"])[0][0] == 1
    assert q(db, "select count(*) from qualification_assessments where company_id = %s", world["co"])[0][0] == 1
    # page_fetch receipt counted against the cycle
    assert q(db, "select pages_used from research_cycles where company_id = %s", world["co"])[0][0] == 1


def test_worker_cannot_set_analyst_confirmed_or_cite_foreign_subject(db, world):
    submit(db, world)
    leased = claim(db, world)["result"]["job"]
    body = commit_body(leased["job"]["job_id"], leased["lease_id"], leased["fence"], world["co"])
    body["candidate_claims"][0]["status"] = "analyst_confirmed"
    body["candidate_claims"][1]["subject_type"] = "company"
    body["candidate_claims"][1]["subject_ref"] = str(world["co2"])  # other workspace's company
    r = q(db, "select worker_commit_batch(%s,%s)", world["worker"], Jsonb(body))[0][0]["result"]
    codes = {x["claim_key"]: x["code"] for x in r["rejected_claims"]}
    assert codes == {"c1": "forbidden_status", "c2": "unknown_subject"}
    assert q(db, "select count(*) from claims where status = 'analyst_confirmed'")[0][0] == 0


def test_expired_lease_is_fenced_out(db, world):
    submit(db, world)
    old = claim(db, world)["result"]["job"]
    q(db, "update research_jobs set lease_expires_at = now() - interval '1 second' where id = %s", old["job"]["job_id"])
    expect_error(db, "stale_lease", "select worker_heartbeat(%s,%s,%s,%s)", world["worker"], old["job"]["job_id"], old["lease_id"], old["fence"])
    new = claim(db, world)["result"]["job"]
    assert new["job"]["job_id"] == old["job"]["job_id"] and new["fence"] == old["fence"] + 1
    body = commit_body(old["job"]["job_id"], old["lease_id"], old["fence"], world["co"])
    expect_error(db, "stale_lease", "select worker_commit_batch(%s,%s)", world["worker"], Jsonb(body))


def test_resume_skips_completed_steps(db, world):
    submit(db, world)
    leased = claim(db, world)["result"]["job"]
    j = leased["job"]["job_id"]
    step = json.loads((FIX / "wc_checkpoint_request.json").read_text())["data"]["step"]
    q(db, "select worker_checkpoint(%s,%s,%s,%s,%s)", world["worker"], j, leased["lease_id"], leased["fence"], Jsonb(step))
    q(db, "update research_jobs set lease_expires_at = now() - interval '1 second' where id = %s", j)
    again = claim(db, world)["result"]["job"]
    assert [s["step_key"] for s in again["job"]["completed_steps"]] == [step["step_key"]]


def test_cancel_flow(db, world):
    submit(db, world)
    leased = claim(db, world)["result"]["job"]
    j, l, f = leased["job"]["job_id"], leased["lease_id"], leased["fence"]
    # analyst2 is in another workspace -> forbidden; viewer -> forbidden
    expect_error(db, "forbidden", "select cancel_research(%s,%s)", world["ids"]["analyst2"], j)
    expect_error(db, "forbidden", "select cancel_research(%s,%s)", world["ids"]["viewer"], j)
    q(db, "select cancel_research(%s,%s)", world["ids"]["analyst"], j)
    hb = q(db, "select worker_heartbeat(%s,%s,%s,%s)", world["worker"], j, l, f)[0][0]
    assert hb["cancel_requested"] is True
    expect_error(db, "cancelled", "select worker_commit_batch(%s,%s)", world["worker"], Jsonb(commit_body(j, l, f, world["co"])))
    q(db, "select worker_complete(%s,%s,%s,%s,'partial','stopped',%s)", world["worker"], j, l, f, ["remaining_sources"])
    assert q(db, "select state from research_jobs where id = %s", j)[0][0] == "cancelled"


def test_cancel_queued_job_is_immediate_and_cascades(db, world):
    r = submit(db, world, request_type="live_discovery", company_id=None)
    parent = r["job_id"]
    req = q(db, "select request_id from research_jobs where id = %s", parent)[0][0]
    child = q(db, "insert into research_jobs (workspace_id, request_id, parent_job_id, kind, depth, limits) "
                  "values (%s,%s,%s,'company_research','quick_screen','{}') returning id", world["ws"], req, parent)[0][0]
    q(db, "select cancel_research(%s,%s)", world["ids"]["admin"], parent)
    states = dict(q(db, "select id::text, state from research_jobs where id in (%s,%s)", parent, child))
    assert set(states.values()) == {"cancelled"}


def test_retryable_fail_requeues_then_gives_up(db, world):
    submit(db, world)
    for attempt in range(1, 4):
        leased = claim(db, world)["result"]["job"]
        assert leased is not None, attempt
        q(db, "select worker_fail(%s,%s,%s,%s,'network','timeout',true)", world["worker"], leased["job"]["job_id"], leased["lease_id"], leased["fence"])
    assert q(db, "select state from research_jobs")[0][0] == "failed"


def test_private_draft_job_hidden_from_other_members(db, world):
    r = submit(db, world)
    q(db, "update research_jobs set visibility = 'private', kind = 'draft' where id = %s", r["job_id"])
    as_user(db, world["ids"]["viewer"])
    assert q(db, "select count(*) from research_jobs")[0][0] == 0
    as_admin_role(db)
    as_user(db, world["ids"]["analyst"])
    assert q(db, "select count(*) from research_jobs")[0][0] == 1


def test_server_grounding_requires_every_cited_excerpt(db, world):
    submit(db, world)
    leased = claim(db, world)["result"]["job"]
    body = commit_body(leased["job"]["job_id"], leased["lease_id"], leased["fence"], world["co"])
    subject = body["candidate_claims"][0]
    assert subject["support"][0]["quote"] in body["snapshots"][0]["excerpt"]
    subject["support"].append({**subject["support"][0], "quote":"Outside the retained excerpt."})
    q(db, "select worker_commit_batch(%s,%s)", world["worker"], Jsonb(body))
    assert q(db, "select grounding_checked_by from claims where claim_key=%s", subject["claim_key"]) == [("worker",)]
