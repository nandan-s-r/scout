"""Exercise invite-only access with seven local Auth accounts and a nonmember."""

import json
from pathlib import Path
import secrets
import sys
import tempfile
import urllib.error
import urllib.request
import uuid

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from local import API, initialize, request, settings


def run():
    config = settings()
    key = config["PUBLISHABLE_KEY"]
    with tempfile.TemporaryDirectory(prefix="scout-access-") as temp:
        admin = initialize(Path(temp), config, authored_fixtures=True)
    workspace = admin["workspace_id"]

    def login(credentials):
        return request(
            "/auth/v1/token?grant_type=password",
            {k: credentials[k] for k in ("email", "password")},
            key,
        )["access_token"]

    def http(path, token=None, body=None, accept="application/json"):
        headers = {
            "apikey": key,
            "x-workspace-id": workspace,
            "accept": accept,
            "content-type": "application/json",
        }
        if token:
            headers["authorization"] = "Bearer " + token
        req = urllib.request.Request(
            API + path,
            headers=headers,
            data=json.dumps(body).encode() if body is not None else None,
        )
        try:
            with urllib.request.urlopen(req, timeout=20) as resp:
                return resp.status, resp.read().decode()
        except urllib.error.HTTPError as exc:
            return exc.code, exc.read().decode()

    def endpoint(name, token, body, expected=200):
        status, raw = http("/functions/v1/" + name, token, body)
        assert status == expected, (name, status, expected, raw[:200])
        return json.loads(raw)

    admin_token = login(admin)
    # A publishable key identifies the project. Only the signed-in user's session authorizes an operation.
    for name in (
        "research-submit",
        "research-cancel",
        "analyst-mutate",
        "draft-request",
        "membership-admin",
        "research-export",
    ):
        endpoint(name, None, {}, 401)
        endpoint(name, key, {}, 401)
        invalid = endpoint(name, admin_token, {}, 400)
        assert invalid["error"]["code"] == "invalid_contract", name
    members = []
    for number in range(1, 8):
        actor = {
            "email": f"reader-{number}-{uuid.uuid4().hex}@scout.invalid",
            "password": secrets.token_urlsafe(24),
        }
        identity = request(
            "/auth/v1/admin/users",
            {**actor, "email_confirm": True},
            config["SERVICE_ROLE_KEY"],
        )["id"]
        if number < 7:
            role = "viewer" if number == 6 else "analyst"
            endpoint(
                "membership-admin",
                admin_token,
                {
                    "op": "set_member",
                    "member_id": identity,
                    "status": "active",
                    "role": role,
                },
            )
        members.append((identity, login(actor)))
    peers, outsider = members[:6], members[6][1]
    rosters = endpoint("membership-admin", admin_token, {"op": "list_members"})[
        "members"
    ]
    assert len(rosters) == 7
    for scope in ("team", "private"):
        endpoint(
            "analyst-mutate",
            admin_token,
            {"op": "create_shortlist", "name": scope, "visibility": scope},
        )
    read = f"/rest/v1/shortlists?workspace_id=eq.{workspace}&select=name&order=name"
    assert json.loads(http(read, admin_token)[1]) == [
        {"name": "private"},
        {"name": "team"},
    ]
    for _, token in peers:
        assert json.loads(http(read, token)[1]) == [{"name": "team"}]
    assert json.loads(http(read, outsider)[1]) == []
    assert http(read)[0] in (401, 403)
    export_status, exported = http(read, peers[0][1], accept="text/csv")
    assert export_status == 200 and "team" in exported and "private" not in exported
    endpoint(
        "analyst-mutate",
        peers[-1][1],
        {"op": "create_shortlist", "name": "viewer attempt", "visibility": "team"},
        403,
    )
    endpoint("membership-admin", outsider, {"op": "list_members"}, 403)
    endpoint(
        "membership-admin",
        admin_token,
        {
            "op": "set_member",
            "member_id": peers[0][0],
            "status": "revoked",
            "role": "analyst",
        },
    )
    assert json.loads(http(read, peers[0][1])[1]) == []
    assert "team" not in http(read, peers[0][1], accept="text/csv")[1]
    # Supabase Auth must allow provisioned email sign-in while blocking public account creation.
    status, _ = http(
        "/auth/v1/signup",
        body={
            "email": f"signup-{uuid.uuid4().hex}@scout.invalid",
            "password": secrets.token_urlsafe(24),
        },
    )
    assert status in (400, 403, 422), status
    print(
        "Access passed: 7 synthetic member accounts, nonmember and anonymous denials, private and team reads, "
        "viewer mutation denied, CSV visibility, revoked JWT and public signup."
    )


if __name__ == "__main__":
    run()
