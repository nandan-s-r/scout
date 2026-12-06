"""Smoke-test the local Auth, Edge runtime, PostgREST, Python worker and analyst workflow."""

import json
import os
import secrets
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import uuid

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from local import API, initialize, request, settings


def main(state):
    config = settings()
    state.mkdir(mode=0o700, parents=True, exist_ok=True)
    fresh_workspace = not (state / "login.json").exists()
    data = initialize(state, config, authored_fixtures=True)
    key = config["PUBLISHABLE_KEY"]
    ws = data["workspace_id"]
    session = request(
        "/auth/v1/token?grant_type=password",
        {k: data[k] for k in ("email", "password")},
        key,
    )
    user_token = session["access_token"]
    headers = {
        "apikey": key,
        "authorization": f"Bearer {user_token}",
        "x-workspace-id": ws,
        "content-type": "application/json",
    }

    def call(path, payload=None, *, token=user_token):
        req = urllib.request.Request(
            API + path,
            headers=headers | {"authorization": f"Bearer {token}"},
            data=json.dumps(payload).encode() if payload else None,
        )
        try:
            with urllib.request.urlopen(req, timeout=40) as resp:
                return json.load(resp)
        except urllib.error.HTTPError as exc:
            raise RuntimeError(
                f"{path} returned {exc.code}: {exc.read()[:400]!r}"
            ) from None

    def edge(name, payload):
        return call("/functions/v1/" + name, payload)

    def rows(table, query, *, token=user_token):
        return call(f"/rest/v1/{table}?workspace_id=eq.{ws}&{query}", token=token)

    def submit(topic):
        return edge(
            "research-submit",
            {
                "schema_version": "1.0",
                "request_type": "live_discovery",
                "query": topic,
                "sector": "photonics",
                "subtheme": topic,
                "depth": "quick_screen",
                "idempotency_key": str(uuid.uuid4()),
            },
        )

    job = submit("optical interconnects")["job_id"]
    if fresh_workspace:
        assert rows("worker_presence", "select=presence") == [{"presence": "Never connected"}]
        assert rows("research_jobs", f"id=eq.{job}&select=state") == [{"state": "queued"}]
    env = dict(
        os.environ,
        SCOUT_WORKER_TOKEN=data["worker_token"],
        SCOUT_FIXTURE_FAST_REFRESH="1",
        SCOUT_CONTROL_URL=API + "/functions/v1/worker-control",
    )
    with tempfile.TemporaryDirectory() as source_dir:
        subprocess.run(
            [
                str(ROOT / "worker/.venv/bin/python"),
                str(ROOT / "tests/integration/fixture_worker.py"),
                source_dir,
            ],
            cwd=ROOT,
            env=env,
            check=True,
        )
    assert rows("worker_presence", "presence=eq.Recent%20heartbeat&select=id")
    assert rows("research_jobs", f"id=eq.{job}&select=state") == [{"state": "partial"}]
    saved_plan, = rows("discovery_plans", f"job_id=eq.{job}&select=plan")
    plan = saved_plan["plan"]
    assert plan["topic"] == "optical interconnects" and "optical interconnects" in plan["phrases"]
    assert [source["source_id"] for source in plan["source_targets"]] == ["fsid_iisc_incubatees"]
    job_config, = rows("research_jobs", f"id=eq.{job}&select=limits")
    assert plan["evidence_questions"] and 0 < plan["page_limit"] <= job_config["limits"]["max_pages"]
    claims = rows(
        "claims",
        f"job_id=eq.{job}&field_path=eq.product.description&select=id,subject_id,value",
    )
    assert len(claims) == 1, claims
    claim = claims[0]
    company = claim["subject_id"]
    assert rows("companies", f"id=eq.{company}&select=display_name") == [
        {"display_name": "Example Optics"}
    ]
    supports = rows(
        "claim_support", f"claim_id=eq.{claim['id']}&select=quote,snapshot_id"
    )
    assert supports and claim["value"]["text"] in supports[0]["quote"]
    snapshots = rows(
        "source_snapshots", "id=eq." + supports[0]["snapshot_id"] + "&select=excerpt"
    )
    assert supports[0]["quote"] in snapshots[0]["excerpt"]
    registry = rows(
        "sources",
        "id=eq.fsid_iisc_incubatees&select=readiness,permitted_retention,last_attempt_at,last_success_at,error_state",
    )
    assert len(registry) == 1 and registry[0]["readiness"] == "ready"
    assert (
        registry[0]["permitted_retention"] == "body_allowed"
        and registry[0]["error_state"] is None
    )
    assert (
        registry[0]["last_attempt_at"]
        and registry[0]["last_attempt_at"] == registry[0]["last_success_at"]
    )
    children = rows(
        "research_jobs", f"parent_job_id=eq.{job}&select=id,company_id,state"
    )
    assert (
        len(children) == 1
        and children[0]["company_id"] == company
        and children[0]["state"] == "queued"
    )
    with tempfile.TemporaryDirectory() as source_dir:
        subprocess.run(
            [
                str(ROOT / "worker/.venv/bin/python"),
                str(ROOT / "tests/integration/fixture_worker.py"),
                source_dir,
                "company",
            ],
            cwd=ROOT,
            env=env,
            check=True,
        )
    assessments = rows(
        "qualification_assessments",
        "job_id=eq." + children[0]["id"] + "&select=dimensions",
    )
    assert len(assessments) == 1 and len(assessments[0]["dimensions"]) == 6
    edge(
        "analyst-mutate",
        {
            "op": "review_claim",
            "claim_id": claim["id"],
            "status": "analyst_confirmed",
            "reason": "Checked against the integration source excerpt",
        },
    )
    assert rows("claims", f"id=eq.{claim['id']}&select=status") == [
        {"status": "analyst_confirmed"}
    ]
    edge(
        "analyst-mutate",
        {
            "op": "add_note",
            "company_id": company,
            "body": "Follow up on optical testing.",
            "visibility": "private",
        },
    )
    assert rows("analyst_notes", f"subject_id=eq.{company}&select=body")
    founders = rows(
        "claims",
        f"job_id=eq.{children[0]['id']}&field_path=eq.team.reported_founder&select=id",
    )
    person = edge(
        "analyst-mutate", {"op": "confirm_founder", "claim_id": founders[0]["id"]}
    )["person_id"]
    role = rows(
        "company_person_roles",
        f"person_id=eq.{person}&company_id=eq.{company}&select=id",
    )[0]["id"]
    professional = {
        "op": "record_professional",
        "person_id": person,
        "role_id": role,
        "category": "company_inbox",
        "detail": "research@example.invalid",
        "quote": "Research correspondence: research@example.invalid",
        "source_url": "https://optics.example/contact",
        "source_role": "first_party",
        "observed_at": "2026-01-12T12:00:00Z",
        "reason": "Company contact page identifies the research inbox.",
        "idempotency_key": str(uuid.uuid4()),
    }
    receipt = edge("analyst-mutate", professional)
    assert edge("analyst-mutate", professional)["replayed"]
    timeline = rows(
        "professional_timeline",
        f"id=eq.{receipt['id']}&select=category,detail,person_id",
    )
    assert timeline == [
        {
            "category": "company_inbox",
            "detail": "research@example.invalid",
            "person_id": person,
        }
    ]
    sender = edge(
        "analyst-mutate",
        {
            "op": "save_sender",
            "sender_name": "Development Analyst",
            "title": "Analyst",
            "signature": "Development Analyst",
        },
    )["id"]
    draft = edge(
        "draft-request",
        {
            "schema_version": "1.0",
            "recipient_person_id": person,
            "goal": "Would you be available to discuss your optical testing?",
            "format": "email",
            "evidence_claim_ids": [claim["id"]],
            "sender_profile_id": sender,
            "idempotency_key": str(uuid.uuid4()),
        },
    )
    subprocess.run(
        [
            str(ROOT / "worker/.venv/bin/scout-worker"),
            "run",
            "--once",
            "--sources",
            str(ROOT / "config/sources"),
        ],
        cwd=ROOT,
        env=env,
        check=True,
    )
    revision = rows(
        "draft_revisions",
        f"draft_id=eq.{draft['draft_id']}&select=body,evidence_claim_ids,revision",
    )
    assert len(revision) == 1 and revision[0]["evidence_claim_ids"] == [claim["id"]]
    assert claim["value"]["text"] in revision[0]["body"]
    exported = edge(
        "research-export",
        {"kind": "draft", "draft_id": draft["draft_id"], "revision": 1},
    )
    assert exported["body"] == revision[0]["body"]
    record = edge("research-export", {"kind": "profile", "company_id": company})
    assert record["company"]["id"] == company and any(
        f["citations"] for f in record["claims"]
    )
    tabular = edge("research-export", {"kind": "companies", "company_ids": [company]})
    assert (
        len(tabular) == 1
        and tabular[0]["name"] == "Example Optics"
        and tabular[0]["status"]
    )
    edge(
        "analyst-mutate",
        {"op": "review_draft", "draft_id": draft["draft_id"], "expected_revision": 1},
    )
    assert rows("drafts", f"id=eq.{draft['draft_id']}&select=state") == [
        {"state": "reviewed"}
    ]
    edge(
        "analyst-mutate",
        {
            "op": "review_claim",
            "claim_id": claim["id"],
            "status": "disputed",
            "reason": "A source correction needs review",
        },
    )
    assert rows("drafts", f"id=eq.{draft['draft_id']}&select=state") == [
        {"state": "review_required"}
    ]
    # Provision a separate viewer account through local Auth and keep its original JWT
    # across revocation, as an already signed-in browser would.
    login = {
        "email": f"viewer-{uuid.uuid4().hex}@scout.invalid",
        "password": secrets.token_urlsafe(24),
    }
    viewer = request(
        "/auth/v1/admin/users",
        {**login, "email_confirm": True},
        config["SERVICE_ROLE_KEY"],
    )
    viewer_token = request("/auth/v1/token?grant_type=password", login, key)[
        "access_token"
    ]
    member = {"op": "set_member", "member_id": viewer["id"], "role": "viewer"}
    edge("membership-admin", {**member, "status": "active"})
    query = f"id=eq.{company}&select=display_name"
    assert rows("companies", query, token=viewer_token) == [
        {"display_name": "Example Optics"}
    ]
    assert rows(
        "claim_support", f"claim_id=eq.{claim['id']}&select=quote", token=viewer_token
    )
    assert (
        rows(
            "analyst_notes", f"subject_id=eq.{company}&select=body", token=viewer_token
        )
        == []
    )
    edge("membership-admin", {**member, "status": "revoked"})
    assert rows("companies", query, token=viewer_token) == []
    assert rows("companies", query) == [{"display_name": "Example Optics"}]
    # A second actual observation should keep the same company and the same research cycle.
    time.sleep(1)  # Let the authored fixture's interval elapse before requesting a new observation.
    refreshed = submit("optical interconnects")["job_id"]
    with tempfile.TemporaryDirectory() as source_dir:
        subprocess.run(
            [
                str(ROOT / "worker/.venv/bin/python"),
                str(ROOT / "tests/integration/fixture_worker.py"),
                source_dir,
            ],
            cwd=ROOT,
            env=env,
            check=True,
        )
    second = rows(
        "research_jobs",
        f"parent_job_id=eq.{refreshed}&select=id,company_id,research_cycle_id",
    )
    repeat_screen = rows(
        "qualification_assessments", f"job_id=eq.{refreshed}&select=company_id"
    )
    assert repeat_screen == [{"company_id": company}], repeat_screen
    first = rows("research_jobs", f"parent_job_id=eq.{job}&select=research_cycle_id")
    assert len(second) == 1 and second[0]["company_id"] == company
    assert second[0]["research_cycle_id"] == first[0]["research_cycle_id"]
    edge("research-cancel", {"job_id": refreshed})
    assert rows("research_jobs", f"id=eq.{second[0]['id']}&select=state") == [
        {"state": "cancelled"}
    ]
    cancelled = submit("cancel smoke check")["job_id"]
    edge("research-cancel", {"job_id": cancelled})
    assert rows("research_jobs", f"id=eq.{cancelled}&select=state") == [
        {"state": "cancelled"}
    ]
    print(
        "Local stack passed: sign-in, submit, worker, cited company, analyst review, note, cited draft, correction, refresh and cancellation."
    )


if __name__ == "__main__":
    if len(sys.argv) == 2:
        main(Path(sys.argv[1]))
    else:
        with tempfile.TemporaryDirectory(prefix="scout-smoke-") as temp:
            main(Path(temp))
