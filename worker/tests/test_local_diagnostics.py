import json
import sys
from datetime import datetime, timedelta
from pathlib import Path

from scout_worker.cli import main


def test_pilot_diagnostics_export_is_dated_and_keeps_credentials_private(tmp_path, monkeypatch, capsys):
    sources = Path(__file__).resolve().parents[2] / "config/sources"
    token = "test-only-private-worker-credential"
    endpoint = "https://pilot.example/functions/v1/worker-control"
    monkeypatch.setenv("SCOUT_WORKER_TOKEN", token)
    monkeypatch.setenv("SCOUT_CONTROL_URL", endpoint)
    monkeypatch.setattr(sys, "argv", ["scout-worker", "export-local-diagnostics", "--sources", str(sources),
                                      "--cache", str(tmp_path / "observations.sqlite3")])
    main()
    output = capsys.readouterr().out
    report = json.loads(output)
    assert report["schema_version"] == 1
    assert datetime.fromisoformat(report["generated_at"]).utcoffset() == timedelta(0)
    assert report["enabled_listing_count"] >= 1
    assert "enabled_listing_sources" not in report
    assert token not in output and endpoint not in output


def test_company_only_registry_passes_diagnostics_and_redacts_identifiers(tmp_path, approved, monkeypatch, capsys):
    import yaml

    from scout_worker.collectors.catalog import source_catalog
    from scout_worker.collectors.registry import load_sources

    config = approved.model_dump(mode="json") | {"id": "private_fixture_site", "family": "company_site"}
    source_file = tmp_path / "site.yaml"
    source_file.write_text(yaml.safe_dump(config))
    monkeypatch.setenv("SCOUT_WORKER_TOKEN", "test-only")
    monkeypatch.setenv("SCOUT_CONTROL_URL", "https://pilot.example/functions/v1/worker-control")

    def run(*args):
        monkeypatch.setattr(sys, "argv", ["scout-worker", *args, "--sources", str(tmp_path),
                                          "--cache", str(tmp_path / "cache.sqlite3")])
        main()
        return json.loads(capsys.readouterr().out)

    assert run("check-source", config["id"])["status"] == "ready"
    assert run("doctor")["enabled_company_pages"] == [config["id"]]
    exported = run("export-local-diagnostics")
    assert (exported["enabled_company_page_count"], exported["enabled_listing_count"]) == (1, 0)
    assert config["id"] not in json.dumps(exported) and "source.example" not in json.dumps(exported)
    for retention, decision in [("listing_fields_only", "retention_restricted"), ("metadata_only", "retention_restricted")]:
        source_file.write_text(yaml.safe_dump(config | {"permitted_retention": retention}))
        assert run("check-source", config["id"])["status"] == decision
        assert source_catalog(load_sources(tmp_path))[0].readiness == decision
    source_file.write_text(yaml.safe_dump(config | {"last_attempt": "2099-01-01T00:00:00Z"}))
    cooldown = run("check-source", config["id"])
    assert cooldown["status"] == "cooldown" and cooldown["next_refresh_at"].startswith("2099-")
