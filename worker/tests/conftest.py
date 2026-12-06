from pathlib import Path

import pytest
from scout_worker.collectors.registry import load_sources

ROOT = Path(__file__).resolve().parents[2]


@pytest.fixture
def sources():
    return load_sources(ROOT / "config/sources")


@pytest.fixture
def approved(sources):
    source = sources["fsid_iisc_incubatees"]
    return source.model_validate(
        source.model_dump()
        | {
            "url": "https://source.example/list",
            "domains": ("source.example",),
            "allowed_paths": ("/list", "/next"),
            "enabled": True,
            "terms_decision": "allowed",
            "robots_decision": "allowed",
            "permitted_retention": "body_allowed",
        }
    )


@pytest.fixture(autouse=True)
def block_native_network(monkeypatch):
    # pytest-socket handles Python sockets. libcurl also has a native transport.
    import pycurl

    def offline(*args, **kwargs):
        pytest.fail("Native network disabled in worker tests")

    monkeypatch.setattr(pycurl, "Curl", offline)
