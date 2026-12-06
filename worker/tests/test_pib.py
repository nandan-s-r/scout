from datetime import UTC, datetime
from pathlib import Path
from shutil import copyfile

import pytest
from scout_worker import collection
from scout_worker.collectors.discovery import PIB, parse_pib_awards
from scout_worker.retrieval.cache import Cache
from scout_worker.retrieval.http_fetch import Fetch, Response
from scout_worker.runner import run_once
from test_control import Server

SOURCES = Path(__file__).resolve().parents[2] / "config/sources"
TABLE = b"""<table><tbody><tr><th>Award Category</th><th>Startup Name</th><th>State / UT</th></tr>
<tr><td>Circular Economy Award</td><td>Example Materials</td><td>Kerala</td></tr>
<tr><td>Health-Tech Award</td><td>Example Devices</td><td>Tamil Nadu</td></tr></tbody></table>"""


def test_pib_uses_only_the_award_annexure():
    html = b"<main><table><tr><td>Unrelated</td></tr></table>" + TABLE + TABLE + b"</main>"
    rows = parse_pib_awards(html, "")
    assert len(rows) == 2
    assert rows[0] == {
        "national_startup_awards.category": "Circular Economy Award",
        "name": "Example Materials",
        "national_startup_awards.reported_state": "Kerala",
    }
    with pytest.raises(ValueError):
        parse_pib_awards(TABLE.replace(b"Startup Name", b"Different column"), "")


def test_pib_evidence_retention(tmp_path, monkeypatch):
    sources = tmp_path / "sources"
    sources.mkdir()
    copyfile(SOURCES / f"{PIB}.yaml", sources / "award.yaml")
    server = Server()
    job = server.claim["result"]["job"]["job"]
    job.update(kind="discovery", subtheme="circular economy")
    cache_path = tmp_path / "cache.db"
    body = b"<main><p>Third party material</p>" + TABLE + b"</main>"

    def retrieve(source, url, **limits):
        assert source.id == PIB
        return Fetch(url, url, datetime.now(UTC), "ok", Response(200, {}, body))

    monkeypatch.setattr(collection, "fetch", retrieve)
    with server.client() as client:
        assert run_once(client, sources, cache_path=cache_path) == "partial"
    (batch,) = [r for r in server.requests if r.get("snapshots")]
    (snapshot,) = batch["snapshots"]
    assert snapshot["source_id"] == PIB
    assert snapshot["published_at"] == "2026-01-16T16:49:00+05:30"
    assert {c["source_role"] for c in batch["candidate_claims"]} == {"official_record"}
    assert [c["value"]["text"] for c in batch["candidate_claims"]] == [
        "Circular Economy Award",
        "Example Materials",
        "Kerala",
    ]
    (assessment,) = batch["qualification_assessments"]
    geography = assessment["dimensions"]["india_base"]
    assert geography["state"] == "unknown" and geography["evidence_claim_keys"] == [
        batch["candidate_claims"][2]["claim_key"]
    ]
    assert assessment["dimensions"]["product_startup"]["state"] == "unknown"
    assert all(d["state"] != "pass" for d in assessment["dimensions"].values())
    cache = Cache(cache_path)
    assert cache.get(snapshot["snapshot_id"]).body is None
    assert "Third party" not in snapshot["excerpt"]
    assert b"Third party" not in cache_path.read_bytes()


def test_source_after_cutoff_is_skipped_before_retrieval(tmp_path, monkeypatch):
    sources = tmp_path / "sources"
    sources.mkdir()
    copyfile(SOURCES / f"{PIB}.yaml", sources / "award.yaml")
    server = Server()
    job = server.claim["result"]["job"]["job"]
    job.update(kind="discovery")
    job["mandate"]["research_as_of"] = "2025-12-31"
    monkeypatch.setattr(collection, "fetch", lambda *args, **kwargs: pytest.fail("unexpected GET"))
    with server.client() as client:
        assert run_once(client, sources, cache_path=tmp_path / "cache.db") == "partial"
    assert "after the research cutoff" in server.requests[-1]["missing_work"][0]


def test_sector_spellings_match_without_cross_sector_tech_hits():
    from scout_worker.collectors.discovery import terms

    for spelling in ("health-tech", "Health Tech", "healthtech", "health‑tech"):
        assert terms(spelling) == terms("Health-Tech Excellence Award") & {"healthtech"}
        assert terms(spelling).isdisjoint(terms("Fin Tech Revolution"))
    assert terms("deep tech") == terms("Deeptech")
    assert terms("deep tech", 1).isdisjoint(terms("Deeptech", 1))


def test_nirman_cohort_supplies_names_only():
    from scout_worker.collectors.discovery import parse_nirman

    body = b"<table><tr><th>S.No</th><th>Name of the Startup</th></tr><tr><td>1.</td><td>Example Optics</td></tr></table>"
    assert parse_nirman(body, "") == [{"name": "Example Optics"}]
    with pytest.raises(ValueError):
        parse_nirman(TABLE, "")
