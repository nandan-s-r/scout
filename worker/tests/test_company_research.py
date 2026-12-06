from pathlib import Path
from uuid import uuid4

from scout_worker.collectors.company import organisation_fields
from scout_worker.contracts import ExistingEvidence, Job
from scout_worker.qualification.company import assessment
from test_control import fixture


def leased():
    data = fixture("claim_response_job")["result"]["job"]["job"]
    return Job.model_validate(
        data
        | {
            "company_context": {
                "display_name": "Example Optics",
                "primary_domain": "optics.example",
                "inputs_as_of": "2026-11-28T10:00:00Z",
                "evidence_truncated": False,
                "evidence": [],
            }
        }
    )


def evidence(job, field, value, **kw):
    data = {
        "claim_id": str(uuid4()),
        "field_path": field,
        "value": value,
        "subject_type": "company",
        "subject_id": job.company_id,
        "valid_from": None,
        "status": "excerpt_grounded",
        "snapshot_id": str(uuid4()),
    }
    return ExistingEvidence.model_validate(data | kw)


def test_identity_ambiguity_stops_extraction():
    body = (Path(__file__).parent / "fixtures/company-profile.html").read_bytes()
    for name, url in [
        ("Example Materials", "https://optics.example/"),
        ("Example Optics", "https://other.example/"),
    ]:
        assert not organisation_fields(body, url, name)
    assert not organisation_fields(body + body, "https://optics.example/", "Example Optics")
    claims = organisation_fields(body, "https://optics.example/", "Example Optics")
    assert {"team.reported_founder": "Example Founder"} in claims
    assert all("Different Founder" not in c.values() for c in claims)
    assert not any("incorporation" in k or "hq" in k for c in claims for k in c)


def test_dimensions_use_actual_evidence_ids_and_cutoff():
    job = leased()

    def text(field, value, **kw):
        return evidence(job, field, {"kind": "text", "text": value}, **kw)

    legal = evidence(
        job,
        "legal.incorporation_date",
        {"kind": "date", "date": "2016-11-28", "precision": "day"},
        subject_type="legal_entity",
        subject_id=str(uuid4()),
    )
    historic = text("stage.reported_round", "seed", valid_from="2024-01-01")
    source = [
        text("name", "Example Optics"),
        text("headquarters.country", "IN"),
        legal,
        historic,
        text("product.description", "We do not build optical interconnects."),
    ]
    report = assessment(job, source)
    dims = report.dimensions
    assert dims.company_identity.state == dims.india_base.state == dims.incorporation_age.state == "pass"
    assert dims.current_stage.state == "unknown" and dims.subtheme_relevance.state == "review"
    assert dims.incorporation_age.evidence_claim_keys == [legal.claim_id]
    disputed = text("headquarters.country", "US", status="disputed")
    assert assessment(job, [*source, disputed]).dimensions.india_base.state == "review"
    stale_stage = text("stage.assessed_current", "seed", status="analyst_confirmed", valid_from="2025-11-28")
    assert assessment(job, [*source, stale_stage]).dimensions.current_stage.state == "unknown"
    current = stale_stage.model_copy(update={"valid_from": "2026-11-28"})
    assert assessment(job, [*source, current]).dimensions.current_stage.state == "pass"
    job.company_context.evidence_truncated = True
    assert assessment(job, source).dimensions.incorporation_age.state == "review"


def test_monetary_grant_amount_requires_matched_identity_and_exact_typed_value(approved):
    from types import SimpleNamespace

    from scout_worker.collectors.funding import grant_claims

    url = "https://optics.example/"
    source = (Path(__file__).parent / "fixtures/company-profile.html").read_text()
    attrs = organisation_fields(source.encode(), url, "Example Optics")
    quote = next(v for row in attrs for k, v in row.items() if k.startswith("_monetary_grant"))
    assert quote in source
    snap = SimpleNamespace(snapshot_id=str(uuid4()), final_url=url)
    claims = grant_claims(quote, approved, 0, snap, 45)
    amount = next(x.value for x in claims if x.field_path == "funding.amount")
    assert (
        amount.currency == "INR" and amount.amount == "12345678901234567.89" and amount.instrument == "grant"
    )
    assert all(c.subject_type == "funding_event" and c.support[0].quote == quote for c in claims)
    for altered in [
        quote.replace('"INR"', '"?"'),
        quote.replace("12345678901234567.89", '"up to 25 lakh"'),
        quote.replace('"value":', '"maxValue":'),
    ]:
        assert not grant_claims(altered, approved, 0, snap, 45)
    assert not organisation_fields(source.encode(), url, "Different Company")


def test_company_screen_retains_topic_category_as_review_evidence():
    job = leased()
    for field in ("samarth.programme_sector", "feed.category", "incubator.listed_sector", "national_startup_awards.category"):
        category = evidence(job, field, {"kind": "text", "text": "Optical interconnects"})
        relevance = assessment(job, [category]).dimensions.subtheme_relevance
        assert relevance.state == "review"
        assert relevance.evidence_claim_keys == [category.claim_id]
        unrelated = category.model_copy(update={"value": category.value.model_copy(update={"text": "Agriculture"})})
        assert assessment(job, [unrelated]).dimensions.subtheme_relevance.state == "unknown"


def test_subtheme_determinations_match_exact_topic_and_sector():
    job = leased()
    job.subtheme, job.sector = "AI for chips", "Semiconductors"
    base = evidence(job, "subtheme.relevance", {"kind": "text", "text": "AI for chips"}, status="analyst_confirmed")
    valid = base.model_copy(update={"topic_sector": "  SEMICONDUCTORS "})
    unrelated = evidence(job, "subtheme.relevance", {"kind": "text", "text": "Chips for AI"}, status="analyst_confirmed", topic_sector="Semiconductors")
    wrong_sector = base.model_copy(update={"topic_sector": "Food"})
    for other in (base, unrelated, wrong_sector):
        assert assessment(job, [other]).dimensions.subtheme_relevance.state == "unknown"
        disputed = other.model_copy(update={"status": "disputed"})
        result = assessment(job, [valid, disputed]).dimensions.subtheme_relevance
        assert result.state == "pass" and result.evidence_claim_keys == [valid.claim_id]
    job.sector, job.subtheme, job.query = "AI for chips", None, None
    assert assessment(job,[base]).dimensions.subtheme_relevance.state == "pass"


def test_default_stage_mandate_includes_pre_series_a():
    job = leased()
    current = evidence(job,"stage.assessed_current",{"kind":"text","text":"pre-Series A"},status="analyst_confirmed",valid_from=job.mandate.research_as_of)
    for stages in (None, []):
        job.stages = stages
        assert assessment(job,[current]).dimensions.current_stage.state == "pass"
    job.stages = ["seed"]
    assert assessment(job,[current]).dimensions.current_stage.state == "fail"

def test_narrative_topics_in_one_sector_do_not_share_evidence():
    job = leased()
    job.sector, job.subtheme = "Electronics", None
    first_query = "Find startups designing radiation tolerant memory"
    second_query = "Find startups developing cryogenic controllers"
    job.query = first_query
    def cited(value, sector=None):
        return evidence(job, "subtheme.relevance", {"kind": "text", "text": value},
                        status="analyst_confirmed", **({"topic_sector": sector} if sector else {}))
    first = cited(first_query, job.sector)
    broad = cited(job.sector)
    unscoped = cited(first_query)
    result = assessment(job,[first,broad,unscoped]).dimensions.subtheme_relevance
    assert result.state == "pass" and result.evidence_claim_keys == [first.claim_id]
    job.query = second_query
    assert assessment(job,[first,broad,unscoped]).dimensions.subtheme_relevance.state == "unknown"
    second = cited(second_query,job.sector)
    assert assessment(job,[second]).dimensions.subtheme_relevance.state == "pass"
    job.query = "Research " + job.company_context.display_name
    assert assessment(job,[first,broad,second,cited(job.query,job.sector)]).dimensions.subtheme_relevance.state == "unknown"


def test_company_research_observes_only_pages_available_by_the_cutoff(tmp_path, approved, monkeypatch):
    from datetime import UTC, datetime

    import yaml
    from scout_worker import collection
    from scout_worker.retrieval.http_fetch import Fetch, Response
    from scout_worker.runner import run_once
    from test_control import Server

    server = Server()
    job = leased()
    server.claim["result"]["job"]["job"] = job.model_dump(mode="json", exclude_unset=True)
    sources = tmp_path / "sources"
    sources.mkdir()
    base = approved.model_dump(mode="json") | {"family": "company_site", "domains": ["optics.example"]}
    for ident, day in [("announced", job.mandate.research_as_of), ("future", "2099-01-01")]:
        source = base | {"id": ident, "url": f"https://optics.example/{ident}", "allowed_paths": [f"/{ident}"],
                         "published_at": f"{day}T10:30:00+05:30"}
        (sources / f"{ident}.yaml").write_text(yaml.safe_dump(source))
    seen = []
    body = (Path(__file__).parent / "fixtures/company-profile.html").read_bytes()

    def fetch(source, url, **limits):
        seen.append(source.id)
        return Fetch(url, url, datetime.now(UTC), "ok", Response(200, {}, body))

    monkeypatch.setattr(collection, "fetch", fetch)
    with server.client() as client:
        assert run_once(client, sources, cache_path=tmp_path / "ledger") == "partial"
    assert seen == ["announced"]
    snapshot, = [snap for r in server.requests for snap in r.get("snapshots", [])]
    assert snapshot["published_at"] == f"{job.mandate.research_as_of}T10:30:00+05:30"
    assert any("future: Source publication falls after" in gap for gap in server.requests[-1]["missing_work"])
