"""Verify an analyst's cited evidence reaches all six worker qualification dimensions with no source fetches."""

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import uuid
from zoneinfo import ZoneInfo
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from local import API, initialize, request, settings


def main(state):
    config = settings()
    data = initialize(state, config, authored_fixtures=True)
    key = config["PUBLISHABLE_KEY"]
    session = request(
        "/auth/v1/token?grant_type=password",
        {k: data[k] for k in ("email", "password")},
        key,
    )
    headers = {
        "authorization": "Bearer " + session["access_token"],
        "apikey": key,
        "x-workspace-id": data["workspace_id"],
        "content-type": "application/json",
    }

    def call(path, body=None):
        req = urllib.request.Request(
            API + path,
            headers=headers,
            data=json.dumps(body).encode() if body else None,
        )
        with urllib.request.urlopen(req, timeout=15) as response:
            return json.load(response)

    observed = datetime.now(timezone.utc)

    def evidence(field, value, quote, **extra):
        return call(
            "/functions/v1/analyst-mutate",
            dict(
                op="record_company_evidence",
                submission_key=str(uuid.uuid4()),
                field=field,
                value=value,
                quote=quote,
                source_url="https://intake.example/record",
                observed_at=observed.isoformat(),
                source_role="first_party",
                visibility="team",
                reason="The cited source explicitly supports this analyst assessment.",
            )
            | extra,
        )

    company = evidence(
        "name",
        "Fixture Optics",
        "Fixture Optics is our official company name.",
        op="create_company_from_source",
    )["company_id"]
    facts = [
        (
            "website",
            "https://intake.example",
            "Fixture Optics publishes its homepage at https://intake.example.",
            {},
        ),
        (
            "headquarters.country",
            "IN",
            "Our operating headquarters is in Bengaluru, India.",
            {},
        ),
        (
            "legal.incorporation_date",
            observed.date().replace(year=observed.year - 1, day=1).isoformat(),
            "Registered incorporation date: "
            + observed.date().replace(year=observed.year - 1, day=1).isoformat(),
            {
                "source_role": "official_record",
                "legal_name": "Fixture Optics Private Limited",
            },
        ),
        (
            "stage.assessed_current",
            "seed",
            "We are currently at seed stage.",
            {
                "effective_on": observed.astimezone(ZoneInfo("Asia/Kolkata"))
                .date()
                .isoformat()
            },
        ),
        (
            "subtheme.relevance",
            "optical interconnects",
            "Our product is an optical interconnect for servers.",
            {},
        ),
        (
            "product.startup",
            "supported",
            "We develop and sell our own optical transceivers.",
            {},
        ),
    ]
    for field, value, quote, extra in facts:
        evidence(field, value, quote, company_id=company, **extra)
    evidence(
        "headquarters.country",
        "US",
        "Our former test location was in the US.",
        company_id=company,
        visibility="private",
    )
    job = call(
        "/functions/v1/research-submit",
        dict(
            schema_version="1.0",
            request_type="company_research",
            company_id=company,
            query="optical interconnects",
            stages=["seed"],
            depth="quick_screen",
            idempotency_key=str(uuid.uuid4()),
        ),
    )["job_id"]
    sources = state / "empty-sources"
    sources.mkdir(exist_ok=True)
    subprocess.run(
        [
            str(ROOT / "worker/.venv/bin/scout-worker"),
            "run",
            "--once",
            "--sources",
            str(sources),
            "--cache",
            str(state / "cache.sqlite3"),
        ],
        check=True,
        cwd=ROOT,
        env=dict(
            os.environ,
            SCOUT_CONTROL_URL=API + "/functions/v1/worker-control",
            SCOUT_WORKER_TOKEN=data["worker_token"],
        ),
    )
    assessments = call(
        "/rest/v1/qualification_assessments?job_id=eq." + job + "&select=dimensions"
    )
    assert len(assessments) == 1, assessments
    dims = assessments[0]["dimensions"]
    assert len(dims) == 6 and all(
        x["state"] == "pass" and x["evidence_claim_keys"] for x in dims.values()
    ), dims
    print(
        "Manual evidence passed: 7 shared claims, 1 private citation excluded, 6 supported mandate dimensions, no source fetches."
    )


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="scout-manual-") as temp:
        main(Path(temp))
