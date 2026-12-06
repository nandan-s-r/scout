import json
from types import SimpleNamespace
import httpx
import pytest
from scout_worker import literature, providers

LEASE = dict(job_id="11111111-1111-4111-8111-111111111111", lease_id="22222222-2222-4222-8222-222222222222", fence=3, schema_version="1.0")

@pytest.mark.parametrize("data,expected", [
    ({"personal": True, "api_key": "gsk_" + "x" * 40}, ("gsk_" + "x" * 40, True)),
    ({"personal": True, "unavailable": True}, (None, True)),
    ({"personal": False}, ("shared-key", False)),
    ({"unexpected": "shape"}, (None, True)),
])
def test_only_explicit_missing_personal_connection_allows_shared_credits(monkeypatch, data, expected):
    monkeypatch.setenv("SCOUT_PERSONAL_KEYS_ENABLED", "1")
    monkeypatch.setenv("GROQ_API_KEY", "shared-key")
    monkeypatch.setenv("SCOUT_GROQ_FREE_ACCOUNT_VERIFIED", "1")
    def post(request):
        assert str(request.url) == "https://scout.test/functions/v1/provider-credentials"
        body = json.loads(request.content)
        assert body == {k: LEASE[k] for k in ("job_id", "lease_id", "fence")} | {"provider": "groq"}
        assert request.headers["Authorization"] == "Bearer worker-test"
        return httpx.Response(200, json=data)
    with httpx.Client(transport=httpx.MockTransport(post), headers={"Authorization": "Bearer worker-test"}) as http:
        client = SimpleNamespace(endpoint="https://scout.test/functions/v1/worker-control", http=http)
        assert providers.request_account_key(client, LEASE, "GROQ") == expected

def test_gateway_failure_never_falls_back_to_firm_credits(monkeypatch):
    monkeypatch.setenv("SCOUT_PERSONAL_KEYS_ENABLED", "1")
    monkeypatch.setenv("TAVILY_API_KEY", "must-not-use")
    monkeypatch.setenv("SCOUT_TAVILY_FREE_ACCOUNT_VERIFIED", "1")
    with httpx.Client(transport=httpx.MockTransport(lambda r: httpx.Response(503, text="secret diagnostic"))) as http:
        client = SimpleNamespace(endpoint="https://scout.test/functions/v1/worker-control", http=http)
        assert providers.request_account_key(client, LEASE, "TAVILY") == (None, True)

def test_personal_gemini_is_passed_only_in_child_environment_not_review_or_receipt(monkeypatch, tmp_path):
    secret = "AIza" + "p" * 40
    monkeypatch.setenv("GEMINI_API_KEY", "shared-must-not-use")
    monkeypatch.setattr(literature, "readiness", lambda: (False, literature.MODEL))
    monkeypatch.setattr(literature, "available", lambda: True)
    review = dict(id=LEASE["job_id"], lease_id=LEASE["lease_id"], uses_personal_key=True, question="Evidence?", documents=[])
    completed = []
    def control(client, payload):
        if payload["op"] == "worker_claim":
            assert payload["available"] is True and payload["ready"] is False
            return {"review": review, "api_key": secret}
        assert secret not in json.dumps(payload)
        completed.append(payload)
        return {"state": payload["state"]}
    def generate(*args, **kwargs):
        assert kwargs["env"]["GEMINI_API_KEY"] == secret
        assert secret not in kwargs["input"]
        return SimpleNamespace(returncode=0, stdout=json.dumps({"answer": "Cited result", "citations": []}))
    monkeypatch.setattr(literature, "control", control)
    monkeypatch.setattr(literature.subprocess, "run", generate)
    assert literature.poll_literature(object(), tmp_path / "cache.sqlite3") == "literature completed"
    assert completed[0]["state"] == "completed"
    assert providers.os.environ["GEMINI_API_KEY"] == "shared-must-not-use"

def test_missing_personal_gemini_never_runs_with_shared_key(monkeypatch, tmp_path):
    monkeypatch.setenv("GEMINI_API_KEY", "shared-must-not-use")
    monkeypatch.setattr(literature, "readiness", lambda: (True, literature.MODEL))
    review = dict(id=LEASE["job_id"], lease_id=LEASE["lease_id"], uses_personal_key=True)
    monkeypatch.setattr(literature, "control", lambda c, p: {"review": review} if p["op"] == "worker_claim" else {})
    monkeypatch.setattr(literature.subprocess, "run", lambda *a, **k: pytest.fail("shared key used for a personal review"))
    assert literature.poll_literature(object(), tmp_path / "cache.sqlite3") == "literature failed"
