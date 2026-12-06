import asyncio
import json
from types import SimpleNamespace
import httpx
import pytest
from scout_worker import literature

def test_source_host_and_https_are_kept_across_redirects():
    source = literature.ExplicitPaper("https://arxiv.org/pdf/2409.13740")
    assert source.permits("https://arxiv.org/pdf/2409.13740.pdf")
    assert not source.permits("https://127.0.0.1/private")
    assert not source.permits("https://other.example/paper")
    assert not source.permits("http://arxiv.org/paper")

def test_inpass_is_not_automated_and_captured_excerpt_is_used(monkeypatch):
    monkeypatch.setattr(literature, "fetch", lambda *a, **k: pytest.fail("must not fetch inPASS"))
    url = "https://iprsearch.ipindia.gov.in/PublicSearch/PublicationSearch"
    with pytest.raises(ValueError, match="Capture the patent"):
        literature.read_document({"url": url})
    pages, truncated = literature.read_document({"url": url, "text": "quoted record"})
    assert pages == [(None, "quoted record")]
    assert not truncated

def test_unreadable_source_is_not_treated_as_evidence(monkeypatch):
    monkeypatch.setattr(literature, "fetch", lambda *a, **k: SimpleNamespace(status="captcha", response=None))
    with pytest.raises(ValueError, match="captcha"):
        literature.read_document({"url": "https://arxiv.org/pdf/1"})

def test_passages_keep_original_text_and_pdf_page_number():
    source = "exact measured results " * 200
    parts = list(literature.chunks([(7, source)], "Source1"))
    assert len(parts) == 2
    assert parts[0][0] in source
    assert parts[0][1] == "Source1 page 7 passage 1"

def test_missing_key_never_reports_a_ready_provider(monkeypatch):
    monkeypatch.delenv("GEMINI_API_KEY", raising=False)
    assert literature.readiness()[0] is False

@pytest.mark.allow_hosts(["127.0.0.1", "::1"])
def test_real_paperqa_index_returns_original_context_not_model_summary(monkeypatch, tmp_path):
    monkeypatch.setenv("PQA_HOME", str(tmp_path / "paperqa"))
    monkeypatch.setenv("LITELLM_LOCAL_MODEL_COST_MAP", "True")
    paperqa = pytest.importorskip("paperqa")
    from paperqa.types import Context, PQASession
    original = "The optical prototype measured 20 Gb/s under laboratory conditions. " * 4
    monkeypatch.setattr(literature, "read_document", lambda d: ([(3, original)], False))
    async def answer(self, question, settings):
        assert settings.embedding == "sparse"
        assert settings.parsing.use_doc_details is False
        assert settings.parsing.multimodal is False
        assert settings.answer.max_concurrent_requests == 1
        for model in (settings.get_llm(), settings.get_summary_llm()):
            assert len(model.llm_config.models) == 1
            spec = model.llm_config.models[0]
            assert spec.name == literature.MODEL
            assert spec.max_retries == 0
            assert spec.timeout == 60
            assert spec.extra_params["max_tokens"] == 2400
        assert len(self.texts) == 1
        return PQASession(question=question, answer="A laboratory result, not deployment proof.", has_successful_answer=True,
            contexts=[Context(context="Model summary is not an original quote", text=self.texts[0], score=8)])
    monkeypatch.setattr(paperqa.Docs, "aquery", answer)
    output = asyncio.run(literature.evaluate({"question": "Is the speed demonstrated independently?", "documents": [{"url": "https://arxiv.org/pdf/1"}]}))
    assert output["citations"][0]["quote"] == original
    assert "page 3" in output["citations"][0]["label"]
    assert output["reviewed_by_analyst"] is False
    assert output["version"] == "2026.8.12"

def test_delivery_retry_uses_saved_result_without_repeating_model_or_exposing_worker_secrets(monkeypatch, tmp_path):
    monkeypatch.setenv("GEMINI_API_KEY", "test-model-key")
    monkeypatch.setenv("SCOUT_WORKER_TOKEN", "must-not-reach-evaluator")
    monkeypatch.setenv("TAVILY_API_KEY", "must-not-reach-evaluator")
    monkeypatch.setattr(literature, "readiness", lambda: (True, literature.MODEL))
    review = {"id": "11111111-1111-4111-8111-111111111111", "lease_id": "22222222-2222-4222-8222-222222222222", "question": "test", "documents": []}
    claims, completions, generations = [], [], []
    def control(client, payload):
        if payload["op"] == "worker_claim":
            claims.append(payload)
            return {"review": review if len(claims) == 1 else None}
        completions.append(payload)
        if len(completions) == 1:
            raise httpx.ReadTimeout("simulated lost delivery")
        return {"state": "completed"}
    def generate(*args, **kwargs):
        generations.append(args)
        assert kwargs["env"]["GEMINI_API_KEY"] == "test-model-key"
        assert "SCOUT_WORKER_TOKEN" not in kwargs["env"]
        assert "TAVILY_API_KEY" not in kwargs["env"]
        return SimpleNamespace(returncode=0, stdout=json.dumps({"answer": "A stored result", "citations": []}))
    monkeypatch.setattr(literature, "control", control)
    monkeypatch.setattr(literature.subprocess, "run", generate)
    with pytest.raises(httpx.ReadTimeout):
        literature.poll_literature(object(), tmp_path / "cache.sqlite3")
    assert len(list((tmp_path / "literature-results").glob("*.json"))) == 1
    assert literature.poll_literature(object(), tmp_path / "cache.sqlite3") == "empty"
    assert len(generations) == 1
    assert completions[0] == completions[1]
    assert not list((tmp_path / "literature-results").glob("*.json"))
