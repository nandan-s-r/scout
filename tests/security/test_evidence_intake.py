from datetime import datetime, timezone
from uuid import uuid4

from psycopg.types.json import Jsonb
from test_db import as_user, as_admin_role, claim, db, expect_error, q, submit, world

CALL = "select record_analyst_evidence(%s,%s,%s)"


def citation(**changes):
    data = dict(
        op="record_company_evidence",
        field="product.description",
        value="Optical interconnects",
        submission_key=str(uuid4()),
        source_url="https://optics.example/technology",
        quote="Our laboratory builds optical interconnects.",
        source_role="first_party",
        observed_at=datetime.now(timezone.utc).isoformat(),
        visibility="team",
        reason="Direct description from the company.",
    )
    return data | changes


def save(db, world, payload):
    return q(db, CALL, world["ids"]["analyst"], world["ws"], Jsonb(payload))[0][0]


def test_manual_quote_provenance_scope_and_retries(db, world):
    actor, ws, co = world["ids"], world["ws"], str(world["co"])
    q(db, "set local role service_role")
    private = citation(company_id=co, visibility="private")
    first = save(db, world, private)
    assert first["claim_id"] is None and save(db, world, private) == first
    assert q(db, "select count(*) from source_snapshots") == [(0,)]
    public = citation(company_id=co)
    shared = save(db, world, public)
    assert save(db, world, public) == shared
    expect_error(
        db,
        "idempotency_conflict",
        CALL,
        actor["analyst"],
        ws,
        Jsonb(public | {"reason": "Different evidence interpretation."}),
    )
    assert q(
        db,
        """select s.fetch_status,s.excerpt,c.grounding_checked_by,c.status,cs.quote,cs.start_offset,cs.end_offset
                     from claim_support cs join claims c on c.id=cs.claim_id join source_snapshots s on s.id=cs.snapshot_id
                     where c.id=%s""",
        shared["claim_id"],
    ) == [
        (
            "manual_observation",
            public["quote"],
            "analyst",
            "analyst_confirmed",
            public["quote"],
            0,
            len(public["quote"]),
        )
    ]
    expect_error(
        db, "forbidden", CALL, actor["viewer"], ws, Jsonb(citation(company_id=co))
    )
    expect_error(
        db,
        "not_found",
        CALL,
        actor["analyst"],
        ws,
        Jsonb(citation(company_id=str(world["co2"]))),
    )
    assert not q(
        db,
        "select has_function_privilege('authenticated','record_analyst_evidence(uuid,uuid,jsonb)','execute')",
    )[0][0]
    as_admin_role(db)
    as_user(db, actor["admin"])
    assert q(db, "select count(*) from analyst_evidence_entries") == [(0,)]
    assert q(db, "select count(*) from claims") == [(1,)]
    as_admin_role(db)
    as_user(db, actor["analyst"])
    assert q(db, "select count(*) from analyst_evidence_entries") == [(2,)]


def test_identity_creation_and_company_research_inputs(db, world):
    q(db, "set local role service_role")
    actor, ws = world["ids"], world["ws"]
    name = citation(
        op="create_company_from_source",
        field="name",
        value="Orbit",
        quote="We operate as Orbit.",
    )
    c1 = save(db, world, name)["company_id"]
    c2 = save(db, world, name | {"submission_key": str(uuid4())})["company_id"]
    assert c1 != c2

    def fact(field, value, **extra):
        return save(
            db, world, citation(company_id=c1, field=field, value=value, **extra)
        )

    website = fact("website", "https://orbit.example")
    wrong = citation(company_id=c2, field="website", value="https://orbit.example")
    expect_error(db, "idempotency_conflict", CALL, actor["analyst"], ws, Jsonb(wrong))
    registration = fact(
        "legal.incorporation_date",
        "2022-05-02",
        legal_name="Orbit Limited",
        source_role="official_record",
    )
    legal = q(
        db, "select subject_id from claims where id=%s", registration["claim_id"]
    )[0][0]
    fact("headquarters.country", "IN")
    today = datetime.now(timezone.utc).date().isoformat()
    fact("stage.assessed_current", "seed", effective_on=today)
    expect_error(
        db,
        "invalid_contract",
        CALL,
        actor["analyst"],
        ws,
        Jsonb(citation(company_id=c1, field="stage.assessed_current", value="seed")),
    )
    expect_error(
        db,
        "not_found",
        CALL,
        actor["analyst"],
        ws,
        Jsonb(
            citation(
                company_id=c2,
                field="legal.incorporation_date",
                source_role="official_record",
                legal_entity_id=str(legal),
                value="2021-01-01",
            )
        ),
    )
    submit(db, world, company_id=c1)
    context = claim(db, world)["result"]["job"]["job"]["company_context"]
    assert context["primary_domain"] == "orbit.example"
    by_field = {r["field_path"]: r for r in context["evidence"]}
    assert by_field["legal.incorporation_date"]["subject_type"] == "legal_entity"
    assert by_field["legal.incorporation_date"]["value"] == {
        "kind": "date",
        "date": "2022-05-02",
        "precision": "day",
    }
    assert by_field["stage.assessed_current"]["valid_from"] == today
    q(
        db,
        "update claims set status='rejected' where id=any(%s::uuid[])",
        [website["claim_id"], registration["claim_id"]],
    )
    assert q(db, "select primary_domain from companies where id=%s", c1) == [(None,)]
    assert q(
        db, "select incorporation_date from legal_entities where id=%s", legal
    ) == [(None,)]
