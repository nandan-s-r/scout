"""Service RPCs write to a declared audience; ordinary JWT readers see the same scope."""
from uuid import uuid4

from psycopg.types.json import Jsonb
from test_company_identity import records
from test_db import as_admin_role, as_user, claim, db, expect_error, q, submit, world
from test_evidence_intake import citation, save

MUTATE = "select analyst_mutate(%s,%s,%s)"
DECIDE = "select decision_mutate(%s,%s,%s)"
PROOF = "select assess_technical_evidence(%s,%s,%s)"
DRAFT = "select request_draft(%s,%s,%s)"
IDENTITY = "select review_company_identity(%s,%s,%s)"


def service(db):
    as_admin_role(db)
    q(db, "set local role service_role")


def evidence(db, world):
    return save(db, world, citation(company_id=str(world["co"])))["claim_id"]


def private_job(db, world):
    jid = submit(db, world)["job_id"]
    q(db, "update research_jobs set visibility='private',state='partial' where id=%s", jid)
    return jid


def private_support(db, ref, job_id):
    q(db, """update source_snapshots set job_id=%s
             where id=(select snapshot_id from claim_support where claim_id=%s)""", job_id, ref)


def test_review_and_founder_scope_including_legacy_derivations(db, world):
    ws, who = world["ws"], world["ids"]
    service(db)
    ref, jid = evidence(db, world), private_job(db, world)
    q(db, "update claims set field_path='team.reported_founder',value=%s where id=%s",
      Jsonb({"kind": "text", "text": "Fixture Founder"}), ref)
    confirm = dict(op="confirm_founder", claim_id=ref)
    person = q(db, MUTATE, who["analyst"], ws, Jsonb(confirm))[0][0]
    private_support(db, ref, jid)
    # A historical public confirmation cannot publish this private source again.
    for actor in ("admin", "analyst"):
        expect_error(db, "not_found", MUTATE, who[actor], ws, Jsonb(confirm))
    review = dict(op="review_claim", claim_id=ref, status="analyst_confirmed", reason="Checked original record.")
    expect_error(db, "not_found", MUTATE, who["admin"], ws, Jsonb(review))
    expect_error(db, "forbidden", MUTATE, who["viewer"], ws, Jsonb(review))
    assert q(db, MUTATE, who["analyst"], ws, Jsonb(review))[0][0]["id"] == ref
    standalone = q(db, "insert into people(workspace_id,display_name) values(%s,'Independent fixture') returning id", ws)[0][0]
    for actor in ("admin", "analyst", "viewer"):
        as_user(db, who[actor])
        assert not q(db, "select id from company_person_roles where id=%s", person["id"])
        assert not q(db, "select id from people where id=%s", person["person_id"])
        assert q(db, "select id from people where id=%s", standalone) == [(standalone,)]
    service(db)
    other = evidence(db, world)
    q(db, "update claims set field_path='team.reported_founder',value=%s where id=%s",
      Jsonb({"kind": "text", "text": "Another Fixture Founder"}), other)
    expect_error(db, "not_found", MUTATE, who["analyst"], ws, Jsonb(
        dict(op="confirm_founder", claim_id=other, person_id=person["person_id"])))
    for actor in ("analyst", "admin"):
        expect_error(db, "not_found", DRAFT, who[actor], ws, Jsonb(dict(
            recipient_person_id=person["person_id"], evidence_claim_ids=[other], goal="Synthetic follow-up",
            schema_version="1.0", format="short_note", idempotency_key=str(uuid4()))))
    assert q(db, "select count(*) from people where id=%s", person["person_id"]) == [(1,)]


def test_identity_eligibility_keeps_work_accounting(db, world):
    service(db)
    ws, who, jid = world["ws"], world["ids"], private_job(db, world)
    alias, canon, link = records(db, world)
    q(db, IDENTITY, who["analyst"], ws, Jsonb(link))
    private_support(db, canon["claim_id"], jid)
    for actor in ("analyst", "admin"):
        expect_error(db, "invalid_contract", IDENTITY, who[actor], ws, Jsonb(link))
    # The service role is also used to prepare worker qualification context.
    assert str(q(db, "select canonical_id from qualification_identity_members where company_id=%s", alias["company_id"])[0][0]) == alias["company_id"]
    assert str(q(db, "select canonical_id from company_identity_members where company_id=%s", alias["company_id"])[0][0]) == canon["company_id"]
    for actor in ("analyst", "admin"):
        as_user(db, who[actor])
        assert not q(db, "select id from company_identity_links where id=%s", link["link_id"])
        assert str(q(db, "select canonical_id from qualification_identity_members where company_id=%s", alias["company_id"])[0][0]) == alias["company_id"]
    service(db)
    undo = dict(op="undo_identity_link", link_id=link["link_id"], reason="Separate these records.")
    expect_error(db, "not_found", IDENTITY, who["admin"], ws, Jsonb(undo))
    assert q(db, IDENTITY, who["analyst"], ws, Jsonb(undo))[0][0]["id"] == link["link_id"]


def decision(world, refs, **extra):
    return dict(op="decision_create", company_id=str(world["co"]), decision_id=str(uuid4()),
                label="watch", rationale="Synthetic evaluation.", research_as_of="2026-11-30",
                evidence_claim_ids=refs) | extra


def test_decision_citations_and_full_history_on_visibility_change(db, world):
    service(db)
    ws, who = world["ws"], world["ids"]
    jid, ref = private_job(db, world), evidence(db, world)
    private_support(db, ref, jid)
    for args in (dict(evidence_claim_ids=[ref]), dict(considered_job_id=jid)):
        entry = decision(world, [], **args)
        shared = entry | {"visibility": "team"}
        expect_error(db, "invalid_contract" if "evidence_claim_ids" in args else "not_found",
                     DECIDE, who["analyst"], ws, Jsonb(shared))
        expect_error(db, "invalid_contract" if "evidence_claim_ids" in args else "not_found",
                     DECIDE, who["admin"], ws, Jsonb(entry))
        assert q(db, DECIDE, who["analyst"], ws, Jsonb(entry))[0][0]["version"] == 1
        # A later revision without the private references cannot publish the earlier rationale.
        edit = entry | dict(op="decision_revise", expected_version=1, evidence_claim_ids=[], considered_job_id=None)
        assert q(db, DECIDE, who["analyst"], ws, Jsonb(edit))[0][0]["version"] == 2
        share = dict(op="decision_set_visibility", decision_id=entry["decision_id"], expected_version=2, visibility="team")
        expect_error(db, "invalid_contract", DECIDE, who["analyst"], ws, Jsonb(share))
        assert q(db, "select current_revision, visibility from investment_decisions where id=%s", entry["decision_id"]) == [(2,"private")]
    later_private = evidence(db, world)
    shared = decision(world, [later_private], visibility="team")
    q(db, DECIDE, who["analyst"], ws, Jsonb(shared))
    expect_error(db, "invalid_contract", DECIDE, who["analyst"], ws, Jsonb(shared | dict(
        op="decision_revise", expected_version=1, evidence_claim_ids=[ref])))
    private_support(db, later_private, jid)
    for actor, sees in (("analyst", True), ("admin", False), ("viewer", False)):
        as_user(db, who[actor])
        for table, col in (("investment_decisions","id"), ("investment_decision_revisions","decision_id"),
                           ("current_investment_decisions","decision_id")):
            assert bool(q(db, f"select {col} from {table} where {col}=%s", shared["decision_id"])) == sees

    service(db)
    q(db, "update research_jobs set owner_id=%s where id=%s", who["admin"], jid)
    withdraw = dict(op="decision_set_visibility", decision_id=shared["decision_id"], expected_version=1, visibility="private")
    assert q(db, DECIDE, who["analyst"], ws, Jsonb(withdraw))[0][0]["version"] == 2


def test_technical_support_counters_and_superseded_history(db, world):
    service(db)
    ws, who = world["ws"], world["ids"]
    jid, good, counter = private_job(db, world), evidence(db, world), evidence(db, world)
    entry = dict(op="technical_assess", company_id=str(world["co"]), dimension="prototype",
                 basis="measured", status="unknown", explanation="Synthetic measurement.",
                 supporting_claim_ids=[good], counter_claim_ids=[])
    first = q(db, PROOF, who["analyst"], ws, Jsonb(entry))[0][0]["id"]
    second = q(db, PROOF, who["analyst"], ws, Jsonb(entry | dict(supersedes_id=first, counter_claim_ids=[counter])))[0][0]["id"]
    private_support(db, counter, jid)
    for actor in ("analyst", "admin"):
        for ids in (dict(supporting_claim_ids=[counter]), dict(counter_claim_ids=[counter]), {}):
            expect_error(db, "invalid_contract", PROOF, who[actor], ws, Jsonb(entry | ids | dict(supersedes_id=second)))
    assert not q(db, "select id from current_technical_evidence")
    as_user(db, who["viewer"])
    assert [str(r[0]) for r in q(db, "select id from technical_evidence")] == [first]
    assert not q(db, "select id from current_technical_evidence")


def test_draft_visibility_at_request_and_generation(db, world):
    service(db)
    ws, who = world["ws"], world["ids"]
    ref, jid = evidence(db, world), private_job(db, world)
    person = q(db, "insert into people(workspace_id,display_name) values(%s,'Fixture recipient') returning id", ws)[0][0]
    data = dict(schema_version="1.0", recipient_person_id=str(person), evidence_claim_ids=[ref], format="short_note",
                goal="Discuss this synthetic finding.", idempotency_key=str(uuid4()))
    queued = q(db, DRAFT, who["admin"], ws, Jsonb(data))[0][0]
    private_support(db, ref, jid)
    expect_error(db, "invalid_contract", DRAFT, who["admin"], ws, Jsonb(data | dict(idempotency_key=str(uuid4()))))
    own = q(db, DRAFT, who["analyst"], ws, Jsonb(data))[0][0]
    claim(db, world)
    claim(db, world)
    assert q(db, "select state,current_revision from drafts where id=%s", queued["draft_id"]) == [("needs_context",0)]
    assert q(db, "select count(*) from draft_revisions where draft_id=%s", queued["draft_id"]) == [(0,)]
    assert q(db, "select current_revision from drafts where id=%s", own["draft_id"]) == [(1,)]

    # Previously generated text remains private to its author following a transfer
    # of the underlying source job; new revisions only carry available citations.
    q(db, "update research_jobs set owner_id=%s where id=%s", who["admin"], jid)
    exported = Jsonb(dict(kind="draft", draft_id=own["draft_id"], revision=1))
    read = "select research_export(%s,%s,%s)"
    assert "optical interconnects" in q(db, read, who["analyst"], ws, exported)[0][0]["body"].lower()
    expect_error(db, "not_found", read, who["admin"], ws, exported)
    edit = Jsonb(dict(op="revise_draft", draft_id=own["draft_id"], expected_revision=1, body="Author-only revision."))
    q(db, MUTATE, who["analyst"], ws, edit)
    assert q(db, "select evidence_claim_ids from draft_revisions where draft_id=%s and revision=2", own["draft_id"]) == [([],)]


def test_scope_helper_privileges(db, world):
    for role in ("anon", "authenticated"):
        for fn in ("public._validate_profile_evidence(uuid,uuid,uuid[],uuid)",
                   "scout_internal.workspace_person(uuid,uuid)", "public._claim_available(uuid)"):
            assert not q(db, "select has_function_privilege(%s,%s,'execute')", role, fn)[0][0]
    as_user(db, world["ids"]["outsider"])
    assert not q(db, "select scout_internal.member_can_read_person(%s,%s)", world["ws"], str(uuid4()))[0][0]
