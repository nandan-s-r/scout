from datetime import UTC, date, datetime
from decimal import Decimal

import pytest
from scout_worker.qualification.money import normalise_inr
from scout_worker.qualification.rules import Assessment, Fact

cutoff = date(2026, 2, 28)
assessment = Assessment(cutoff, datetime(2026, 3, 1, tzinfo=UTC))


def check(result, state, ids=("source",)):
    assert (result.state, result.evidence_ids, result.assessed_at) == (state, ids, assessment.assessed_at)
    assert result.reason


@pytest.mark.parametrize(
    "value,state",
    [
        ("2016-02-29", "pass"),
        ("2016-02-28", "pass"),
        ("2016-02-27", "fail"),
        ("2026-02-28", "pass"),
        ("2026-03-01", "fail"),
        ("2016", "review"),
        ("2016-02-30", "review"),
    ],
)
def test_age(value, state):
    check(assessment.age([Fact("source", "legal_incorporation_date", value, "entity")]), state)


def test_march_after_leap_anniversary():
    later = Assessment(date(2026, 3, 1), assessment.assessed_at)
    check(later.age([Fact("source", "legal_incorporation_date", "2016-02-29", "entity")]), "fail")


def test_legal_source_and_entity_required():
    check(assessment.age([Fact("source", "founded", "2020")]), "unknown")
    check(assessment.age([Fact("source", "legal_incorporation_date", "2020-01-01")]), "review")
    check(
        assessment.age([Fact(e, "legal_incorporation_date", "2020-01-01", e) for e in "ab"]),
        "review",
        ("a", "b"),
    )


@pytest.mark.parametrize(
    "kind,value,state",
    [
        ("founder_snippet", "Indian founder", "unknown"),
        ("founder_name", "Example", "unknown"),
        ("incorporation_country", "IN", "unknown"),
        ("operations_country", "IN", "unknown"),
        ("operating_base_country", "IN", "pass"),
        ("hq_country", "US", "fail"),
    ],
)
def test_geography(kind, value, state):
    check(assessment.india_base([Fact("source", kind, value)]), state)


@pytest.mark.parametrize("kind", ["operations_country", "hq_country", "operating_base_country"])
def test_foreign_parent(kind):
    check(
        assessment.india_base([Fact("a", kind, "IN"), Fact("b", "parent_country", "US")]),
        "review",
        ("a", "b"),
    )


def test_conflicting_bases():
    check(
        assessment.india_base([Fact("a", "hq_country", "IN"), Fact("b", "hq_country", "US")]),
        "review",
        ("a", "b"),
    )


@pytest.mark.parametrize(
    "kind,value,day,state",
    [
        ("round_label", "seed", cutoff, "unknown"),
        ("assessed_current_stage", "unknown", cutoff, "unknown"),
        ("assessed_current_stage", "seed", None, "unknown"),
        ("assessed_current_stage", "seed", cutoff, "pass"),
        ("assessed_current_stage", "Series B", cutoff, "fail"),
    ],
)
def test_current_stage(kind, value, day, state):
    check(assessment.stage([Fact("source", kind, value, as_of=day)], {"seed"}), state)


def test_conflicting_stage():
    facts = [Fact(s, "assessed_current_stage", s, as_of=cutoff) for s in ["seed", "pre-seed"]]
    check(assessment.stage(facts, {"seed"}), "review", ("seed", "pre-seed"))


@pytest.mark.parametrize(
    "value,scale,expected",
    [
        ("1.25", "crore", "12500000"),
        ("0.001", "lakh", "100"),
        ("1,23,456.70", "rupee", "123456.70"),
        ("123456789012345678901234567890.01", "lakh", "12345678901234567890123456789001000"),
    ],
)
def test_money(value, scale, expected):
    result = normalise_inr(value, scale, "grant")
    assert result.amount == Decimal(expected)
    assert (result.original, result.scale, result.currency, result.instrument) == (
        value,
        scale,
        "INR",
        "grant",
    )


@pytest.mark.parametrize(
    "args",
    [
        (0.1, "crore", "debt"),
        ("NaN", "crore", "grant"),
        ("1,2", "lakh", "grant"),
        ("1", "crore", "grant", "USD"),
        ("1", "million", "equity"),
    ],
)
def test_invalid_money(args):
    with pytest.raises(ValueError):
        normalise_inr(*args)


@pytest.mark.parametrize("dimension", ["company_identity", "subtheme_relevance", "product_startup"])
@pytest.mark.parametrize(
    "values,state",
    [
        ([], "unknown"),
        (["supported"], "pass"),
        (["contradicted"], "fail"),
        (["supported", "contradicted"], "review"),
    ],
)
def test_mandate_dimension(dimension, values, state):
    facts = [Fact(str(i), dimension, value) for i, value in enumerate(values)]
    check(assessment.evidence_dimension(dimension, facts), state, tuple(f.evidence_id for f in facts))


def test_weekly_counter():
    from scout_worker.qualification.rules import MANDATORY, counts_as_qualified

    dims = {k: assessment.result("pass", "supported", [Fact("e", k, "supported")]) for k in MANDATORY}
    assert counts_as_qualified(dims, researched_profile=True, dossier_reviewed=True)
    assert not counts_as_qualified(dims, researched_profile=False, dossier_reviewed=True)
    assert not counts_as_qualified(dims, researched_profile=True, dossier_reviewed=False)
    for state in ("unknown", "review", "fail"):
        assert not counts_as_qualified(
            dims | {"india_base": assessment.result(state, "reason", [])},
            researched_profile=True,
            dossier_reviewed=True,
        )
    del dims["company_identity"]
    assert not counts_as_qualified(dims, researched_profile=True, dossier_reviewed=True)


@pytest.mark.parametrize(
    "kind,value,as_of,state",
    [
        ("round_label", "seed", cutoff, "unknown"),
        ("founder_confirmed_fundraising", "yes", cutoff, "pass"),
        ("reported_current_fundraising", "yes", date(2024, 1, 1), "unknown"),
        ("reported_current_fundraising", "no", cutoff, "fail"),
        ("reported_current_fundraising", "unclear", cutoff, "review"),
    ],
)
def test_fundraising(kind, value, as_of, state):
    check(assessment.fundraising_intent([Fact("source", kind, value, as_of=as_of)], date(2026, 1, 1)), state)
