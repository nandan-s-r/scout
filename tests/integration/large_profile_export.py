"""Exercise a 405-claim download and benchmark freeze through a local Auth/Edge stack."""

from functools import partial
from http.server import ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import tempfile
from threading import Thread
from uuid import uuid4

from browser_stack import StaticHandler
from local_stack import API, ROOT, initialize, request, settings
from local import DB_CONTAINER


def main():
    config = settings()
    web = ROOT / "apps/web"
    with tempfile.TemporaryDirectory(prefix="scout-large-export-") as temp:
        state = Path(temp)
        account = initialize(state, config, authored_fixtures=True)
        token = request(
            "/auth/v1/token?grant_type=password",
            {k: account[k] for k in ("email", "password")},
            config["PUBLISHABLE_KEY"],
        )
        company = str(uuid4())
        seed = Path(__file__).with_name("large_profile_export.sql").read_text()
        job = subprocess.check_output(
            [
                "docker",
                "exec",
                "-i",
                DB_CONTAINER,
                "psql",
                "-XqAt",
                "-1",
                "-v",
                "ON_ERROR_STOP=1",
                "-U",
                "postgres",
                "-v",
                "ws=" + account["workspace_id"],
                "-v",
                "actor=" + token["user"]["id"],
                "-v",
                "company=" + company,
            ],
            input=seed,
            text=True,
        ).strip()
        manifest = state / "manifest.csv"
        manifest.write_text(
            "entity_key,name,source_url,source_date\nfixture,Large export fixture,https://example.invalid/evidence,2026-11-27\n"
        )
        sample = state / "sample"
        subprocess.run(
            [
                "python3",
                str(ROOT / "scripts/benchmark.py"),
                "export",
                "--job",
                job,
                "--manifest",
                str(manifest),
                "--out",
                str(sample),
                "--local-state",
                str(state),
            ],
            check=True,
            stdout=subprocess.DEVNULL,
        )
        packet = json.loads((sample / "review_packet.json").read_text())
        assert len({c["claim_id"] for c in packet["claims"]}) == 405
        oldest = next(c for c in packet["claims"] if c["field"] == "fixture.fact.1")
        assert (
            oldest["event_date"] == "2026-08-01"
            and oldest["valid_from"] == "2026-09-01"
        )
        assert oldest["citations"][0]["published_at"].startswith("2026-11-27")
        restricted = next(c for c in packet["claims"] if c["field"] == "fixture.fact.2")
        assert (
            restricted["value"] is None
            and restricted["event_date"] is None
            and restricted["citations"][0]["quote"] is None
        )
        assets = state / "assets"
        env = dict(
            os.environ,
            VITE_SUPABASE_URL=API,
            VITE_SUPABASE_PUBLISHABLE_KEY=config["PUBLISHABLE_KEY"],
        )
        subprocess.run(
            ["npm", "run", "build", "--", "--outDir", str(assets)],
            cwd=web,
            env=env,
            check=True,
            stdout=subprocess.DEVNULL,
        )
        with ThreadingHTTPServer(
            ("127.0.0.1", 0), partial(StaticHandler, directory=assets)
        ) as server:
            thread = Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                subprocess.run(
                    ["npm", "run", "test:browser", "--", "tests/large-export.spec.ts"],
                    cwd=web,
                    env=dict(
                        env,
                        SCOUT_WEB_URL=f"http://127.0.0.1:{server.server_port}",
                        SCOUT_EXPORT_TEST_COMPANY=company,
                        SCOUT_LOCAL_LOGIN=str(state / "login.json"),
                    ),
                    check=True,
                )
            finally:
                server.shutdown()
                thread.join()
        print("Complete benchmark and Chromium download passed for all 405 claims.")


if __name__ == "__main__":
    main()
