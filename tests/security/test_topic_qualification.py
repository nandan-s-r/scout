from uuid import uuid4

from psycopg.types.json import Jsonb
from test_db import as_admin_role, as_user, claim, db, expect_error, q, world
from test_evidence_intake import citation, save
from test_screening import REVIEW, review, setup_profile

SUBMIT = "select submit_research(%s,%s,%s)"


def test_promotion_keeps_origin_filters_budget_and_visibility(db, world):
    ws, actor = world["ws"], world["ids"]["analyst"]
    assessment, job, _ = setup_profile(db, world, "quick_screen")
    # The real quick screen can be a child of discovery. Its mandate comes from
    # its own request, never another company's work or the most recent search.
    q(
        db,
        """update research_requests set query='Find optical hardware', sector='Optics',subtheme='Interconnects',
        stages=array['pre-Series A'] where id=(select request_id from research_jobs where id=%s)""",
        job,
    )
    q(db, "update research_jobs set visibility='private' where id=%s", job)
    cycle = q(db, "select research_cycle_id from research_jobs where id=%s", job)[0][0]
    q(db, "update research_cycles set pages_used=3 where id=%s", cycle)
    q(db, "set local role service_role")
    promotion = dict(
        schema_version="1.0",
        request_type="company_research",
        depth="researched_profile",
        company_id=str(world["co"]),
        continuation_assessment_id=assessment,
        idempotency_key=str(uuid4()),
    )
    expect_error(db, "not_found", SUBMIT, world["ids"]["admin"], ws, Jsonb(promotion))
    expect_error(
        db,
        "not_found",
        SUBMIT,
        actor,
        ws,
        Jsonb(promotion | {"continuation_assessment_id": str(uuid4())}),
    )
    new = q(db, SUBMIT, actor, ws, Jsonb(promotion))[0][0]
    assert q(db, SUBMIT, actor, ws, Jsonb(promotion))[0][0]["job_id"] == new["job_id"]
    expect_error(
        db,
        "idempotency_conflict",
        SUBMIT,
        actor,
        ws,
        Jsonb(promotion | {"sector": "AI"}),
    )
    assert q(
        db,
        "select query,sector,subtheme,stages,submitted_input from research_requests where id=%s",
        new["request_id"],
    ) == [
        (
            "Find optical hardware",
            "Optics",
            "Interconnects",
            ["pre-Series A"],
            promotion,
        )
    ]
    assert q(
        db,
        "select research_cycle_id,visibility from research_jobs where id=%s",
        new["job_id"],
    ) == [(cycle, "private")]
    leased = claim(db, world)["result"]["job"]["job"]
    assert (
        leased["stages"] == ["pre-Series A"] and leased["subtheme"] == "Interconnects"
    )
    assert q(db, "select pages_used from research_cycles where id=%s", cycle) == [(3,)]
    as_user(db, world["ids"]["admin"])
    assert not q(db, "select id from research_requests where id=%s", new["request_id"])
    as_admin_role(db)
    q(db, "update research_jobs set state='partial' where id=%s", new["job_id"])
    override = promotion | {
        "sector": "Robotics",
        "stages": ["seed"],
        "idempotency_key": str(uuid4()),
    }
    new = q(db, SUBMIT, actor, ws, Jsonb(override))[0][0]
    assert q(
        db,
        "select query,sector,subtheme,stages from research_requests where id=%s",
        new["request_id"],
    ) == [("Robotics", "Robotics", None, ["seed"])]
    q(db, "update research_jobs set state='partial' where id=%s", new["job_id"])
    standalone = {
        k: v for k, v in promotion.items() if k != "continuation_assessment_id"
    } | {"query": "New exploratory topic", "idempotency_key": str(uuid4())}
    new = q(db, SUBMIT, actor, ws, Jsonb(standalone))[0][0]
    assert q(
        db,
        "select query,sector,subtheme,stages from research_requests where id=%s",
        new["request_id"],
    ) == [("New exploratory topic", None, None, [])]


def test_topic_approvals_require_current_scope_preserve_history(db, world):
    ws, actor, company = world["ws"], world["ids"]["analyst"], str(world["co"])
    a, job, ids = setup_profile(db, world, "researched_profile")
    q(
        db,
        "update research_requests set sector='Electronics',subtheme='AI for chips' where id=(select request_id from research_jobs where id=%s)",
        job,
    )

    def topical(value, sector=None):
        fields = {"topic_sector": sector} if sector else {}
        return save(
            db,
            world,
            citation(
                company_id=company,
                field="subtheme.relevance",
                value=value,
                quote="Our company designs neural accelerator firmware.",
                **fields,
            ),
        )["claim_id"]

    q(db, "set local role service_role")
    old = topical("Chips for AI", "Electronics")
    other = topical("AI for chips", "Water")
    generic = topical("AI for chips")
    standalone = save(
        db, world, citation(company_id=company, field="product.description")
    )["claim_id"]
    current = topical(" AI   for chips ", " ELECTRONICS ")
    # Simulate an older worker and its old analyst approval, keeping their
    # actual immutable rows available as history for inspection.
    q(
        db,
        "update qualification_assessments set dimensions=jsonb_set(dimensions,'{subtheme_relevance,evidence_claim_keys}',%s) where id=%s",
        Jsonb([old]),
        a,
    )
    state = "select dimensions->'subtheme_relevance'->>'state' from company_screening_results where id=%s"
    assert q(db, state, company) == [("review",)]
    template = dict(
        op="review_qualification",
        assessment_id=a,
        dimension="subtheme_relevance",
        state="pass",
        reason="Prior decision from another topic.",
        evidence_claim_ids=[old],
    )
    q(db, "select _review_identity_qualification(%s,%s,%s)", actor, ws, Jsonb(template))
    assert q(db, state, company) == [("review",)]
    assert q(
        db, "select state,reason from qualification_reviews where assessment_id=%s", a
    ) == [("pass", template["reason"])]
    for claim_id in (old, other, generic, standalone):
        expect_error(
            db,
            "invalid_contract",
            REVIEW,
            actor,
            ws,
            Jsonb(template | {"evidence_claim_ids": [claim_id]}),
        )
    expect_error(
        db,
        "invalid_contract",
        REVIEW,
        actor,
        ws,
        Jsonb(template | {"state": "fail", "evidence_claim_ids": [other]}),
    )
    q(
        db,
        "update qualification_reviews set created_at=created_at-interval '1 second' where assessment_id=%s",
        a,
    )
    review(db, world, a, "subtheme_relevance", [current])
    assert q(db, state, company) == [("pass",)]
    promotion = dict(
        schema_version="1.0",
        request_type="company_research",
        depth="researched_profile",
        company_id=company,
        continuation_assessment_id=a,
        idempotency_key=str(uuid4()),
    )
    q(db, SUBMIT, actor, ws, Jsonb(promotion))
    leased = claim(db, world)["result"]["job"]["job"]
    assert (
        next(
            c for c in leased["company_context"]["evidence"] if c["claim_id"] == current
        )["topic_sector"]
        == "ELECTRONICS"
    )


def test_distinct_narrative_queries_keep_separate_sector_scoped_approvals(db, world):
    ws, actor, company = world["ws"], world["ids"]["analyst"], str(world["co"])
    first, prior_job, prior_ids = setup_profile(db, world, "researched_profile")
    first_query, next_query = (
        "Find radiation tolerant memory",
        "Find cryogenic controller startups",
    )
    sector = "Electronics"
    q(
        db,
        "update research_requests set query=%s,sector=%s,subtheme=null where id=(select request_id from research_jobs where id=%s)",
        first_query,
        sector,
        prior_job,
    )

    def cite(value, scope=None):
        return save(
            db,
            world,
            citation(
                company_id=company,
                field="subtheme.relevance",
                value=value,
                quote="We design memory controllers for aerospace systems.",
                **({"topic_sector": scope} if scope else {}),
            ),
        )["claim_id"]

    first_claim, next_claim, broad = (
        cite(first_query, sector),
        cite(next_query, sector),
        cite(sector),
    )
    unscoped = cite(first_query)
    candidates = "select id::text from assessment_topic_evidence where assessment_id=%s and supports_positive"

    def positive(a):
        return {r[0] for r in q(db, candidates, a)}

    assert positive(first) == {first_claim}
    # v1/v2 used the sector to choose descriptions for this kind of request.
    # A fresh review can still use the matching topic citation on the old run.
    old_description = prior_ids["subtheme_relevance"]
    assert old_description not in positive(first)
    review(db, world, first, "subtheme_relevance", [first_claim])
    q(
        db,
        "update qualification_assessments set created_at=created_at-interval '1 second' where id=%s",
        first,
    )
    next_assessment, next_job, next_ids = setup_profile(db, world, "researched_profile")
    q(
        db,
        "update research_requests set query=%s,sector=%s,subtheme=null where id=(select request_id from research_jobs where id=%s)",
        next_query,
        sector,
        next_job,
    )
    q(
        db,
        "update qualification_assessments set rules_version='company-screen-v3' where id=%s",
        next_assessment,
    )
    assert positive(next_assessment) == {next_claim, next_ids["subtheme_relevance"]}
    for cid in (first_claim, broad, unscoped):
        request = dict(
            op="review_qualification",
            assessment_id=next_assessment,
            dimension="subtheme_relevance",
            state="pass",
            reason="Testing scope of a prior analyst confirmation",
            evidence_claim_ids=[cid],
        )
        expect_error(db, "invalid_contract", REVIEW, actor, ws, Jsonb(request))
    review(db, world, next_assessment, "subtheme_relevance", [next_claim])
    assert q(
        db,
        "select reason,evidence_claim_ids::text[] from qualification_reviews where assessment_id=%s",
        first,
    )[0][1] == [first_claim]
    assert q(
        db,
        "select requested_topic,topic_sector from assessment_research_topics where assessment_id=%s",
        next_assessment,
    ) == [(next_query, sector)]
    name = q(db, "select display_name from companies where id=%s", company)[0][0]
    generic = dict(
        schema_version="1.0",
        request_type="company_research",
        depth="researched_profile",
        company_id=company,
        query="Research " + name,
        idempotency_key=str(uuid4()),
    )
    created = q(db, SUBMIT, actor, ws, Jsonb(generic))[0][0]
    payload = claim(db, world)["result"]["job"]["job"]
    assert "query" not in payload and "sector" not in payload
    assert q(
        db,
        "select topic_unspecified,query from research_requests where id=%s",
        created["request_id"],
    ) == [(True, generic["query"])]

    # Continue the generic assessment after a rename: its job label must stay
    # historical without becoming a newly invented topic equal to the old name.
    generic_assessment = q(
        db,
        """insert into qualification_assessments(workspace_id,company_id,mandate_version_id,
      research_as_of,assessed_at,rules_version,dimensions,job_id)
      select workspace_id,company_id,mandate_version_id,research_as_of,assessed_at,rules_version,dimensions,%s
      from qualification_assessments where id=%s returning id""",
        created["job_id"],
        next_assessment,
    )[0][0]
    q(db, "update research_jobs set state='partial' where id=%s", created["job_id"])
    q(db, "update companies set display_name='Renamed fixture' where id=%s", company)
    inherited = {k: v for k, v in generic.items() if k != "query"} | dict(
        continuation_assessment_id=str(generic_assessment), idempotency_key=str(uuid4())
    )
    promoted = q(db, SUBMIT, actor, ws, Jsonb(inherited))[0][0]
    assert q(
        db,
        "select topic_unspecified,query from research_requests where id=%s",
        promoted["request_id"],
    ) == [(True, generic["query"])]
