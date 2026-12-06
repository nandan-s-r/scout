import json
from datetime import UTC, datetime

import httpx
import pytest
import yaml

from scout_worker import collection, providers
from scout_worker.retrieval.http_fetch import Fetch, Response
from scout_worker.runner import run_once
from test_company_research import leased
from test_control import Server


def search_setup(monkeypatch, tmp_path):
    monkeypatch.setenv("SCOUT_TAVILY_FREE_ACCOUNT_VERIFIED", "1")
    monkeypatch.setenv("TAVILY_API_KEY", "synthetic")
    server = Server()
    server.claim["result"]["job"]["job"].update(
        kind="discovery",
        public_search_query="optical interconnects India",
        query="internal research rationale",
    )
    sources = tmp_path / "sources"
    sources.mkdir()
    return server, sources


def run(server, sources, tmp_path):
    with server.client() as client:
        return run_once(client, sources, cache_path=tmp_path / "ledger.db")


def test_public_search_routing_replay_and_usage(monkeypatch, tmp_path):
    server, sources = search_setup(monkeypatch, tmp_path)
    calls = []

    def post(url, key, payload, seconds):
        assert server.requests[-1]["op"] == "reserve_usage"
        assert server.requests[-1]["resources"] == [{"resource": "search_call", "units": 1}]
        assert key == "synthetic" and url == "https://api.tavily.com/search"
        assert "internal research rationale" not in json.dumps(payload)
        assert payload["query"] == "optical interconnects India" and payload["search_depth"] == "basic"
        assert not payload["auto_parameters"] and not payload["include_raw_content"]
        calls.append(payload)
        return {
            "results": [
                {
                    "url": "https://wire.example.org/a",
                    "title": "A relevant award",
                    "content": "unsupported amount",
                },
                {"url": "http://127.0.0.1/a", "title": "Ignore"},
            ],
            "usage": {"credits": 1},
        }

    monkeypatch.setattr(providers, "post_json", post)
    assert run(server, sources, tmp_path) == "partial"
    assert run(server, sources, tmp_path) == "partial"
    assert len(calls) == 1
    commit = next(r for r in server.requests if r.get("step_key") == "search:tavily:v1")
    assert len(commit["snapshots"]) == 1 and commit["snapshots"][0]["excerpt"] == "A relevant award"
    assert not commit["candidate_claims"] and "unsupported amount" not in json.dumps(commit)
    assert commit["usage_receipts"][0]["outcome"] == "charged"


def test_provider_gate_and_cloud_limit(monkeypatch, tmp_path):
    server, sources = search_setup(monkeypatch, tmp_path)
    monkeypatch.setattr(providers, "post_json", lambda *_: pytest.fail("Unexpected network call"))
    monkeypatch.delenv("SCOUT_TAVILY_FREE_ACCOUNT_VERIFIED")
    assert run(server, sources, tmp_path) == "partial"
    assert "verified free account" in server.requests[-1]["missing_work"][0]
    monkeypatch.setenv("SCOUT_TAVILY_FREE_ACCOUNT_VERIFIED", "1")
    server.usage_decision = "waiting_quota"
    assert run(server, sources, tmp_path) == "waiting_quota"
    assert server.requests[-1]["op"] == "reserve_usage"


def test_rate_limit_signed_receipt_and_cooldown(monkeypatch, tmp_path):
    server, sources = search_setup(monkeypatch, tmp_path)
    calls = []

    def limited(*_):
        calls.append(1)
        raise providers.ProviderUnavailable("Provider rate limit reached", 600)

    monkeypatch.setattr(providers, "post_json", limited)
    assert run(server, sources, tmp_path) == "partial"
    receipts = next(r["usage_receipts"] for r in server.requests if r.get("step_key") == "search:tavily:v1")
    assert receipts[0]["outcome"] == "unknown"
    assert receipts[0]["retry_after_seconds"] == 600
    server.usage_decision = "waiting_quota"
    server.claim["result"]["job"]["job"]["public_search_query"] = "separate query"
    assert run(server, sources, tmp_path) == "waiting_quota" and len(calls) == 1


def test_company_model_only_receives_approved_public_excerpt(monkeypatch, tmp_path, approved):
    server = Server()
    job = leased()
    job.depth = "researched_profile"
    job.query = "private investment context"
    server.claim["result"]["job"]["job"] = job.model_dump(mode="json", exclude_unset=True)
    source = approved.model_dump(mode="json")
    url = "https://optics.example/"
    source.update(
        id="example_optics",
        url=url,
        domains=["optics.example"],
        allowed_paths=["/"],
        public_model_processing_allowed=True,
        family="company_site",
    )
    sources = tmp_path / "sources"
    sources.mkdir()
    (sources / "optics.yaml").write_text(yaml.safe_dump(source))
    quote = "Example Optics builds optical interconnects for computing systems."
    page = f"<html><body><article><h1>Example Optics</h1><p>{quote}</p></article></body></html>".encode()
    monkeypatch.setattr(
        collection,
        "fetch",
        lambda *_a, **_kw: Fetch(
            url, url, datetime.now(UTC), "ok", Response(200, {"content-type": "text/html"}, page)
        ),
    )
    monkeypatch.setenv("SCOUT_GROQ_FREE_ACCOUNT_VERIFIED", "1")
    monkeypatch.setenv("SCOUT_GROQ_MODEL", "openai/gpt-oss-20b")
    monkeypatch.setenv("GROQ_API_KEY", "synthetic")

    def post(endpoint, key, payload, seconds):
        assert endpoint == "https://api.groq.com/openai/v1/chat/completions"
        assert quote in payload["messages"][1]["content"]
        assert "private investment context" not in json.dumps(payload)
        assert server.requests[-1]["op"] == "reserve_usage"
        assert {r["resource"] for r in server.requests[-1]["resources"]} == {"model_call", "total_tokens"}
        proposals = {
            "proposals": [
                {"field": "product.reported_description", "quote": quote},
                {"field": "traction.reported_pilot", "quote": "This is not backed by the source."},
            ]
        }
        return {"choices": [{"message": {"content": json.dumps(proposals)}}], "usage": {"total_tokens": 87}}

    monkeypatch.setattr(providers, "post_json", post)
    assert run(server, sources, tmp_path) == "partial"
    commit = next(r for r in server.requests if r.get("step_key") == "model:example_optics:v1")
    assert len(commit["candidate_claims"]) == 1 and commit["candidate_claims"][0]["status"] == "candidate"
    assert commit["candidate_claims"][0]["support"][0]["quote"] == quote
    assert {r["resource"]: r["units"] for r in commit["usage_receipts"]} == {
        "model_call": 1,
        "total_tokens": 87,
    }


def test_http_transport_rate_limit_without_body_logging(monkeypatch):
    real = httpx.Client
    seen = []

    def reply(req):
        seen.append(req)
        return httpx.Response(429, headers={"Retry-After": "120"}, text="private provider message")

    monkeypatch.setattr(
        providers.httpx, "Client", lambda **kw: real(transport=httpx.MockTransport(reply), **kw)
    )
    with pytest.raises(providers.ProviderUnavailable) as err:
        providers.post_json("https://api.tavily.com/search", "test-token", {"query": "demo"}, 1)
    assert err.value.retry_after == 120 and "private" not in err.value.reason
    assert len(seen) == 1 and seen[0].headers["authorization"] == "Bearer test-token"
