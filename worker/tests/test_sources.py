from pathlib import Path

import pytest
from scout_worker.collectors.incubator import parse_fsid
from scout_worker.collectors.registry import load_sources

FIXTURE = Path(__file__).parent / "fixtures/fsid.html"


def test_policy(sources, approved):
    pib = sources["pib_national_startup_awards_2026"]
    assert pib.permits(pib.url) and not pib.permits(pib.url.replace("2215334", "12345"))
    assert pib.permitted_retention == "listing_fields_only"
    for source in (sources["fsid_iisc_incubatees"], sources["siic_iit_kanpur"]):
        assert not source.enabled and not source.permits(source.url)
    for key in ["robots_decision", "terms_decision", "permitted_retention"]:
        unresolved = approved.model_validate(approved.model_dump() | {key: "unresolved"})
        assert not unresolved.enabled and not unresolved.permits(unresolved.url)


def test_duplicate_sources(tmp_path, sources):
    import yaml

    for filename in ["one", "two"]:
        (tmp_path / f"{filename}.yaml").write_text(
            yaml.safe_dump(next(iter(sources.values())).model_dump(mode="json"))
        )
    with pytest.raises(ValueError, match="Duplicate"):
        load_sources(tmp_path)


def test_incubator_fixture(sources):
    source = sources["fsid_iisc_incubatees"]
    result = parse_fsid(FIXTURE.read_bytes(), source.url)
    assert [r.name for r in result] == ["Example Optics", "Example Materials"]
    assert result[0].description == "Fixture optical sensor project."
    assert result[0].website == "https://optics.example/"
    assert result[1].website is result[1].description is None
    assert all(r.listing_url == source.url and r.source_id == source.id for r in result)
