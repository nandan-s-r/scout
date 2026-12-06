"""Exercise private memo creation, retried/concurrent edits and historical reads via local Auth and Edge."""

from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import json
from pathlib import Path
import subprocess
import tempfile
import urllib.error
import urllib.request
from uuid import uuid4

from local_stack import API, initialize, request, settings
from local import DB_CONTAINER


def main():
    config = settings()
    with tempfile.TemporaryDirectory(prefix="scout-memos-") as temp:
        account = initialize(Path(temp), config, authored_fixtures=True)
        key = config["PUBLISHABLE_KEY"]
        session = request(
            "/auth/v1/token?grant_type=password",
            {k: account[k] for k in ("email", "password")},
            key,
        )
        headers = {
            "authorization": "Bearer " + session["access_token"],
            "apikey": key,
            "x-workspace-id": account["workspace_id"],
            "content-type": "application/json",
        }

        def edge(fn, body):
            req = urllib.request.Request(
                API + "/functions/v1/" + fn,
                headers=headers,
                data=json.dumps(body).encode(),
            )
            try:
                with urllib.request.urlopen(req, timeout=30) as response:
                    return response.status, json.load(response)
            except urllib.error.HTTPError as error:
                return error.code, json.load(error)

        # This synthetic workspace explicitly permits retaining its fixture citation.
        subprocess.run(
            [
                "docker",
                "exec",
                "-i",
                DB_CONTAINER,
                "psql",
                "-U",
                "postgres",
                "-Xq",
                "-v",
                "ON_ERROR_STOP=1",
                "-v",
                "ws=" + account["workspace_id"],
            ],
            text=True,
            check=True,
            input="""insert into public.sources(workspace_id,id,url,source_family,access_method,config)
                         values(:'ws','analyst_citation','https://memo.example','fixture','http_text',
                           '{"permitted_retention":"body_allowed"}');""",
        )
        status, company = edge(
            "analyst-mutate",
            {
                "op": "create_company_from_source",
                "submission_key": str(uuid4()),
                "field": "name",
                "value": "Memo fixture",
                "quote": "Memo fixture is the registered name.",
                "source_url": "https://memo.example/company",
                "observed_at": datetime.now(timezone.utc).isoformat(),
                "source_role": "first_party",
                "visibility": "team",
                "reason": "The source names this company.",
            },
        )
        assert status == 200, company

        def memo(body):
            return edge("company-memos", {"company_id": company["company_id"], **body})

        status, choices = memo({"op": "evidence", "query": "name"})
        assert status == 200 and len(choices["facts"]) == 1, choices
        cid = choices["facts"][0]["claim_id"]
        first = {
            "op": "save",
            "memo_id": str(uuid4()),
            "title": "Investment memo",
            "sections": {"company_product": f"Consider [[{cid}]]."},
            "claim_ids": [cid],
            "expected_version": 0,
            "idempotency_key": str(uuid4()),
        }
        with ThreadPoolExecutor(max_workers=2) as pool:
            same = list(pool.map(memo, [first, first]))
        assert [s for s, _ in same] == [200, 200], same
        assert all(
            b["memo"]["version"] == 1 and b["memo"]["facts"] == choices["facts"]
            for _, b in same
        )
        edits = [
            {
                **first,
                "idempotency_key": str(uuid4()),
                "expected_version": 1,
                "title": "Revision " + str(n),
            }
            for n in (1, 2)
        ]
        with ThreadPoolExecutor(max_workers=2) as pool:
            competing = list(pool.map(memo, edits))
        assert sorted(s for s, _ in competing) == [200, 409], competing
        assert (
            next(b for s, b in competing if s == 409)["error"]["code"]
            == "idempotency_conflict"
        )
        status, history = memo(
            {"op": "open", "memo_id": first["memo_id"], "version": 1}
        )
        assert status == 200 and history["memo"]["title"] == "Investment memo"
        assert [r["version"] for r in history["history"]] == [2, 1]
        assert (
            memo(
                {
                    **first,
                    "claim_ids": [],
                    "idempotency_key": str(uuid4()),
                    "expected_version": 2,
                }
            )[0]
            == 400
        )
        status, listed = memo({"op": "list"})
        assert status == 200 and [(m["id"], m["version"]) for m in listed["memos"]] == [
            (first["memo_id"], 2)
        ]
    print(
        "Private memo Auth/Edge evidence, concurrent saves, replay, history and citation validation passed."
    )


if __name__ == "__main__":
    main()
