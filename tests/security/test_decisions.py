import uuid
from psycopg.types.json import Jsonb
from test_db import as_admin_role, as_user, claim, commit_body, db, expect_error, q, submit, world


def test_private_decision_revisions_and_sharing(db, world):
    ws, user, co = world["ws"], world["ids"], str(world["co"])
    did = str(uuid.uuid4())
    call = "select decision_mutate(%s,%s,%s)"
    data = dict(op="decision_create", company_id=co, decision_id=did, label="revisit",
                research_as_of="2026-11-30", rationale="Await the measured result.", evidence_claim_ids=[])
    q(db, "set local role service_role")
    expect_error(db, "invalid_contract", call, user["analyst"], ws, Jsonb(data))
    data["revisit_trigger"] = "Independent measurement"
    expect_error(db, "forbidden", call, user["viewer"], ws, Jsonb(data))
    assert q(db, call, user["analyst"], ws, Jsonb(data))[0][0]["version"] == 1
    share = dict(op="decision_set_visibility", decision_id=did, expected_version=1, visibility="team")
    expect_error(db, "not_found", call, user["admin"], ws, Jsonb(share))
    as_admin_role(db)
    as_user(db, user["admin"])
    assert not q(db, "select * from investment_decisions")
    assert not q(db, "select * from investment_decision_revisions")
    as_admin_role(db)
    q(db, "set local role service_role")
    assert q(db, call, user["analyst"], ws, Jsonb(share))[0][0]["version"] == 2
    expect_error(db, "idempotency_conflict", call, user["analyst"], ws, Jsonb(share))
    q(db, "update companies set display_name='Renamed' where id=%s", co)
    as_admin_role(db)
    as_user(db, user["viewer"])
    assert q(db, "select d.current_revision,r.rationale from investment_decisions d join investment_decision_revisions r "
             "on r.decision_id=d.id where r.revision=1 and d.company_id=%s", co) == [(2,data["rationale"])]
    as_admin_role(db)
    q(db, "update workspace_members set status='revoked' where workspace_id=%s and user_id=%s",ws,user["viewer"])
    as_user(db,user["viewer"])
    assert not q(db,"select * from investment_decision_revisions")


def test_technical_proof_origin_contradiction_and_invalidation(db, world):
    ws, who = world["ws"], world["ids"]
    q(db, "set local role service_role")
    submit(db,world)
    leased=claim(db,world)["result"]["job"]
    batch=commit_body(leased["job"]["job_id"],leased["lease_id"],leased["fence"],world["co"])
    evidence=q(db,"select worker_commit_batch(%s,%s)",world["worker"],Jsonb(batch))[0][0]["result"]["accepted_claims"][0]["claim_id"]
    call="select assess_technical_evidence(%s,%s,%s)"
    data=dict(op="technical_assess",company_id=str(world["co"]),dimension="performance",basis="simulated",
              status="demonstrated",test_conditions="300K",explanation="A numerical simulation",supporting_claim_ids=[evidence],counter_claim_ids=[])
    expect_error(db,"invalid_contract",call,who["analyst"],ws,Jsonb(data))
    data.update(status="independently_supported",basis="independent_test")
    q(db,"update claims set source_role='syndicated',origin_family='same-release' where id=%s",evidence)
    expect_error(db,"invalid_contract",call,who["analyst"],ws,Jsonb(data))
    q(db,"update claims set source_role='independent',origin_family='measurement-lab' where id=%s",evidence)
    one=q(db,call,who["analyst"],ws,Jsonb(data))[0][0]["id"]
    expect_error(db,"idempotency_conflict",call,who["analyst"],ws,Jsonb(data))
    data.update(supersedes_id=one)
    two=q(db,call,who["admin"],ws,Jsonb(data))[0][0]["id"]
    q(db,"update claims set status='disputed' where id=%s",evidence)
    assert q(db,"select invalidated_at is not null from technical_evidence where id=%s",two)==[(True,)]
    expect_error(db,"invalid_contract",call,who["analyst"],ws,Jsonb(data|{"supersedes_id":two}))
    expect_error(db,"not_found",call,who["analyst"],ws,Jsonb(data|{"company_id":str(world["co2"])}))
    expect_error(db,"forbidden",call,who["viewer"],ws,Jsonb(data))
    for table in ("technical_evidence","investment_decisions","investment_decision_revisions"):
        assert not q(db,"select has_table_privilege('authenticated',%s,'UPDATE')",table)[0][0]


def test_archiving_is_an_append_and_no_worker_reads(db, world):
    ws,user,co=world["ws"],world["ids"],str(world["co"])
    did=str(uuid.uuid4())
    call="select decision_mutate(%s,%s,%s)"
    q(db,"set local role service_role")
    entry=dict(op="decision_create",decision_id=did,company_id=co,label="watch",rationale="Observe independently.",
               research_as_of="2026-11-30",evidence_claim_ids=[])
    q(db,call,user["analyst"],ws,Jsonb(entry))
    edit=entry|dict(op="decision_revise",expected_version=1,label="pursue",rationale="Worth a meeting")
    q(db,call,user["analyst"],ws,Jsonb(edit))
    q(db,call,user["analyst"],ws,Jsonb(dict(op="decision_archive",decision_id=did,expected_version=2,rationale="Mandate changed")))
    assert q(db,"select revision,label from investment_decision_revisions order by revision")==[(1,"watch"),(2,"pursue"),(3,"archived")]
    # A private judgement should neither suppress renewed research nor be passed to a worker.
    submit(db,world)
    job=claim(db,world)["result"]["job"]["job"]
    assert "Worth a meeting" not in str(job) and "Observe independently." not in str(job)
    for fn in ("decision_mutate(uuid,uuid,jsonb)","assess_technical_evidence(uuid,uuid,jsonb)"):
        assert not q(db,"select has_function_privilege('authenticated',%s,'EXECUTE')",fn)[0][0]


def test_demo_requires_observed_test_and_retains_counterevidence(db, world):
    ws, who = world["ws"], world["ids"]
    q(db,"set local role service_role")
    submit(db,world)
    leased=claim(db,world)["result"]["job"]
    batch=commit_body(leased["job"]["job_id"],leased["lease_id"],leased["fence"],world["co"])
    original=batch["candidate_claims"][0]
    other=original | {"claim_key":"temperature-limit","field_path":"test.temperature_limit"}
    batch["candidate_claims"].append(other)
    commit=q(db,"select worker_commit_batch(%s,%s)",world["worker"],Jsonb(batch))[0][0]
    ids={c["claim_key"]:c["claim_id"] for c in commit["result"]["accepted_claims"]}
    support, counter = ids[original["claim_key"]], ids[other["claim_key"]]
    call="select assess_technical_evidence(%s,%s,%s)"
    data=dict(op="technical_assess",company_id=str(world["co"]),dimension="prototype",status="demonstrated",
              supporting_claim_ids=[support],counter_claim_ids=[],test_conditions="Laboratory",explanation="Read the published result.")
    for basis in ("simulated","patent_application","granted_patent","university_owned_ip","pilot","paid_customer"):
        expect_error(db,"invalid_contract",call,who["analyst"],ws,Jsonb(data|{"basis":basis}))
    data.update(status="disputed",basis="measured",counter_claim_ids=[counter])
    first=q(db,call,who["analyst"],ws,Jsonb(data))[0][0]["id"]
    replacement=q(db,call,who["analyst"],ws,Jsonb(data|{"status":"unknown","counter_claim_ids":[],"supersedes_id":first}))[0][0]["id"]
    assert q(db,"select counter_claim_ids::text[] from technical_evidence where id=%s",replacement)==[([counter],)]
    q(db,"update claim_support set quote='Revised excerpt' where claim_id=%s",counter)
    assert q(db,"select needs_review from current_technical_evidence")==[(True,)]
