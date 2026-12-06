from datetime import UTC, datetime
from pathlib import Path
from uuid import uuid4

import pytest
import yaml
from scout_worker import collection
from scout_worker.collectors.incubator import parse_fsid
from scout_worker.control_client import ControlError
from scout_worker.retrieval.http_fetch import Fetch, Response
from scout_worker.runner import run_once
from test_control import Server

BODY = (Path(__file__).parent / "fixtures/fsid-directory.html").read_bytes()


@pytest.fixture
def listing_job(tmp_path, approved, monkeypatch):
    directory = tmp_path / "sources"
    directory.mkdir()
    (directory / "listing.yaml").write_text(yaml.safe_dump(approved.model_dump(mode="json")))
    server = Server()
    job = server.claim["result"]["job"]["job"]
    job.update(kind="discovery", company_id=None, research_cycle_id=None)
    calls = []

    def retrieve(source, url, **limits):
        calls.append(limits)
        return Fetch(url, url, datetime.now(UTC), "ok", Response(200, {"content-type": "text/html"}, BODY))

    monkeypatch.setattr(collection, "fetch", retrieve)

    def run():
        with server.client() as client:
            return run_once(client, directory, cache_path=tmp_path / "cache.sqlite3")

    return run, server, calls


def evidence(server):
    return [r for r in server.requests if r["op"] == "commit_batch" and r["snapshots"]]


def test_discovery_commit_and_resume(listing_job):
    run, server, calls = listing_job
    assert run() == "partial"
    (batch,) = evidence(server)
    (snapshot,) = batch["snapshots"]
    assert snapshot["fetch_status"] == "ok" and not snapshot["from_cache"]
    assert snapshot["extraction_status"] == "extracted"
    assert [c["value"]["text"] for c in batch["candidate_claims"] if c["field_path"] == "name"] == [
        "Example Optics"
    ]
    for claim in batch["candidate_claims"]:
        (support,) = claim["support"]
        assert support["snapshot_id"] == snapshot["snapshot_id"]
        assert snapshot["excerpt"][support["start_offset"] : support["end_offset"]] == support["quote"]
    (assessment,) = batch["qualification_assessments"]
    assert assessment["subject_ref"] == batch["candidate_claims"][0]["subject_ref"]
    dims = assessment["dimensions"]
    assert dims["company_identity"]["state"] == dims["product_startup"]["state"] == "review"
    assert (
        dims["incorporation_age"]["state"]
        == dims["india_base"]["state"]
        == dims["current_stage"]["state"]
        == "unknown"
    )
    assert batch["usage_receipts"][0]["units"] == 1
    assert calls[0]["max_redirects"] == calls[0]["max_retries"] == 0
    # Simulate lease loss after commit, before the cloud checkpoint.
    server.claim["result"]["job"]["fence"] += 1
    server.requests.clear()
    assert run() == "partial"
    (replay,) = evidence(server)
    assert (
        replay["idempotency_key"] == batch["idempotency_key"]
        and replay["output_hash"] == batch["output_hash"]
    )
    assert replay["snapshots"] == batch["snapshots"] and len(calls) == 1
    completed = [
        r["step"] for r in server.requests if r["op"] == "checkpoint" and r["step"]["status"] == "completed"
    ]
    server.claim["result"]["job"]["job"]["completed_steps"] = completed
    server.requests.clear()
    assert run() == "partial" and not evidence(server) and len(calls) == 1


def test_refresh_interval_across_jobs(listing_job):
    run, server, calls = listing_job
    run()
    server.claim["result"]["job"]["job"]["job_id"] = str(uuid4())
    server.requests.clear()
    run()
    assert len(calls) == 1 and not evidence(server)
    gap = server.requests[-1]["missing_work"][0]
    refresh = datetime.fromisoformat(gap.split("interval ends at ")[1])
    assert refresh > datetime.now(UTC)


def test_zero_page_budget(listing_job):
    run, server, calls = listing_job
    server.claim["result"]["job"]["job"]["limits"]["max_pages"] = 0
    run()
    assert not calls and not evidence(server)
    assert "budget" in server.requests[-1]["missing_work"][0]


def test_no_topic_match(listing_job):
    run, server, _ = listing_job
    server.claim["result"]["job"]["job"]["subtheme"] = "robotics"
    run()
    assert evidence(server)[0]["candidate_claims"] == []
    assert "No candidate matched" in server.requests[-1]["missing_work"][0]


def test_listing_layout():
    cards = parse_fsid(BODY, "https://example.org/list")
    assert cards[0].website == "https://optics.example/" and cards[0].sector == "Photonics"
    assert cards[1].website is None


def test_reservation_denied_before_fetch_and_resume(listing_job):
    run, server, calls = listing_job
    server.usage_decision = "waiting_quota"
    assert run() == "waiting_quota" and not calls
    assert server.requests[-1]["op"] == "reserve_usage"
    attempt = server.requests[-1]["attempt_id"]
    server.usage_decision = "granted"
    assert run() == "partial" and len(calls) == 1
    receipt = evidence(server)[0]["usage_receipts"][0]
    assert receipt["attempt_id"] == attempt and receipt["outcome"] == "charged"


@pytest.mark.parametrize(
    ("status", "outcome", "units"),
    [
        ("disallowed_by_policy", "not_charged", 0),
        ("network_error", "unknown", 1),
        ("timeout", "unknown", 1),
        ("not_found", "charged", 1),
    ],
)
def test_failed_collection_receipt(listing_job, monkeypatch, status, outcome, units):
    run, server, _ = listing_job
    monkeypatch.setattr(
        collection, "fetch", lambda source, url, **limits: Fetch(url, url, datetime.now(UTC), status, None)
    )
    assert run() == "partial"
    batch, = evidence(server)
    receipt, = batch["usage_receipts"]
    assert batch["snapshots"][0]["fetch_status"] == status
    assert (receipt["outcome"], receipt["units"]) == (outcome, units)


def test_reservation_outage_does_not_consume_local_attempt(listing_job):
    run, server, calls = listing_job
    server.error_at = ("reserve_usage", 429, "rate_limited")
    with pytest.raises(ControlError):
        run()
    attempts = {r["attempt_id"] for r in server.requests if r["op"] == "reserve_usage"}
    assert len(attempts) == 1 and not calls

    server.error_at = None
    assert run() == "partial"
    batch, = evidence(server)
    assert len(calls) == 1 and batch["idempotency_key"] in attempts


def test_publisher_retry_after_reaches_shared_page_receipt(listing_job, approved, monkeypatch):
    run, server, _ = listing_job
    observed = datetime.now(UTC)
    retry_seconds = 9 * 86400
    monkeypatch.setattr(
        collection, "fetch", lambda source, url, **limits: Fetch(
            url, url, observed, "http_error", Response(429, {"retry-after": str(retry_seconds)}, b"")
        ),
    )
    run()
    reserve, = (r for r in server.requests if r["op"] == "reserve_usage")
    receipt, = evidence(server)[0]["usage_receipts"]
    assert reserve["source_id"] == approved.id
    assert receipt["attempt_id"] == reserve["attempt_id"]
    assert datetime.fromisoformat(receipt["source_not_before"]).timestamp() == observed.timestamp() + retry_seconds
