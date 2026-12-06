from uuid import uuid4

from psycopg.types.json import Jsonb
from test_db import (
    as_admin_role,
    as_user,
    claim,
    commit_body,
    db,
    expect_error,
    q,
    submit,
    world,
)
from test_evidence_intake import citation, save
from test_quota import reservation, reserve

CALL = "select review_company_identity(%s,%s,%s)"


def records(db, world):
    def create(name, quote):
        return save(
            db,
            world,
            citation(
                op="create_company_from_source", field="name", value=name, quote=quote
            ),
        )

    alias = create("Old Optics", "Old Optics is a company.")
    canonical = create("New Optics", "New Optics was formerly known as Old Optics.")
    return (
        alias,
        canonical,
        dict(
            op="link_company_identity",
            basis="documented_alias",
            reason="First-party notice explicitly names both identities.",
            alias_id=alias["company_id"],
            canonical_id=canonical["company_id"],
            link_id=str(uuid4()),
            alias_claim_id=alias["claim_id"],
            canonical_claim_id=canonical["claim_id"],
        ),
    )


def test_alias_proof_undo_and_decision_visibility(db, world):
    ws, who = world["ws"], world["ids"]
    q(db, "set local role service_role")
    alias, canon, payload = records(db, world)
    q(
        db,
        "select decision_mutate(%s,%s,%s)",
        who["analyst"],
        ws,
        Jsonb(
            dict(
                op="decision_create",
                decision_id=str(uuid4()),
                company_id=alias["company_id"],
                label="watch",
                rationale="Private diligence rationale.",
                research_as_of="2026-11-30",
                evidence_claim_ids=[alias["claim_id"]],
            )
        ),
    )
    expect_error(db, "forbidden", CALL, who["viewer"], ws, Jsonb(payload))
    expect_error(
        db,
        "invalid_contract",
        CALL,
        who["analyst"],
        ws,
        Jsonb(payload | {"basis": "shared_homepage"}),
    )
    expect_error(
        db,
        "invalid_contract",
        CALL,
        who["analyst"],
        ws,
        Jsonb(payload | {"alias_claim_id": canon["claim_id"]}),
    )
    assert q(db, CALL, who["analyst"], ws, Jsonb(payload)) == q(
        db, CALL, who["analyst"], ws, Jsonb(payload)
    )
    expect_error(
        db,
        "idempotency_conflict",
        CALL,
        who["analyst"],
        ws,
        Jsonb(
            payload
            | {
                "alias_id": canon["company_id"],
                "canonical_id": alias["company_id"],
                "link_id": str(uuid4()),
            }
        ),
    )
    read = "select rationale from related_company_decisions where profile_id=%s"
    as_admin_role(db)
    as_user(db, who["admin"])
    assert q(db, read, canon["company_id"]) == []
    as_admin_role(db)
    as_user(db, who["analyst"])
    assert q(db, read, canon["company_id"]) == [("Private diligence rationale.",)]
    as_admin_role(db)
    q(db, "set local role service_role")
    q(
        db,
        CALL,
        who["analyst"],
        ws,
        Jsonb(
            dict(
                op="undo_identity_link",
                link_id=payload["link_id"],
                reason="Distinct legal entities confirmed.",
            )
        ),
    )
    assert q(db, read, canon["company_id"]) == []
    assert q(db, read, alias["company_id"]) == [("Private diligence rationale.",)]
    assert q(
        db, "select count(*) from company_identity_links where removed_at is not null"
    ) == [(1,)]


def test_repeated_research_and_discovery_share_linked_cycles(db, world):
    ws, who = world["ws"], world["ids"]
    q(db, "set local role service_role")
    alias, canon, payload = records(db, world)

    def lease():
        leased = claim(db, world)["result"]["job"]
        return leased["job"], {
            "job_id": leased["job"]["job_id"],
            "lease_id": leased["lease_id"],
            "fence": leased["fence"],
        }

    def finish(f):
        q(
            db,
            "select worker_complete(%s,%s,%s,%s,'partial','test',%s)",
            world["worker"],
            f["job_id"],
            f["lease_id"],
            f["fence"],
            ["review"],
        )

    for origin, amount in ((alias["company_id"], 2), (canon["company_id"], 3)):
        submit(db, world, company_id=origin)
        _, f = lease()
        assert (
            reserve(db, world, reservation(f, provider="http", page_fetch=amount))
            == "granted"
        )
        finish(f)
    q(db, CALL, who["analyst"], ws, Jsonb(payload))
    submit(db, world, company_id=alias["company_id"])
    job, f = lease()
    assert job["company_id"] == canon["company_id"]
    assert {alias["claim_id"], canon["claim_id"]} <= {
        r["claim_id"] for r in job["company_context"]["evidence"]
    }
    assert (
        reserve(db, world, reservation(f, provider="http", page_fetch=2)) == "run_limit"
    )
    assert (
        reserve(db, world, reservation(f, provider="http", page_fetch=1)) == "granted"
    )
    finish(f)
    r = submit(db, world, request_type="live_discovery", company_id=None)
    job, f = lease()
    batch = commit_body(f["job_id"], f["lease_id"], f["fence"], canon["company_id"])
    c = batch["candidate_claims"][0]
    batch["qualification_assessments"] = []
    batch["candidate_claims"] = [
        c
        | dict(
            claim_key=str(i),
            subject_ref=record["company_id"],
            field_path="name",
            value={"kind": "text", "text": name},
        )
        for i, (record, name) in enumerate(
            [(alias, "Old Optics"), (canon, "New Optics")]
        )
    ]
    q(db, "select worker_commit_batch(%s,%s)", world["worker"], Jsonb(batch))
    finish(f)
    assert q(
        db,
        "select company_id::text from research_jobs where parent_job_id=%s",
        r["job_id"],
    ) == [(canon["company_id"],)]
    job, f = lease()
    assert (
        reserve(db, world, reservation(f, provider="http", page_fetch=1)) == "run_limit"
    )
    finish(f)
    q(
        db,
        CALL,
        who["analyst"],
        ws,
        Jsonb(
            dict(
                op="undo_identity_link",
                link_id=payload["link_id"],
                reason="Correcting identity attribution.",
            )
        ),
    )
    assert q(
        db,
        "select pages_used from research_cycles where company_id=%s",
        alias["company_id"],
    ) == [(3,)]
    assert q(
        db,
        "select pages_used from research_cycles where company_id=%s",
        canon["company_id"],
    ) == [(3,)]


def test_common_name_requires_distinctive_identity_sources(db, world):
    q(db, "set local role service_role")
    ws, who = world["ws"], world["ids"]["analyst"]

    def create(quote):
        return save(
            db,
            world,
            citation(
                op="create_company_from_source",
                field="name",
                value="North Optics",
                quote=quote,
            ),
        )

    def link(a, b, basis):
        return dict(
            op="link_company_identity",
            basis=basis,
            reason="Corporate sources compared.",
            alias_id=a["company_id"],
            canonical_id=b["company_id"],
            link_id=str(uuid4()),
            alias_claim_id=a["claim_id"],
            canonical_claim_id=b["claim_id"],
        )

    named = create("North Optics develops optical fibers.")
    other = create("North Optics was previously known as North Optics.")
    expect_error(
        db,
        "invalid_contract",
        CALL,
        who,
        ws,
        Jsonb(link(named, other, "documented_alias")),
    )
    a = create("North Optics operates https://photonic.example/about.")
    b = create("North Optics operates https://photonic.example/another.")
    expect_error(
        db, "invalid_contract", CALL, who, ws, Jsonb(link(a, b, "shared_homepage"))
    )
    a = create("The corporate homepage of North Optics is https://photonic.example.")
    b = create(
        "North Optics operates https://photonic.example/ as its corporate homepage."
    )
    assert q(db, CALL, who, ws, Jsonb(link(a, b, "shared_homepage")))


def test_linked_qualification_support_invalidates_on_undo_or_dispute(db, world):
    from test_screening import setup_profile, review

    ws, who = world["ws"], world["ids"]["analyst"]
    alias, canonical, link_input = records(db, world)
    assessment, job, ids = setup_profile(
        db, world | {"co": canonical["company_id"]}, "researched_profile"
    )
    india = save(
        db,
        world,
        citation(
            company_id=alias["company_id"],
            field="headquarters.country",
            value="IN",
            quote="Our headquarters are in India.",
        ),
    )
    q(
        db,
        "update qualification_assessments set dimensions=jsonb_set(dimensions,'{india_base,evidence_claim_keys}',%s) where id=%s",
        Jsonb([india["claim_id"]]),
        assessment,
    )
    state = "select dimensions->'india_base'->>'state' from company_screening_results where id=%s"
    assert q(db, state, canonical["company_id"]) == [("review",)]
    q(db, CALL, who, ws, Jsonb(link_input))
    for dimension, cid in (ids | {"india_base": india["claim_id"]}).items():
        review(db, world, assessment, dimension, [cid])
    result = "select bucket,reviewed_passes from company_screening_results where id=%s"
    assert q(db, result, canonical["company_id"]) == [("Reviewed qualified", 6)]
    q(db, "update claims set status='disputed' where id=%s", alias["claim_id"])
    assert q(db, result, canonical["company_id"]) == [("Possible fit", 5)]
    q(db, "update claims set status='analyst_confirmed' where id=%s", alias["claim_id"])
    assert q(db, result, canonical["company_id"]) == [("Possible fit", 5)]
    q(db, "update qualification_reviews set created_at=created_at-interval '1 second'")
    review(db, world, assessment, "india_base", [india["claim_id"]])
    assert q(db, result, canonical["company_id"]) == [("Reviewed qualified", 6)]
    q(
        db,
        CALL,
        who,
        ws,
        Jsonb(
            dict(
                op="undo_identity_link",
                link_id=link_input["link_id"],
                reason="Correcting an alias record.",
            )
        ),
    )
    assert q(db, result, canonical["company_id"]) == [("Possible fit", 5)]
    q(db, CALL, who, ws, Jsonb(link_input | {"link_id": str(uuid4())}))
    assert q(db, result, canonical["company_id"]) == [("Possible fit", 5)]
