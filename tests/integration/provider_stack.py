"""Local Auth/Edge/SQL provider flow. Only provider transport is simulated."""

import json
import os
from datetime import UTC, datetime
from pathlib import Path
import sys
import tempfile
from unittest.mock import patch
from uuid import uuid4

import httpx
import yaml

from scout_worker import collection, providers
from scout_worker.retrieval.http_fetch import Fetch, Response
from scout_worker.control_client import ControlClient
from scout_worker.runner import run_once

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from local import API, initialize, request, settings


def main():
    config = settings()
    with tempfile.TemporaryDirectory(prefix="scout-provider-") as temp:
        path = Path(temp)
        data = initialize(path, config, authored_fixtures=True)
        token = request(
            "/auth/v1/token?grant_type=password",
            {k: data[k] for k in ("email", "password")},
            config["PUBLISHABLE_KEY"],
        )["access_token"]
        ws = data["workspace_id"]
        headers = {
            "authorization": f"Bearer {token}",
            "apikey": config["PUBLISHABLE_KEY"],
            "x-workspace-id": ws,
        }
        server_headers = {
            "authorization": "Bearer " + config["SERVICE_ROLE_KEY"],
            "apikey": config["SERVICE_ROLE_KEY"],
        }
        with (
            httpx.Client(base_url=API, headers=headers, timeout=25) as analyst,
            ControlClient(API + "/functions/v1/worker-control", data["worker_token"]) as control,
        ):
            window = analyst.post(
                "/rest/v1/usage_budget_windows",
                headers=server_headers,
                json=dict(
                    workspace_id=ws,
                    provider="tavily",
                    resource="search_call",
                    window_start="2020-01-01T00:00:00Z",
                    window_end="2090-01-01T00:00:00Z",
                    cap_units=5,
                ),
            )
            window.raise_for_status()

            def submit():
                res = analyst.post(
                    "/functions/v1/research-submit",
                    json=dict(
                        schema_version="1.0",
                        request_type="live_discovery",
                        depth="quick_screen",
                        query="internal staging terms",
                        public_search_query="public synthetic optics query",
                        idempotency_key=str(uuid4()),
                    ),
                )
                res.raise_for_status()
                return res.json()["job_id"]

            def query(table, filters, fields, admin=False):
                res = analyst.get(
                    "/rest/v1/" + table,
                    params=dict(workspace_id="eq." + ws, select=fields, **filters),
                    headers=server_headers if admin else {},
                )
                res.raise_for_status()
                return res.json()

            def outcome():
                return run_once(control, path, cache_path=path / "provider.sqlite3")

            with patch.dict(
                os.environ, SCOUT_TAVILY_FREE_ACCOUNT_VERIFIED="1", TAVILY_API_KEY="transport-test"
            ):
                successful = submit()
                with patch.object(
                    providers,
                    "post_json",
                    return_value={
                        "results": [
                            {
                                "url": "https://example.org/optics",
                                "title": "Example optics source",
                                "content": "Never use this snippet as evidence.",
                            }
                        ],
                        "usage": {"credits": 1},
                        "request_id": "transport-test-id",
                    },
                ) as post:
                    assert outcome() == "partial"
                    assert post.call_args.args[2]["query"] == "public synthetic optics query"
                assert query("source_snapshots", {"job_id": "eq." + successful}, "source_family,excerpt") == [
                    {"source_family": "search_result", "excerpt": "Example optics source"}
                ]
                assert query("claims", {"job_id": "eq." + successful}, "id") == []
                assert query(
                    "usage_attempts",
                    {"job_id": "eq." + successful},
                    "provider_request_id,settled,outcome",
                    True,
                ) == [{"provider_request_id": "transport-test-id", "settled": 1, "outcome": "charged"}]
                limited = submit()
                with patch.object(
                    providers, "post_json", side_effect=providers.ProviderUnavailable("Rate limited", 75)
                ):
                    assert outcome() == "partial"
                assert query("usage_attempts", {"job_id": "eq." + limited}, "outcome", True) == [
                    {"outcome": "unknown"}
                ]
                blocked = submit()
                with patch.object(
                    providers, "post_json", side_effect=AssertionError("Remote call during cooldown")
                ):
                    assert outcome() == "waiting_quota"
                assert query("research_jobs", {"id": "eq." + blocked}, "state") == [
                    {"state": "waiting_quota"}
                ]
            company_id = str(uuid4())
            url = "https://optics.example/"
            analyst.post(
                "/rest/v1/companies",
                headers=server_headers,
                json=dict(
                    id=company_id,
                    workspace_id=ws,
                    display_name="Example Optics",
                    primary_domain="optics.example",
                ),
            ).raise_for_status()
            for resource, cap in [("model_call", 2), ("total_tokens", 20000)]:
                analyst.post(
                    "/rest/v1/usage_budget_windows",
                    headers=server_headers,
                    json=dict(
                        workspace_id=ws,
                        provider="groq",
                        resource=resource,
                        window_start="2020-01-01T00:00:00Z",
                        window_end="2090-01-01T00:00:00Z",
                        cap_units=cap,
                    ),
                ).raise_for_status()
            res = analyst.post(
                "/functions/v1/research-submit",
                json=dict(
                    schema_version="1.0",
                    request_type="company_research",
                    company_id=company_id,
                    depth="researched_profile",
                    query="internal context",
                    idempotency_key=str(uuid4()),
                ),
            )
            res.raise_for_status()
            model_job = res.json()["job_id"]
            source = yaml.safe_load((ROOT / "config/sources/fsid_iisc_incubatees.yaml").read_text())
            source.update(
                id="example_optics",
                url=url,
                domains=["optics.example"],
                allowed_paths=["/"],
                family="company_site",
                terms_decision="allowed",
                robots_decision="allowed",
                permitted_retention="body_allowed",
                public_model_processing_allowed=True,
                enabled=True,
            )
            (path / "example.yaml").write_text(yaml.safe_dump(source))
            quote = "Example Optics tests an optical interconnect prototype."
            page = f"<article><h1>Example Optics</h1><p>{quote}</p></article>".encode()
            with (
                patch.dict(
                    os.environ,
                    SCOUT_GROQ_FREE_ACCOUNT_VERIFIED="1",
                    GROQ_API_KEY="transport-test",
                    SCOUT_GROQ_MODEL="openai/gpt-oss-20b",
                ),
                patch.object(
                    collection,
                    "fetch",
                    return_value=Fetch(
                        url, url, datetime.now(UTC), "ok", Response(200, {"content-type": "text/html"}, page)
                    ),
                ),
                patch.object(
                    providers,
                    "post_json",
                    return_value={
                        "id": "test-model-id",
                        "usage": {"total_tokens": 126},
                        "choices": [
                            {
                                "message": {
                                    "content": json.dumps(
                                        {
                                            "proposals": [
                                                {
                                                    "field": "technology.reported_demonstration",
                                                    "quote": quote,
                                                },
                                                {
                                                    "field": "product.reported_description",
                                                    "quote": "This quotation is absent from the source.",
                                                },
                                            ]
                                        }
                                    )
                                }
                            }
                        ],
                    },
                ) as post,
            ):
                assert outcome() == "partial" and post.call_count == 1
            claims = query("claims", {"job_id": "eq." + model_job}, "id,status,field_path")
            assert len(claims) == 1 and claims[0]["status"] == "candidate"
            assert claims[0]["field_path"] == "technology.reported_demonstration"
            supports = query("claim_support", {"claim_id": "eq." + claims[0]["id"]}, "quote,snapshot_id")
            assert len(supports) == 1 and supports[0]["quote"] == quote
            assert (
                quote
                in query("source_snapshots", {"id": "eq." + supports[0]["snapshot_id"]}, "excerpt")[0][
                    "excerpt"
                ]
            )
            receipts = query(
                "usage_attempts",
                {"job_id": "eq." + model_job, "provider": "eq.groq"},
                "resource,settled",
                True,
            )
            assert {r["resource"]: r["settled"] for r in receipts} == {"model_call": 1, "total_tokens": 126}
            print(
                "Provider stack passed: public keyword search, shared cooldown, first-party model proposals and usage settlement."
            )


if __name__ == "__main__":
    main()
