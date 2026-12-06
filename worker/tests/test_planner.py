import json
import sqlite3
from datetime import UTC, datetime

import pytest
import yaml
from scout_worker import collection, runner
from scout_worker.collectors.phrases import phrase_key, phrase_matches
from scout_worker.contracts import Job
from scout_worker.planner import draft_plan, load_vocabulary
from scout_worker.retrieval.http_fetch import Fetch, Response
from test_control import Server


def as_job(**fields):
    return Job.model_validate(Server().claim["result"]["job"]["job"] | fields)


def test_free_text_subjects_and_exact_phrase_matching(tmp_path):
    job = as_job(
        kind="discovery",
        subtheme=None,
        query="Find India-based startups working on phase-change memory",
        sector="hardware",
    )
    plan = draft_plan(job, {}, tmp_path / "missing.yaml")
    assert plan.phrases == ["phase-change memory"] and plan.topic == "phase-change memory"
    assert phrase_matches(["A phase–change memory cell"], plan.phrases)
    assert not phrase_matches(["Phase converters using memory"], plan.phrases)
    assert not phrase_matches(["phase change", "memory"], plan.phrases)
    assert not phrase_matches(["phase change memoryless control"], plan.phrases)
    assert phrase_key("C++") != phrase_key("C") and not phrase_matches(["radar"], ["AR"])


def test_vocabulary_ambiguity_and_bounds(tmp_path):
    path = tmp_path / "subthemes.yaml"
    for themes in [
        [{"name": "optical links", "aliases": ["co-packaged optics"]}, {"name": "Co packaged optics"}],
        [{"name": "radar", "aliases": ["x" * 151]}],
        [{"name": "random", "preferred_sources": ["https://disallowed.example/"]}],
        [{"name": "valid", "questions": ["?"] * 6}],
    ]:
        path.write_text(yaml.safe_dump({"version": "1", "themes": themes}))
        with pytest.raises(ValueError):
            load_vocabulary(path)


def test_plan_and_original_phrases_survive_restart(tmp_path, approved, monkeypatch):
    directory = tmp_path / "sources"
    directory.mkdir()
    path = tmp_path / "ledger.db"
    # The alphabetically first source loses to the preferred source when there is just one page.
    for ident in ("a_directory", "z_directory"):
        src = approved.model_dump(mode="json") | {
            "id": ident,
            "listing_format": "company_directory_feed",
            "url": f"https://{ident[0]}.example/list",
            "domains": [f"{ident[0]}.example"],
        }
        (directory / f"{ident}.yaml").write_text(yaml.safe_dump(src))
    vocab = directory.parent / "subthemes.yaml"

    def configure(alias, preferred):
        vocab.write_text(
            yaml.safe_dump(
                {
                    "version": "1",
                    "themes": [
                        {
                            "name": "optical interconnects",
                            "aliases": [alias],
                            "preferred_sources": [preferred],
                            "questions": ["What link speed was measured?"],
                        }
                    ],
                }
            )
        )

    configure("co-packaged optics", "z_directory")
    xml = b"""<rss><channel>
    <item><title>Example Photonics</title><category>co-packaged optics</category></item>
    <item><title>Example Lighting</title><category>packaged consumer lamps and optics</category></item>
    </channel></rss>"""
    gets = []

    def fetch(source, url, **_):
        gets.append(url)
        return Fetch(
            url, url, datetime.now(UTC), "ok", Response(200, {"content-type": "application/rss+xml"}, xml)
        )

    monkeypatch.setattr(collection, "fetch", fetch)
    monkeypatch.setattr(runner, "search_leads", lambda *_: pytest.fail("private topic reached search"))
    server = Server()
    job = server.claim["result"]["job"]["job"]
    job.update(
        kind="discovery", company_id=None, query="private request text", subtheme="optical interconnects"
    )
    job["limits"]["max_pages"] = 1

    def run():
        with server.client() as client:
            assert runner.run_once(client, directory, cache_path=path) == "partial"

    run()

    def batch():
        return next(r for r in server.requests if r["op"] == "commit_batch" and r["snapshots"])

    initial = batch()
    assert gets == ["https://z.example/list"]
    assert [c["value"]["text"] for c in initial["candidate_claims"] if c["field_path"] == "name"] == [
        "Example Photonics"
    ]
    assert initial["qualification_assessments"][0]["dimensions"]["subtheme_relevance"]["state"] == "review"
    with sqlite3.connect(path) as db:
        plan = server.plans[job["job_id"]]
        assert plan["evidence_questions"][-1] == "What link speed was measured?" and plan["page_limit"] == 1
        assert plan["phrases"] == ["optical interconnects", "co-packaged optics"]
        stored = json.loads(
            db.execute(
                "select listing_fields from collection_attempts where snapshot_id is not null"
            ).fetchone()[0]
        )
        assert stored["planned_phrases"] == plan["phrases"]
    # The lease was lost after the evidence commit. Recompute the same batch from the cached observation.
    configure("consumer lamps", "a_directory")
    server.requests.clear()
    run()
    replay = batch()
    assert (
        replay["idempotency_key"] == initial["idempotency_key"]
        and replay["output_hash"] == initial["output_hash"]
    )
    assert gets == ["https://z.example/list"]
    # Source policy can be revoked after planning. The old pinned plan must not reopen that target.
    target = directory / "z_directory.yaml"
    src = yaml.safe_load(target.read_text())
    target.write_text(yaml.safe_dump(src | {"terms_decision": "denied"}))
    server.requests.clear()
    run()
    assert gets == ["https://z.example/list"]
    assert any("configuration changed" in gap for gap in server.requests[-1]["missing_work"])


def test_persisted_legacy_observation_keeps_its_original_partial_word_match(tmp_path, approved, monkeypatch):
    directory = tmp_path / "sources"
    directory.mkdir()
    (directory / "entry.yaml").write_text(yaml.safe_dump(approved.model_dump(mode="json")))
    srv = Server()
    job = srv.claim["result"]["job"]["job"]
    job.update(kind="discovery", company_id=None, subtheme="optical spectroscopy")
    # A prior release finished source planning and collected a page for this job.
    job["completed_steps"] = [
        {
            "step_key": f"source_plan:{job['job_id']}:v1",
            "status": "completed",
            "input_hash": "1" * 64,
            "policy_version": "registry-v1",
            "schema_version": "1.0",
            "output_hash": "2" * 64,
        }
    ]
    from pathlib import Path

    fixture = (Path(__file__).parent / "fixtures/fsid-directory.html").read_bytes()

    def fetch(source, url, **limits):
        return Fetch(url, url, datetime.now(UTC), "ok", Response(200, {"content-type": "text/html"}, fixture))

    monkeypatch.setattr(collection, "fetch", fetch)

    def run():
        with srv.client() as client:
            runner.run_once(client, directory, cache_path=tmp_path / "old.db")
        return next(r for r in srv.requests if r["op"] == "commit_batch" and r["snapshots"])

    original = run()
    assert original["candidate_claims"]  # "optical" alone matched on the v4 screen.
    srv.requests.clear()
    job["completed_steps"] = []
    monkeypatch.setattr(collection, "fetch", lambda *_a, **_k: pytest.fail("replay performed another GET"))
    replay = run()
    assert (
        replay["output_hash"] == original["output_hash"]
        and replay["idempotency_key"] == original["idempotency_key"]
    )


def test_synonyms_flag_technology_for_review_and_never_confirm_qualification(tmp_path):
    from uuid import uuid4

    from scout_worker.contracts import ExistingEvidence
    from scout_worker.qualification.company import assessment
    from test_company_research import leased

    job = leased()
    (tmp_path / "subthemes.yaml").write_text(
        yaml.safe_dump(
            {"version": "x", "themes": [{"name": "optical interconnects", "aliases": ["co-packaged optics"]}]}
        )
    )
    plan = draft_plan(job, {}, tmp_path / "subthemes.yaml")

    def cited(field, text, status):
        return ExistingEvidence(
            claim_id=str(uuid4()),
            subject_id=job.company_id,
            subject_type="company",
            field_path=field,
            **({"topic_sector": job.sector} if field == "subtheme.relevance" and job.sector else {}),
            value={"kind": "text", "text": text},
            status=status,
            valid_from=None,
            snapshot_id=str(uuid4()),
        )

    desc = cited(
        "company.description", "Our first product integrates co-packaged optics.", "excerpt_grounded"
    )
    alias_review = cited("subtheme.relevance", "co-packaged optics", "analyst_confirmed")
    result = assessment(job, [desc, alias_review], plan=plan).dimensions.subtheme_relevance
    assert result.state == "review" and result.evidence_claim_keys == [desc.claim_id]
    exact_review = cited("subtheme.relevance", "optical interconnects", "analyst_confirmed")
    assert assessment(job, [exact_review], plan=plan).dimensions.subtheme_relevance.state == "pass"


def test_replacement_laptop_reads_saved_plan_before_local_vocabulary(tmp_path):
    source_dir = tmp_path / "sources"
    source_dir.mkdir()
    (tmp_path / "subthemes.yaml").write_text("themes: [broken")
    server = Server()
    job = server.claim["result"]["job"]["job"]
    job.update(kind="discovery", company_id=None, subtheme="optical interconnects")
    original = draft_plan(as_job(**job), {}, tmp_path / "missing-vocabulary.yaml")
    server.plans[job["job_id"]] = original.model_dump()
    with server.client() as client:
        state = runner.run_once(client, source_dir, cache_path=tmp_path / "replacement.sqlite3")
    assert state == "partial"
    reads = [r for r in server.requests if r["op"] == "discovery_plan"]
    assert len(reads) == 1 and "plan" not in reads[0]
    assert server.requests[-1]["missing_work"] == ["No policy-approved source enabled"]


def test_sector_fills_an_empty_request_frame_without_displacing_specific_keywords(tmp_path):
    vocabulary = tmp_path / "missing.yaml"
    for query in ("Find India-based startups", "Show me companies in India.", "Find seed-stage startups"):
        job = as_job(subtheme=None, sector="photonics", query=query)
        assert draft_plan(job, {}, vocabulary).phrases == ["photonics"]
    job = as_job(subtheme=None, sector="photonics", query="Find optical switching startups in India")
    assert draft_plan(job, {}, vocabulary).phrases == ["optical switching"]


def test_unsupported_or_restricted_feeds_stay_out_of_discovery_plans(tmp_path, approved):
    base = approved.model_dump() | {"listing_format": "rss_atom"}
    entries = [
        approved.model_validate(base | {"id": "manual", "family": "founder_provided"}),
        approved.model_validate(base | {"id": "custom", "family": "unknown_family"}),
        approved.model_validate(base | {"id": "redacted", "permitted_retention": "metadata_only"}),
        approved.model_validate(base | {"id": "valid_feed", "permitted_retention": "listing_fields_only"}),
    ]
    job = as_job(kind="discovery")
    plan = draft_plan(job, {s.id: s for s in entries}, tmp_path / "missing.yaml")
    assert [target.source_id for target in plan.source_targets] == ["valid_feed"]
