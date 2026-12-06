import uuid
import pytest
from psycopg.types.json import Jsonb
from test_db import as_user, db, expect_error, q, world

SQL = "select record_funding_report(%s,%s,%s)"


def report(world, **fields):
    return (
        dict(
            op="record_funding_report",
            company_id=str(world["co"]),
            submission_key=str(uuid.uuid4()),
            source_url="https://fund.example/report",
            source_role="independent",
            observed_at="2026-01-20T10:00:00Z",
            quote="On 2026-01-17, Lumen closed INR 1.25 crore of seed equity from Photon Fund.",
            reported_amount="INR 1.25 crore",
            party="Photon Fund",
            round_label="seed",
            event_on="2026-01-17",
            amount_scope="individual_closing",
            instrument="equity",
        )
        | fields
    )


def test_grouping_and_reviews(db, world):
    w = world
    user = w["ids"]["analyst"]
    payload = report(w)

    def record(p):
        return q(db, SQL, user, w["ws"], Jsonb(p))[0][0]["event_id"]

    event = record(payload)
    assert record(payload) == event
    expect_error(
        db, "idempotency_conflict", SQL, user, w["ws"], Jsonb(payload | {"source_role": "first_party"})
    )
    assert record(report(w)) != event
    assert (
        record(
            report(
                w,
                event_id=event,
                quote=payload["quote"].replace("1.25", "1.5"),
                reported_amount="INR 1.5 crore",
            )
        )
        == event
    )

    def state():
        return q(db, "select amounts,verification from company_funding_timeline where id=%s", event)[0]

    amounts, status = state()
    assert status == "conflicting" and {a["amount"] for a in amounts} == {"12500000", "15000000"}
    cid = q(db, "select id from claims where subject_id=%s and value->>'amount'='15000000'", event)[0][0]
    q(
        db,
        "select analyst_mutate(%s,%s,%s)",
        user,
        w["ws"],
        Jsonb(dict(op="review_claim", claim_id=str(cid), status="disputed", reason="Conflicting report.")),
    )
    assert state()[1] == "disputed" and len(state()[0]) == 1
    expect_error(db, "forbidden", SQL, w["ids"]["viewer"], w["ws"], Jsonb(report(w)))
    expect_error(
        db,
        "not_found",
        SQL,
        w["ids"]["analyst2"],
        w["ws2"],
        Jsonb(report(w, company_id=str(w["co2"]), event_id=event)),
    )
    as_user(db, w["ids"]["outsider"])
    assert q(db, "select * from company_funding_timeline where id=%s", event) == []


@pytest.mark.parametrize(
    ("phrase", "quote", "expected"),
    [
        ("INR 25 lakh", "closed INR 25 lakh, as debt", "2500000"),
        ("₹1,23,456.789", "awarded ₹1,23,456.789", "123456.789"),
        ("USD 9007199254740993.01", "equity of USD 9007199254740993.01", "9007199254740993.01"),
        ("INR 1 Crore", "INR 1 Crore grant", "10000000"),
        ("USD 2 million", "USD 2 million, disbursed", "2000000"),
    ],
)
def test_exact_money(db, phrase, quote, expected):
    assert q(db, "select _reported_money(%s,%s,'debt')->>'amount'", phrase, quote)[0][0] == expected


@pytest.mark.parametrize(
    ("phrase", "quote"),
    [
        ("INR 1", "INR 10 crore"),
        ("INR 10", "INR 10 crore"),
        ("INR 1,2,3", "INR 1,2,3 equity"),
        ("USD 3 crore", "USD 3 crore"),
        ("USD 5.3", "USD 5.34"),
    ],
)
def test_invalid_money(db, phrase, quote):
    expect_error(db, "invalid_contract", "select _reported_money(%s,%s,'debt')", phrase, quote)


def test_undisclosed_debt_preserves_source_and_rejects_uncited_date(db, world):
    w = world
    source = report(
        w,
        quote="On 17 January 2026, Photon Fund extended a loan of undisclosed size.",
        instrument="debt",
        amount_scope="unspecified",
    )
    source.pop("reported_amount")
    source.pop("round_label")
    user = w["ids"]["analyst"]
    event = q(db, SQL, user, w["ws"], Jsonb(source))[0][0]["event_id"]
    assert q(
        db,
        "select amounts,instruments,event_on::text,verification from company_funding_timeline where id=%s",
        event,
    )[0] == (None, ["debt"], "2026-01-17", "reported")
    assert q(
        db,
        "select distinct s.fetch_status,q.quote from claims c join claim_support q on q.claim_id=c.id join source_snapshots s on s.id=q.snapshot_id where c.subject_id=%s",
        event,
    ) == [("manual_observation", source["quote"])]
    expect_error(
        db,
        "invalid_contract",
        SQL,
        user,
        w["ws"],
        Jsonb(source | {"submission_key": str(uuid.uuid4()), "event_on": "2026-01-18"}),
    )
    expect_error(
        db,
        "invalid_contract",
        SQL,
        user,
        w["ws"],
        Jsonb(source | {"submission_key": str(uuid.uuid4()), "instrument": "equity"}),
    )
