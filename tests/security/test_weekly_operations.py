from uuid import uuid4

from psycopg.types.json import Jsonb

from test_db import as_admin_role, db, expect_error, q, submit, world
from test_screening import review, setup_profile

EXPORT = "select public.research_export(%s,%s,%s)"
MONDAY = "2024-06-02 18:30:00+00"
NEXT_MONDAY = "2024-06-09 18:30:00+00"


def report(conn, w, role="analyst", week="2024-06-09"):
    q(conn, "set local role service_role")
    result = q(conn, EXPORT, w["ids"][role], w["ws"], Jsonb({"kind": "weekly_operations", "week_of": week}))[0][0]
    as_admin_role(conn)
    return result


def test_week_bounds_current_screening_coverage_and_live_queue(db, world):
    ws, users = world["ws"], world["ids"]
    assessment, job, evidence = setup_profile(db, world, "researched_profile")
    q(db, "update qualification_assessments set created_at=%s::timestamptz-interval '1 day' where workspace_id=%s", MONDAY, ws)
    q(db, "update qualification_assessments set created_at=%s where id=%s", MONDAY, assessment)
    for dim, cid in evidence.items():
        review(db, world, assessment, dim, [cid])
    # These human confirmations were made much later than the measurement week.
    before = report(db, world)
    assert (before["week_start"], before["week_end"], before["timezone"]) == ("2024-06-03", "2024-06-09", "Asia/Kolkata")
    assert before["screening"] == dict(active_companies=1, qualified=1, review=0, rejected=0, dimensions_with_evidence=6, dimensions_total=6, evidence_coverage_percent=100)

    hidden_co = q(db, "insert into companies(workspace_id,display_name) values(%s,'Private assessment') returning id", ws)[0][0]
    secret = submit(db, world, user="admin", company_id=str(hidden_co))["job_id"]
    visible = submit(db, world)["job_id"]
    q(db, "update research_jobs set visibility='private',created_at='2000-01-01Z' where id=%s", secret)
    q(db, "update research_jobs set created_at='2001-01-01Z' where id=%s", visible)
    q(db, "update worker_nodes set last_heartbeat_at=now() where id=%s", world["worker"])
    q(db, """insert into qualification_assessments(workspace_id,company_id,mandate_version_id,research_as_of,
      assessed_at,created_at,rules_version,dimensions,job_id) select workspace_id,%s,mandate_version_id,research_as_of,
      assessed_at,%s,'fixture','{}',%s from qualification_assessments where id=%s""", hidden_co, MONDAY, secret, assessment)

    result = report(db, world)
    assert result["screening"] == before["screening"]
    assert result["oldest_queued_job"]["job_id"] == visible
    assert result["workers"] == dict(recent=1, overdue=0, never_connected=0, disabled=0)
    own = report(db, world, "admin")
    assert own["screening"]["active_companies"] == 2 and own["screening"]["review"] == 1
    assert own["oldest_queued_job"]["job_id"] == secret
    q(db, """update qualification_assessments set dimensions='{"company_identity":{"state":"fail","reasons":["Synthetic failure"],"evidence_claim_keys":[]}}'
      where workspace_id=%s and company_id=%s""", ws, hidden_co)
    assert report(db, world, "admin")["screening"]["rejected"] == 1
    assert report(db, world)["screening"]["rejected"] == 0
    # A quiet week still returns current operational state.
    quiet = report(db, world, week="2003-01-10")
    assert not any(quiet["screening"].values()) and quiet["usage"] == []
    assert quiet["oldest_queued_job"]["job_id"] == visible and quiet["oldest_queued_job"]["age_seconds"] > 0

    q(db, "update qualification_assessments set created_at=%s where id=%s", NEXT_MONDAY, assessment)
    assert report(db, world)["screening"]["active_companies"] == 0
    q(db, "update qualification_reviews set created_at=%s::timestamptz-interval '1 second' where assessment_id=%s", NEXT_MONDAY, assessment)
    q(db, "update qualification_assessments set created_at=%s::timestamptz-interval '1 day' where id=%s", MONDAY, assessment)
    assert report(db, world)["screening"]["active_companies"] == 1
    for who in ("viewer", "outsider", "analyst2"):
        expect_error(db, "forbidden", EXPORT, users[who], ws, Jsonb(dict(kind="weekly_operations", week_of="2024-06-03")))


def test_resource_attempts_do_not_leak_accounts_or_double_count_windows(db, world):
    ws = world["ws"]
    joint = submit(db, world)["job_id"]
    hidden_co = q(db, "insert into companies(workspace_id,display_name) values(%s,'Private usage') returning id", ws)[0][0]
    private = submit(db, world, user="admin", company_id=str(hidden_co))["job_id"]
    q(db, "update research_jobs set visibility='private' where id=%s", private)

    def attempt(job, stamp, outcome, reserved, settled=None, provider="tavily"):
        aid = uuid4()
        q(db, """insert into usage_attempts(workspace_id,job_id,attempt_id,provider,resource,fence,reserved,settled,outcome,
          reserved_at,expires_at,window_ids) values(%s,%s,%s,%s,'search_call',1,%s,%s,%s,%s,now(),'{}')""",
          ws, job, aid, provider, reserved, settled, outcome, stamp)
        return aid

    counted = attempt(joint, MONDAY, "charged", 8, 3)
    attempt(joint, MONDAY, "unknown", 5)
    attempt(joint, MONDAY, "reserved", 4)
    attempt(joint, MONDAY, "not_charged", 3, 0)
    attempt(private, MONDAY, "charged", 800, 720)
    attempt(joint, MONDAY, "charged", 2, 1, provider="private-account@example.invalid")
    attempt(joint, None, "unknown", 8)
    attempt(private, None, "unknown", 9)
    attempt(joint, NEXT_MONDAY, "charged", 10, 10)
    old, prior = uuid4(), uuid4()
    for start in ("2024-06-03", "2024-06-01"):
        window = q(db, """insert into usage_budget_windows(workspace_id,provider,resource,window_start,window_end,cap_units)
          values(%s,'tavily','search_call',%s,'2024-07-01',100) returning id""", ws, start)[0][0]
        # A duplicate legacy receipt recorded on the other side of Monday still
        # belongs to the week in which its first entry was made.
        q(db, "insert into usage_ledger values(%s,%s,%s,40,'charged',%s::timestamptz-%s::interval)",
          window, prior, joint, MONDAY, "1 second" if start == "2024-06-01" else "0 seconds")
        for aid, units in ((counted, 3), (old, 9)):
            q(db, "insert into usage_ledger values(%s,%s,%s,%s,'charged',%s)", window, aid, joint, units, MONDAY)
    got = report(db, world)
    assert "private-account" not in str(got) and got["undated_resource_attempts"] == 1
    groups = {x["provider_group"]: x for x in got["usage"]}
    assert groups["other"]["charged_units"] == 1
    assert groups["tavily"] == dict(provider_group="tavily", resource_group="search_call", resource_attempts=5,
        charged_units=12, pending_units=4, uncertain_units=5, uncharged_attempts=1)
