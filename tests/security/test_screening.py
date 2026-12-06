"""Reviewed results must retain a live, company-specific basis on the current profile."""
import uuid

from psycopg.types.json import Jsonb

from test_db import as_admin_role, as_user, claim, commit_body, db, expect_error, q, submit, world  # noqa: F401

FIELDS = {
    "company_identity": "website",
    "india_base": "headquarters.country",
    "incorporation_age": "legal.incorporation_date",
    "current_stage": "stage.assessed_current",
    "subtheme_relevance": "product.description",
    "product_startup": "product.startup",
}
REVIEW = "select review_qualification(%s,%s,%s)"


def setup_profile(db, world, depth):
    ws, co = world["ws"], world["co"]
    submit(db, world, depth=depth)
    leased = claim(db, world)["result"]["job"]
    job_id = leased["job"]["job_id"]
    body = commit_body(job_id, leased["lease_id"], leased["fence"], co)
    sn = body["snapshots"][0]["snapshot_id"]
    body["candidate_claims"] = []
    body["qualification_assessments"] = []
    q(db, "select worker_commit_batch(%s,%s)", world["worker"], Jsonb(body))
    legal = q(db, "insert into legal_entities(workspace_id,company_id,legal_name) values(%s,%s,'Legal Co') returning id", ws, co)[0][0]
    ids = {}
    for dimension, path in FIELDS.items():
        subject, sid = ("legal_entity", legal) if dimension == "incorporation_age" else ("company", co)
        citation = q(db, """insert into claims(workspace_id,subject_type,subject_id,field_path,value,status,source_role,
                valid_from,extractor_version,review_reason,reviewed_at,reviewed_by)
                values(%s,%s,%s,%s,'{"kind":"text","text":"example"}','analyst_confirmed','official_record',
                current_date,'fixture','Reviewed fixture',now(),%s) returning id""",
                ws, subject, sid, path, world["ids"]["analyst"])[0][0]
        q(db, """insert into claim_support(workspace_id,claim_id,snapshot_id,quote,start_offset,end_offset)
            values(%s,%s,%s,'silicon photonics transceivers',25,55)""",ws,citation,sn)
        ids[dimension] = str(citation)
    dimensions = {d: {"state": "pass","reasons": ["Fixture check"], "evidence_claim_keys": [c]} for d,c in ids.items()}
    assessment = q(db, """insert into qualification_assessments(workspace_id,company_id,mandate_version_id,
        research_as_of,assessed_at,rules_version,dimensions,job_id)
        select %s,%s,id,current_date,now(),'fixture',%s,%s from mandate_versions where workspace_id=%s
        returning id""",ws,co,Jsonb(dimensions),job_id,ws)[0][0]
    q(db, "update research_jobs set state='partial' where id=%s", job_id)
    return str(assessment), job_id, ids


def review(db, world, assessment, dim, citations):
    return q(db, REVIEW, world["ids"]["analyst"], world["ws"], Jsonb({
        "op":"review_qualification","assessment_id":assessment,"dimension":dim,"state":"pass",
        "reason":"Reviewed this dimension against the selected evidence","evidence_claim_ids":citations,
    }))


def test_results_require_all_six_citations_and_current_review(db,world):
    a, job, ids = setup_profile(db,world,"researched_profile")
    bucket = "select bucket,reviewed_passes from company_screening_results where id=%s"
    assert q(db,bucket,world["co"]) == [("Mandate dimensions pass",0)]
    for dim,c in ids.items():
        review(db,world,a,dim,[c])
    assert q(db,bucket,world["co"]) == [("Reviewed qualified",6)]
    as_user(db,world["ids"]["viewer"])
    assert q(db,"""select id from company_screening_results
        where workspace_id=%s and bucket='Reviewed qualified'""",world["ws"]) == [(world["co"],)]
    as_admin_role(db)
    parent = q(db,"""insert into research_jobs(workspace_id,request_id,kind,depth,limits,owner_id)
        select workspace_id,request_id,'discovery','quick_screen',limits,owner_id from research_jobs where id=%s returning id""",job)[0][0]
    q(db,"update research_jobs set parent_job_id=%s where id=%s",parent,job)
    progress="select total,finished,candidates,qualified from research_child_progress where parent_job_id=%s"
    assert q(db,progress,parent) == [(1,1,1,1)]
    as_user(db,world["ids"]["outsider"])
    assert not q(db,progress,parent)
    assert not q(db,bucket,world["co"])
    as_admin_role(db)
    c = ids["current_stage"]
    q(db,"update claims set status='disputed' where id=%s",c)
    assert q(db,progress,parent) == [(1,1,1,0)]
    assert q(db,bucket,world["co"]) == [("Possible fit",5)]
    q(db,"update claims set status='analyst_confirmed' where id=%s",c)
    assert q(db,bucket,world["co"]) == [("Possible fit",5)]
    # created_at and reviewed_at in the real system are separate transactions.
    q(db,"update qualification_reviews set created_at=created_at-interval '1 second'")
    review(db,world,a,"current_stage",[c])
    assert q(db,bucket,world["co"]) == [("Reviewed qualified",6)]
    q(db,"update qualification_assessments set created_at=created_at-interval '1 second' where id=%s",a)
    q(db,"""insert into qualification_assessments(workspace_id,company_id,mandate_version_id,research_as_of,
        assessed_at,rules_version,dimensions,job_id) select workspace_id,company_id,mandate_version_id,research_as_of,
        assessed_at,rules_version,dimensions,job_id from qualification_assessments where id=%s""",a)
    assert q(db,bucket,world["co"]) == [("Mandate dimensions pass",0)]
    expect_error(db,"idempotency_conflict",REVIEW,world["ids"]["analyst"],world["ws"],Jsonb({
        "op":"review_qualification","assessment_id":a,"dimension":"current_stage","state":"review","reason":"Older assessment"}))


def test_quick_screens_and_uncited_reviews_are_not_qualified(db,world):
    a, job, ids = setup_profile(db,world,"quick_screen")
    template={"op":"review_qualification","assessment_id":a,"dimension":"current_stage","state":"pass","reason":"Evidence reviewed"}
    for actor,keys,code in [
        ("viewer",[ids["current_stage"]],"forbidden"),("analyst",[ids["company_identity"]],"invalid_contract"),
        ("analyst",[str(uuid.uuid4()) for _ in range(21)],"invalid_contract"),
        ("analyst2",[ids["current_stage"]],"not_found"),
    ]:
        ws = world["ws2"] if actor=="analyst2" else world["ws"]
        expect_error(db,code,REVIEW,world["ids"][actor],ws,Jsonb(template|{"evidence_claim_ids":keys}))
    review(db,world,a,"current_stage",[])
    assert q(db,"select dimensions->'current_stage'->>'state',reviewed_passes from company_screening_results where id=%s",
             world["co"]) == [("review",0)]
    q(db,"update qualification_reviews set created_at=created_at-interval '1 second'")
    for dim,c in ids.items():
        review(db,world,a,dim,[c])
    assert q(db,"select bucket,reviewed_passes from company_screening_results where id=%s",world["co"]) == [
        ("Mandate dimensions pass",6)]
