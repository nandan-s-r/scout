from pathlib import Path

import pytest
import yaml

from scout_worker.collectors.catalog import public_origin
from scout_worker.runner import poll_once
from test_control import Server, fixture


@pytest.mark.parametrize("url,origin", [
    ("https://name:key@catalog.example.org/secret-file?api_key=secret#secret", "https://catalog.example.org"),
    ("https://localhost/private?token=hidden", ""),
    ("https://127.0.0.1/private", ""),
    ("https://team.internal/private", ""),
])
def test_public_origin(url, origin):
    assert public_origin(url) == origin


def test_worker_reports_only_policy_changes(tmp_path):
    root = Path(__file__).resolve().parents[2]
    source = yaml.safe_load((root / "config/sources/pib_national_startup_awards_2026.yaml").read_text())
    source["url"] = "https://www.pib.gov.in/PressReleasePage.aspx?api_key=secret"
    source["terms_notes"] = "/folder/private-terms.txt"
    path = tmp_path / "source.yaml"
    path.write_text(yaml.safe_dump(source))
    server = Server()
    server.claim = fixture("claim_response_empty_queue")
    with server.client() as client:
        assert poll_once(client, tmp_path)[0] == "empty"
        first = server.requests[-1]["source_catalog"]
        assert len(first) == 1 and first[0]["origin"] == "https://www.pib.gov.in"
        assert first[0]["readiness"] == "ready" and "private-" not in str(first) and "secret" not in str(first)
        assert poll_once(client, tmp_path)[0] == "empty"
        assert "source_catalog" not in server.requests[-1]
        source["enabled"] = False
        path.write_text(yaml.safe_dump(source))
        assert poll_once(client, tmp_path)[0] == "empty"
        assert server.requests[-1]["source_catalog"][0]["readiness"] == "disabled"
        source["family"] = "founder_provided"
        path.write_text(yaml.safe_dump(source))
        assert poll_once(client, tmp_path)[0] == "empty"
        assert server.requests[-1]["source_catalog"] == []
        path.unlink()
        assert poll_once(client, tmp_path)[0] == "empty"
        assert "source_catalog" not in server.requests[-1]
