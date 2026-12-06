"""Rehearse the installed Windows worker on synthetic fixtures and a loopback control endpoint."""

from contextlib import ExitStack
from datetime import UTC, datetime
from http.server import BaseHTTPRequestHandler, HTTPServer
from ipaddress import ip_address
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Thread

from scout_worker.collectors.registry import load_sources
from scout_worker.retrieval.cache import Cache
from scout_worker.retrieval.http_fetch import Fetch, request

ROOT = Path(__file__).resolve().parents[2]
SOURCES = ROOT / "config/sources"
SOURCE = "pib_national_startup_awards_2026"


def fixture(name):
    path = ROOT / f"packages/contracts/fixtures/valid/wc_{name}.json"
    return json.loads(path.read_bytes())["data"]


def main():
    if sys.platform != "win32" or sys.maxsize <= 2**32:
        raise SystemExit("Use a 64-bit Windows worker environment.")
    token = "fixture-local-windows-worker"
    requests = []
    claim = fixture("claim_response_job")
    job = claim["result"]["job"]["job"]
    # This particular lease checks the control protocol without collecting any public sources.
    assert job["kind"] == "company_research" and not job.get("company_context")

    html = (ROOT / "worker/tests/fixtures/company-profile.html").read_bytes()

    class Control(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path != "/fixture":
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(html)))
            self.end_headers()
            self.wfile.write(html)

        def do_POST(self):
            if self.path != "/worker-control" or self.headers.get("Authorization") != "Bearer " + token:
                self.send_error(403)
                return
            data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            requests.append(data)
            op = data["op"]
            if op == "claim":
                response = claim
            elif op == "commit_batch":
                response = fixture("commit_batch_response")
                response["result"].update(accepted_claims=[], snapshot_ids=[])
            else:
                response = fixture("heartbeat_response")
                response.update(op=op, result={"kind": op})
            body = json.dumps(response).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass

    with (
        TemporaryDirectory(prefix="Scout QA # % é ") as scratch,
        HTTPServer(("127.0.0.1", 0), Control) as server,
        ExitStack() as cleanup,
    ):
        cache_path = Path(scratch) / "observations.sqlite3"
        source = load_sources(SOURCES)[SOURCE]
        cache = Cache(cache_path)
        now = datetime.now(UTC)
        state, _ = cache.reserve_collection("fixture", source, now, job_id="fixture", page_limit=1, allow_new=True)
        assert state == "reserved"
        server_thread = Thread(target=server.serve_forever, daemon=True)
        server_thread.start()
        cleanup.callback(server.shutdown)
        origin = f"http://127.0.0.1:{server.server_port}"
        response = request(origin + "/fixture", ip_address("127.0.0.1"), 5)
        assert response.status == 200 and response.body == html
        snapshot = cache.record(source, Fetch(source.url, source.url, now, "ok", response), attempt_key="fixture")
        entry = Cache(cache_path).get(snapshot)
        assert entry and entry.extraction_status == "extracted" and entry.extracted_chars > 0
        assert entry.body is None and entry.body_state == "metadata_only"

        env = dict(os.environ, SCOUT_WORKER_TOKEN=token, SCOUT_CONTROL_URL=origin + "/worker-control")

        def worker(*args):
            command = [sys.executable, "-m", "scout_worker", *args, "--sources", str(SOURCES), "--cache", str(cache_path)]
            return subprocess.check_output(command, env=env, cwd=ROOT, text=True, timeout=90)

        doctor = json.loads(worker("doctor"))
        assert not doctor["errors"] and source.id in doctor["enabled_listing_sources"]
        diagnostics = json.loads(worker("export-local-diagnostics"))
        assert not diagnostics["errors"] and diagnostics["enabled_listing_count"] > 0
        assert token not in json.dumps(diagnostics)
        assert json.loads(worker("check-source", SOURCE))["status"] == "cooldown"
        assert worker("run", "--once").strip() == "partial"
        ops = [item["op"] for item in requests]
        assert ops == ["claim", "heartbeat", "checkpoint", "commit_batch", "checkpoint", "complete"], ops
        assert requests[0]["source_catalog"] and requests[-1]["outcome"] == "partial"
        assert requests[-1]["missing_work"] == ["Company context or mandate missing from the lease"]
        summary = {key: doctor[key] for key in ("python", "architecture", "sqlite", "curl_tls")}
        summary.update(adapters=diagnostics["enabled_listing_count"], control_requests=ops, fixture_outcome="partial")
        print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
