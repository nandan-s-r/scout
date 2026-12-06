"""Exercise private analyst actions using the same service role as the hosted functions."""
import uuid

from psycopg.types.json import Jsonb
from test_db import as_admin_role, as_user, claim, commit_body, db, expect_error, q, submit, world


def mutate(conn, env, op, **payload):
    return q(conn, "select analyst_mutate(%s,%s,%s)", env["ids"]["analyst"], env["ws"], Jsonb({"op": op, **payload}))[0][0]


def test_notes_shortlists_and_tasks(db, world):
    ws, co, who = world["ws"], str(world["co"]), world["ids"]
    q(db, "set local role service_role")
    note = {"op": "add_note", "company_id": co, "body": "Ask about validation", "visibility": "private"}
    expect_error(db, "forbidden", "select analyst_mutate(%s,%s,%s)", who["viewer"], ws, Jsonb(note))
    expect_error(db, "not_found", "select analyst_mutate(%s,%s,%s)", who["analyst"], ws, Jsonb(note | {"company_id": str(world["co2"])}))
    mutate(db, world, **note)
    lst = mutate(db, world, "create_shortlist", name="Materials", visibility="team")["id"]
    for _ in range(2):
        mutate(db, world, "set_shortlist_member", company_id=co, shortlist_id=lst, included=True)
    task = mutate(db, world, "add_task", company_id=co, body="Check registration")
    mutate(db, world, "set_task_done", task_id=task["id"], done=True)
    as_admin_role(db)
    as_user(db, who["viewer"])
    assert q(db, "select count(*) from analyst_tasks") == [(0,)]
    assert q(db, "select count(*) from analyst_notes") == [(0,)]
    assert q(db, "select count(*) from shortlist_members") == [(1,)]


def test_membership_and_token_lifecycle(db, world):
    ws, who = world["ws"], world["ids"]
    q(db, "set local role service_role")
    sql = "select manage_membership(%s,%s,%s,%s)"
    listing = Jsonb({"op": "list_members"})
    expect_error(db, "forbidden", sql, who["analyst"], ws, listing, None)
    assert len(q(db, sql, who["admin"], ws, listing, None)[0][0]["members"]) == 3
    member = {"op": "set_member", "member_id": str(who["outsider"]), "role": "analyst", "status": "active"}
    assert q(db, sql, who["admin"], ws, Jsonb(member), None)[0][0]["status"] == "active"
    expect_error(db, "invalid_contract", sql, who["admin"], ws, Jsonb(member | {"member_id": str(who["admin"])}), None)
    expect_error(db, "not_found", sql, who["admin"], ws, Jsonb(member | {"member_id": str(uuid.uuid4())}), None)
    assert q(db, sql, who["admin"], ws, Jsonb({"op": "rotate_worker", "worker_id": str(world["worker"])}), "b"*64)
    assert not q(db, "select * from worker_authenticate(%s)", world["token_hash"])
    assert q(db, "select * from worker_authenticate(%s)", "b"*64)


def test_draft_lifecycle_and_visibility(db, world):
    ws, who = world["ws"], world["ids"]
    q(db, "set local role service_role")
    submit(db, world)
    leased = claim(db, world)["result"]["job"]
    body = commit_body(leased["job"]["job_id"], leased["lease_id"], leased["fence"], world["co"])
    commits = q(db, "select worker_commit_batch(%s,%s)", world["worker"], Jsonb(body))[0][0]
    evidence = commits["result"]["accepted_claims"][0]["claim_id"]
    person = q(db, "insert into people(workspace_id,display_name) values (%s,'Asha') returning id", ws)[0][0]
    mutate(db, world, "review_claim", claim_id=evidence, status="analyst_confirmed", reason="Checked source excerpt")
    assessment = q(db, "select id from qualification_assessments")[0][0]
    mutate(db, world, "review_qualification", assessment_id=str(assessment), dimension="india_base", state="review", reason="Check updated filings")
    assert q(db, "select state from qualification_reviews") == [("review",)]
    draft = {"schema_version": "1.0", "recipient_person_id": str(person), "evidence_claim_ids": [evidence], "format": "email",
             "goal": "Can we discuss this technology?", "idempotency_key": str(uuid.uuid4())}
    args = who["analyst"], ws, Jsonb(draft)
    result = q(db, "select request_draft(%s,%s,%s)", *args)[0][0]
    assert q(db, "select request_draft(%s,%s,%s)", *args)[0][0]["replayed"]
    expect_error(db, "idempotency_conflict", "select request_draft(%s,%s,%s)", who["analyst"], ws, Jsonb(draft | {"goal": "Different goal"}))
    assert claim(db, world)["result"]["job"] is None
    assert q(db, "select state from research_jobs where id=%s", result["job_id"]) == [("completed",)]
    draft_id = result["draft_id"]
    assert q(db, "select state,current_revision from drafts where id=%s", draft_id) == [("needs_context", 1)]
    revision = q(db, "select body,evidence_claim_ids from draft_revisions where draft_id=%s", draft_id)[0]
    assert "Hi Asha" in revision[0] and "silicon photonics" in revision[0] and str(revision[1][0]) == evidence
    expect_error(db, "invalid_contract", "select analyst_mutate(%s,%s,%s)", who["analyst"], ws, Jsonb(
        {"op": "review_draft", "draft_id": draft_id, "expected_revision": 1}))
    sender = mutate(db, world, "save_sender", sender_name="Fran", title="Analyst", signature="Fran, Analyst")["id"]
    mutate(db, world, "revise_draft", draft_id=draft_id, body="Edited by analyst", expected_revision=1, sender_profile_id=sender)
    mutate(db, world, "review_draft", draft_id=draft_id, expected_revision=2)
    mutate(db, world, "review_claim", claim_id=evidence, status="disputed", reason="Source correction")
    assert q(db, "select state,current_revision from drafts where id=%s", draft_id) == [("review_required", 2)]
    expect_error(db, "invalid_contract", "select analyst_mutate(%s,%s,%s)", who["analyst"], ws, Jsonb(
        {"op": "review_draft", "draft_id": draft_id, "expected_revision": 2}))
    mutate(db, world, "revise_draft", draft_id=draft_id, body="Second edit", expected_revision=2)
    assert q(db, "select state,current_revision from drafts") == [("edited", 3)]
    expect_error(db, "idempotency_conflict", "select analyst_mutate(%s,%s,%s)", who["analyst"], ws, Jsonb(
        {"op": "review_draft", "draft_id": draft_id, "expected_revision": 2}))
    mutate(db, world, "archive_draft", draft_id=draft_id, expected_revision=3)
    export_args = Jsonb({"kind":"draft","draft_id":draft_id,"revision":2})
    result = q(db,"select research_export(%s,%s,%s)",who["analyst"],ws,export_args)[0][0]
    assert result["body"] == "Edited by analyst"
    expect_error(db,"not_found","select research_export(%s,%s,%s)",who["admin"],ws,export_args)
    q(db,"update workspace_members set status='revoked' where workspace_id=%s and user_id=%s",ws,who["analyst"])
    expect_error(db,"forbidden","select research_export(%s,%s,%s)",who["analyst"],ws,export_args)
    as_admin_role(db)
    as_user(db, who["admin"])
    for table in ("drafts", "draft_revisions", "sender_profiles"):
        assert q(db, f"select count(*) from {table}") == [(0,)]
    assert q(db, "select count(*) from research_requests where request_type='draft'") == [(0,)]


def test_analyst_rpc_grants(db):
    names = ["analyst_mutate(uuid,uuid,jsonb)", "request_draft(uuid,uuid,jsonb)",
             "manage_membership(uuid,uuid,jsonb,text)", "scoped_cancel(uuid,uuid,uuid)"]
    for name in names:
        for role in ("anon", "authenticated"):
            assert not q(db, "select has_function_privilege(%s,%s,'execute')", role, name)[0][0]


def test_founder_confirmation_and_cancelled_draft(db, world):
    ws, who = world["ws"], world["ids"]
    q(db, "set local role service_role")
    submit(db, world)
    leased = claim(db, world)["result"]["job"]
    body = commit_body(leased["job"]["job_id"], leased["lease_id"], leased["fence"], world["co"])
    evidence = q(db, "select worker_commit_batch(%s,%s)", world["worker"], Jsonb(body))[0][0]["result"]["accepted_claims"][0]["claim_id"]
    q(db, "update claims set field_path='team.reported_founder',source_role='first_party',value=%s where id=%s",
      Jsonb({"kind": "text", "text": "Priya Patel"}), evidence)
    namesake = q(db, "insert into people(workspace_id,display_name) values(%s,'Priya Patel') returning id", ws)[0][0]
    link = mutate(db, world, "confirm_founder", claim_id=evidence)
    assert link["person_id"] != str(namesake)
    assert mutate(db, world, "confirm_founder", claim_id=evidence) == link
    expect_error(db, "idempotency_conflict", "select analyst_mutate(%s,%s,%s)", who["analyst"], ws,
                 Jsonb({"op": "confirm_founder", "claim_id": evidence, "person_id": str(namesake)}))
    draft = {"schema_version": "1.0", "recipient_person_id": link["person_id"], "evidence_claim_ids": [evidence],
             "format":"short_note", "goal":"Could we discuss your work?", "idempotency_key":str(uuid.uuid4())}
    result = q(db, "select request_draft(%s,%s,%s)", who["analyst"], ws, Jsonb(draft))[0][0]
    expect_error(db, "not_found", "select scoped_cancel(%s,%s,%s)", who["admin"], ws, result["job_id"])
    assert q(db, "select scoped_cancel(%s,%s,%s)", who["analyst"], ws, result["job_id"])[0][0]["state"] == "cancelled"
    claim(db, world)
    assert q(db, "select state,current_revision from drafts") == [("archived", 0)]


def test_admin_audit_summary_hides_private_events_and_payload(db, world):
    ws, who = world["ws"], world["ids"]
    q(db, "set local role service_role")
    q(db, "insert into audit_events(workspace_id, action, detail) values (%s,'member_set',%s),(%s,'add_note',%s)",
      ws, Jsonb({"confidential": "internal"}), ws, Jsonb({"body": "private"}))
    sql = "select workspace_audit_summary(%s,%s,%s)"
    expect_error(db, "forbidden", sql, who["analyst"], ws, None)
    events = q(db, sql, who["admin"], ws, None)[0][0]["events"]
    assert events[0]["action"] == "member_set"
    assert all(set(e) == {"action","created_at","cursor"} for e in events)
    assert all(e["action"] in {"member_set","worker_registered","worker_token_rotated"} for e in events)
    older = q(db, sql, who["admin"], ws, int(events[0]["cursor"]))[0][0]["events"]
    assert all(int(e["cursor"]) < int(events[0]["cursor"]) for e in older)
    assert not q(db, "select has_function_privilege('authenticated','workspace_audit_summary(uuid,uuid,bigint)','execute')")[0][0]
