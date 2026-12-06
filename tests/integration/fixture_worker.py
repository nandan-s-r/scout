"""Exercise the worker CLI with a synthetic source response and real control HTTP."""

import os
import sys
import time
from datetime import UTC, datetime
from pathlib import Path
from unittest.mock import patch

import yaml
from scout_worker.cli import main
from scout_worker.control_client import ControlClient
from scout_worker.retrieval.http_fetch import Fetch, Response

root = Path(__file__).resolve().parents[2]
state = Path(sys.argv[1])
mode = sys.argv[2:]
company_research = mode == ["company"]
config = state / "sources"
config.mkdir(exist_ok=True)
source = yaml.safe_load((root / "config/sources/fsid_iisc_incubatees.yaml").read_text())
if company_research:
    url = "https://optics.example/"
    source.update(id="example_optics", domains=["optics.example"], family="company_site", allowed_paths=["/"])
    fixture = "company-profile.html"
else:
    url = "https://source.example/list"
    source.update(domains=["source.example"], allowed_paths=["/list"])
    fixture = "fsid-directory.html"
source.update(
    url=url,
    terms_decision="allowed",
    robots_decision="allowed",
    permitted_retention="body_allowed",
    enabled=True,
    terms_notes="Authored integration fixture, no source network access.",
)
# The Auth/browser walkthrough exercises two real observation times within one run.
# This script only connects its source transport to the authored HTML below.
if os.environ.get("SCOUT_FIXTURE_FAST_REFRESH") == "1":
    source.update(fetch_interval_seconds=1, requests_per_minute=60)
(config / f"{source['id']}.yaml").write_text(yaml.safe_dump(source))
body = (root / "worker/tests/fixtures" / fixture).read_bytes()
observation = Fetch(url, url, datetime.now(UTC), "ok", Response(200, {"content-type": "text/html"}, body))
if sys.argv[2:] == ["policy_denied"]:
    observation = Fetch(url, url, datetime.now(UTC), "disallowed_by_policy", None)
observations = {url: observation}
if sys.argv[2:] == ["two_sources"]:
    feed_url = "https://directory.example/list"
    feed = source | dict(id="optics_directory", url=feed_url, domains=["directory.example"],
                         listing_format="company_directory_feed")
    (config / "optics_directory.yaml").write_text(yaml.safe_dump(feed))
    xml = b"<rss><channel><item><title>Example Quartz</title><category>Optical interconnects</category></item></channel></rss>"
    observations[feed_url] = Fetch(feed_url, feed_url, datetime.now(UTC), "ok", Response(200, {}, xml))
sys.argv = ["scout-worker", "--sources", os.fspath(config), "--cache", os.fspath(state / "cache.db")]
original_call = ControlClient.call
def call(client, request):
    if mode == ["concurrent"] and request.op == "reserve_usage":
        (state / "ready").touch()
        deadline = time.monotonic() + 15
        while not all((state.parent / node / "ready").exists() for node in ("laptop-a", "laptop-b")):
            if time.monotonic() > deadline:
                raise RuntimeError("Second worker did not reach its reservation")
            time.sleep(0.02)
    return original_call(client, request)

with patch.object(ControlClient, "call", call), patch("scout_worker.collection.fetch", side_effect=lambda source, url, **kwargs: observations[url]) as retrieve:
    main()
    if mode == ["concurrent"]:
        (state / "gets").write_text(str(retrieve.call_count))
    else:
        assert sorted(c.args[1] for c in retrieve.call_args_list) == sorted(observations)
