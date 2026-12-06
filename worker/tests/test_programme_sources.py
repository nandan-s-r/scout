import pytest

from scout_worker.collectors.discovery import SAMARTH, listing_parser, screen_listing
from scout_worker.collectors.feeds import feed_rows
from scout_worker.collectors.samarth import parse_samarth
from scout_worker.contracts import Job
from scout_worker.qualification.listing import listing_assessments
from test_control import Server


def cohort_body(names):
    header = "The Cohort-II of the 'Samarth' Incubation Program covers the Telecom and ICT sector."
    title = (
        "The following top five startups have been selected for the Stage-II grant under Samath Cohort-II:"
    )
    return (
        "<article><p>"
        + header
        + "</p><p>Prior winner: Other Startup</p><p>"
        + title
        + "</p>"
        + "".join(f"<p>· <b>{name}</b></p>" for name in names)
        + "<p>Following remarks.</p></article>"
    ).encode()


def test_samarth_named_stage_two_only(sources):
    source = sources[SAMARTH]
    assert source.permits(source.url)
    assert not source.permits(source.url.replace("2239370", "123"))
    names = [
        "Example Quartz",
        "Example Iris",
        "Example Laser",
        "Example Optics",
        "Example Silicon",
    ]
    rows = listing_parser(source)(cohort_body(names), source.url)
    assert [r["name"] for r in rows] == names
    assert rows[0]["samarth.programme_sector"] == "Telecom and ICT sector"
    with pytest.raises(ValueError):
        parse_samarth(cohort_body(names[:-1]), "")


@pytest.mark.parametrize("field", ["samarth.programme_sector", "feed.category"])
def test_topic_review_cites_programme_or_directory_category(field):
    job = Job.model_validate(Server().claim["result"]["job"]["job"] | {"subtheme": "telecom"})
    rows = [{"name": "Example Quartz", field: "Telecom and ICT sector"}]
    result = screen_listing(rows, job, "11111111-1111-4111-8111-111111111111", SAMARTH, "1")
    for version, expected in [(3, "name"), (4, field)]:
        assessment, = listing_assessments(job, result.claims, "2026-11-30T00:00:00Z", match_version=version)
        relevance = assessment.dimensions.subtheme_relevance
        assert relevance.state == "review"
        assert relevance.evidence_claim_keys == [f"{SAMARTH}:0:{expected}"]


def test_rss_directory_requires_explicit_company_semantics(approved):
    feed = (
        b"<rss><channel><item><title>Example Labs</title><category>optics</category></item></channel></rss>"
    )
    config = approved.model_dump() | {"id": "local_rss", "listing_format": "rss_atom"}
    (row,) = listing_parser(approved.model_validate(config))(feed, "")
    assert row == {"feed.title": "Example Labs", "feed.category": "optics"}
    config["listing_format"] = "company_directory_feed"
    (row,) = listing_parser(approved.model_validate(config))(feed, "")
    assert row == {"name": "Example Labs", "feed.category": "optics"}


def test_atom_directory_and_unsupported_layout():
    atom = b'<feed xmlns="http://www.w3.org/2005/Atom"><entry><title>Example</title><category term="Sensors"/></entry></feed>'
    assert feed_rows(atom, "", company_directory=True) == [{"name": "Example", "feed.category": "Sensors"}]
    with pytest.raises(ValueError):
        feed_rows(b"<html>Not a feed</html>", "", company_directory=False)


def test_screen_respects_requested_count_and_generic_terms():
    data = Server().claim["result"]["job"]["job"] | {
        "subtheme": "deep tech startups telecom",
        "target_results": 1,
    }
    job = Job.model_validate(data)
    rows = [
        {"name": "Generic Tech"},
        {"name": "Alpha Telecom"},
        {"name": "Beta Telecom"},
    ]
    result = screen_listing(rows, job, "11111111-1111-4111-8111-111111111111", SAMARTH, "1")
    assert result.matched == 2
    assert result.included == 1
    assert result.claims[0].value.text == "Alpha Telecom"


def test_feed_run_retains_source_leads_without_inventing_company(tmp_path, approved, monkeypatch):
    import yaml
    from datetime import UTC, datetime
    from scout_worker import collection
    from scout_worker.retrieval.http_fetch import Fetch, Response
    from scout_worker.runner import run_once

    directory = tmp_path / "sources"
    directory.mkdir()
    config = approved.model_dump(mode="json") | {
        "id": "research_feed",
        "listing_format": "rss_atom",
    }
    (directory / "feed.yaml").write_text(yaml.safe_dump(config))
    body = b"<rss><channel><item><title>Optical interconnects news</title><link>/news/42</link></item></channel></rss>"
    visits = []

    def fetch(_source, url, **limits):
        visits.append(url)
        return Fetch(
            url,
            url,
            datetime.now(UTC),
            "ok",
            Response(200, {"content-type": "application/rss+xml"}, body),
        )

    monkeypatch.setattr(collection, "fetch", fetch)
    server = Server()
    server.claim["result"]["job"]["job"]["kind"] = "discovery"
    with server.client() as client:
        assert run_once(client, directory, cache_path=tmp_path / "cache.db") == "partial"
    (batch,) = [cmd for cmd in server.requests if cmd.get("snapshots")]
    assert not batch["candidate_claims"]
    assert "https://source.example/news/42" in batch["snapshots"][0]["excerpt"]
    assert visits == [approved.url]


def test_distant_matches_have_addressable_quotes_in_the_submitted_excerpt():
    job = Job.model_validate(Server().claim["result"]["job"]["job"] | {"subtheme": "telecom"})
    rows = [
        {"name": "Example Telecom"},
        *[{"name": f"Other company {i}", "details": "a" * 350} for i in range(10)],
        {"name": "Second Telecom", "details": "b" * 650},
    ]
    result = screen_listing(rows, job, "11111111-1111-4111-8111-111111111111", SAMARTH, "1")
    assert result.included == 2 and len(result.excerpt) <= 2000
    for claim in result.claims:
        support, = claim.support
        assert result.excerpt[support.start_offset:support.end_offset] == support.quote
