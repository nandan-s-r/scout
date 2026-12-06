from psycopg.types.json import Jsonb

from test_db import as_admin_role, as_user, claim, db, expect_error, q, submit, world
from test_evidence_intake import citation, save
from test_screening import setup_profile, review

EXPORT = "select research_export(%s,%s,%s)"


def test_paged_profiles_are_complete_and_cursor_is_content_and_actor_bound(db, world):
    ws, company, who = world["ws"], world["co"], world["ids"]
    inputs = dict(kind="profile", company_id=str(company))
    sql = """insert into claims(workspace_id,subject_type,subject_id,field_path,value,status,source_role,extractor_version,
      created_at,valid_from,event_date) select %s,'company',%s,'fixture.'||i,'{"kind":"text","text":"value"}',
      'excerpt_grounded','official_record','fixture','2026-07-01','2026-06-01','2026-05-01' from generate_series(1,401) i returning id"""
    ids = {str(row[0]) for row in q(db, sql, ws, company)}
    q(db, "set local role service_role")

    def page(cursor=None):
        return q(
            db,
            EXPORT,
            who["analyst"],
            ws,
            Jsonb(inputs | ({"cursor": cursor} if cursor else {})),
        )[0][0]

    first = page()
    second = page(first["next_cursor"])
    last = page(second["next_cursor"])
    pages = (first, second, last)
    assert [len(p["claims"]) for p in pages] == [200, 200, 1]
    assert [c["claim_id"] for p in pages for c in p["claims"]] == sorted(ids)
    assert (
        all(p["total_claims"] == 401 for p in pages)
        and not last["additional_claims_available"]
    )
    assert page(first["next_cursor"])["claims"] == second["claims"]
    for actor, wsid, cid, code in [
        (who["admin"], ws, company, "idempotency_conflict"),
        (who["outsider"], ws, company, "forbidden"),
        (who["analyst"], ws, world["co2"], "not_found"),
    ]:
        expect_error(
            db,
            code,
            EXPORT,
            actor,
            wsid,
            Jsonb(inputs | dict(company_id=str(cid), cursor=first["next_cursor"])),
        )
    # Concurrently changed status, newly inserted evidence, removed membership
    # and a deleted claim must not silently yield a mixed or shortened dossier.
    q(
        db,
        "update claims set status='disputed' where id=%s",
        first["claims"][0]["claim_id"],
    )
    expect_error(
        db,
        "idempotency_conflict",
        EXPORT,
        who["analyst"],
        ws,
        Jsonb(inputs | {"cursor": first["next_cursor"]}),
    )
    fresh = page()
    save(db, world, citation(company_id=str(company)))
    expect_error(
        db,
        "idempotency_conflict",
        EXPORT,
        who["analyst"],
        ws,
        Jsonb(inputs | {"cursor": fresh["next_cursor"]}),
    )
    fresh = page()
    as_admin_role(db)
    q(db, "delete from claims where id=%s", last["claims"][0]["claim_id"])
    expect_error(
        db,
        "idempotency_conflict",
        EXPORT,
        who["analyst"],
        ws,
        Jsonb(inputs | {"cursor": fresh["next_cursor"]}),
    )
    cursor = page()["next_cursor"]
    q(
        db,
        "update workspace_members set status='revoked' where workspace_id=%s and user_id=%s",
        ws,
        who["analyst"],
    )
    expect_error(
        db, "forbidden", EXPORT, who["analyst"], ws, Jsonb(inputs | {"cursor": cursor})
    )


def test_profile_and_screening_use_visible_jobs_citations_and_assessments(db, world):
    ws, who, company = world["ws"], world["ids"], world["co"]
    public_assessment, visible_job, candidates = setup_profile(
        db, world, "researched_profile"
    )
    for dim, cid in candidates.items():
        review(db, world, public_assessment, dim, [cid])
    q(
        db,
        "update qualification_assessments set created_at=created_at-interval '2 minutes' where id=%s",
        public_assessment,
    )
    hidden_job = submit(db, world, user="admin")["job_id"]
    q(
        db,
        "update research_jobs set visibility='private',state='partial' where id=%s",
        hidden_job,
    )
    hidden_assessment = q(
        db,
        """insert into qualification_assessments(workspace_id,company_id,mandate_version_id,
      research_as_of,assessed_at,rules_version,dimensions,job_id)
      select workspace_id,company_id,mandate_version_id,research_as_of,now(),'fixture','{}',%s
      from qualification_assessments where id=%s returning id::text""",
        hidden_job,
        public_assessment,
    )[0][0]
    private = save(
        db,
        world,
        citation(
            company_id=str(company),
            visibility="private",
            quote="Private journal phrase.",
        ),
    )
    assert private["claim_id"] is None
    hidden = save(db, world, citation(company_id=str(company)))["claim_id"]
    q(db, "update claims set job_id=%s where id=%s", hidden_job, hidden)
    private_snapshot = save(db, world, citation(company_id=str(company)))["claim_id"]
    q(
        db,
        "update source_snapshots set job_id=%s where id=(select snapshot_id from claim_support where claim_id=%s)",
        hidden_job,
        private_snapshot,
    )
    # A workspace claim that also cites private material must stay out of the public export.
    q(
        db,
        "insert into claim_support(workspace_id,claim_id,snapshot_id,quote,start_offset,end_offset) select workspace_id,%s,snapshot_id,quote,start_offset,end_offset from claim_support where claim_id=%s",
        private_snapshot,
        candidates["company_identity"],
    )

    def profile(actor):
        return q(
            db, EXPORT, actor, ws, Jsonb(dict(kind="profile", company_id=str(company)))
        )[0][0]

    result = profile(who["analyst"])
    assert (
        result["screening"]["assessment_id"] == public_assessment
        and result["screening"]["status"] == "Reviewed qualified"
    )
    assert not {hidden, private_snapshot} & {c["claim_id"] for c in result["claims"]}
    assert "Private journal phrase" not in str(result)
    owner = profile(who["admin"])
    assert owner["screening"]["assessment_id"] == hidden_assessment
    assert {hidden, private_snapshot} <= {c["claim_id"] for c in owner["claims"]}
    for actor, expected in [(who["analyst"], result), (who["admin"], owner)]:
        csv = q(
            db,
            EXPORT,
            actor,
            ws,
            Jsonb(dict(kind="companies", company_ids=[str(company)])),
        )[0][0]
        assert csv[0]["status"] == expected["screening"]["status"]
        as_user(db, actor)
        is_owner = actor == who["admin"]
        assert bool(q(db, "select id from claims where id=%s", hidden)) == is_owner
        assert (
            bool(q(db, "select id from claims where id=%s", private_snapshot))
            == is_owner
        )
        assert (
            bool(
                q(
                    db,
                    "select id from claim_support where claim_id=%s",
                    private_snapshot,
                )
            )
            == is_owner
        )
        assert (
            bool(q(db, "select id from source_snapshots where job_id=%s", hidden_job))
            == is_owner
        )
        assert (
            bool(
                q(
                    db,
                    "select id from qualification_assessments where id=%s",
                    hidden_assessment,
                )
            )
            == is_owner
        )
        assert q(
            db,
            "select has_column_privilege('authenticated','public.research_jobs','company_context','select')",
        ) == [(False,)]
        assert q(
            db,
            "select assessment_id::text,bucket from company_screening_results where id=%s",
            company,
        ) == [(expected["screening"]["assessment_id"], expected["screening"]["status"])]
        as_admin_role(db)
    # A peer-private newer assessment cannot block review of the displayed one.
    review(
        db,
        world,
        public_assessment,
        "company_identity",
        [candidates["company_identity"]],
    )
    for visibility in ("workspace", "private"):
        new_job = submit(db, world, user="admin")["job_id"]
        q(db, "update research_jobs set visibility=%s where id=%s", visibility, new_job)
        context = claim(db, world)["result"]["job"]["job"]["company_context"][
            "evidence"
        ]
        received = {e["claim_id"] for e in context}
        assert ({hidden, private_snapshot} <= received) == (visibility == "private")
        assert candidates["company_identity"] in received
        q(db, "update research_jobs set state='partial' where id=%s", new_job)
    # A visible job whose assessment actually cites private evidence is also excluded.
    q(db, "update research_jobs set visibility='workspace' where id=%s", hidden_job)
    q(
        db,
        "update research_jobs set visibility='private',owner_id=%s where id=%s",
        who["admin"],
        visible_job,
    )
    q(db, "update claims set job_id=%s where id=%s", visible_job, hidden)
    q(
        db,
        "update qualification_assessments set dimensions=%s where id=%s",
        Jsonb({"india_base": {"state": "pass", "evidence_claim_keys": [hidden]}}),
        hidden_assessment,
    )
    assert profile(who["analyst"])["latest_assessment"] is None
    # Given a new workspace-visible assessment, do not expose analyst rationale linked to private facts.
    q(
        db,
        "update qualification_assessments set dimensions='{}' where id=%s",
        hidden_assessment,
    )
    q(
        db,
        "insert into qualification_reviews(workspace_id,assessment_id,dimension,state,reason,author_id,evidence_claim_ids) values(%s,%s,'india_base','pass','private source rationale',%s,%s::uuid[])",
        ws,
        hidden_assessment,
        who["admin"],
        [hidden],
    )
    assert "private source rationale" not in str(profile(who["analyst"]))

    as_user(db, who["analyst"])
    assert not q(
        db,
        "select reason from current_qualification_reviews where assessment_id=%s",
        hidden_assessment,
    )


def test_changed_retention_and_snapshot_provenance_invalidate_the_export(db, world):
    ws, actor, company = world["ws"], world["ids"]["analyst"], str(world["co"])
    shared = save(db, world, citation(company_id=company))["claim_id"]
    q(
        db,
        "update sources set config=%s where workspace_id=%s and id='analyst_citation'",
        Jsonb({"permitted_retention": "body_allowed"}),
        ws,
    )
    q(
        db,
        """insert into claims(workspace_id,subject_type,subject_id,field_path,value,status,source_role,extractor_version)
       select %s,'company',%s,'fixture',jsonb_build_object('kind','text','text',i::text),'candidate','unknown','test'
       from generate_series(1,200)i""",
        ws,
        company,
    )
    body = dict(kind="profile", company_id=company)

    def first():
        return q(db, EXPORT, actor, ws, Jsonb(body))[0][0]["next_cursor"]

    c = first()
    q(
        db,
        "update sources set last_attempt_at=now() where workspace_id=%s and id='analyst_citation'",
        ws,
    )
    assert (
        q(db, EXPORT, actor, ws, Jsonb(body | {"cursor": c}))[0][0]["total_claims"]
        == 201
    )
    q(
        db,
        "update sources set config=jsonb_build_object('permitted_retention','metadata_only') where workspace_id=%s and id='analyst_citation'",
        ws,
    )
    expect_error(
        db, "idempotency_conflict", EXPORT, actor, ws, Jsonb(body | {"cursor": c})
    )
    c = first()
    q(
        db,
        "update source_snapshots set published_at='2026-01-05' where id=(select snapshot_id from claim_support where claim_id=%s)",
        shared,
    )
    expect_error(
        db, "idempotency_conflict", EXPORT, actor, ws, Jsonb(body | {"cursor": c})
    )
