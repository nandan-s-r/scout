"""Rehearse first-admin setup and operator recovery against a disposable local Supabase project."""

import importlib.util
import json
from pathlib import Path
import secrets
import subprocess
import tomllib
from urllib.error import HTTPError
from urllib.parse import urlsplit
from urllib.request import Request, urlopen
import uuid

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("scout_recovery", ROOT / "scripts/recover-password.py")
recovery = importlib.util.module_from_spec(spec)
spec.loader.exec_module(recovery)


def main():
    config = tomllib.loads((ROOT / "supabase/config.toml").read_text())
    project = config["project_id"]
    settings = json.loads(subprocess.check_output(["supabase", "status", "-o", "json"],
                                                  cwd=ROOT, stderr=subprocess.DEVNULL))
    origin = settings["API_URL"]
    if urlsplit(origin).hostname not in {"localhost", "127.0.0.1", "::1"}:
        raise ValueError("This rehearsal requires a disposable loopback project")
    secret, public = settings["SECRET_KEY"], settings["PUBLISHABLE_KEY"]
    db = ["docker", "exec", "-i", "supabase_db_" + project, "psql", "-XqtA", "-U", "postgres",
          "-v", "ON_ERROR_STOP=1"]

    def call(path, body, *, key=secret, bearer=None, method="POST", workspace=None):
        headers = {"apikey": key, "content-type": "application/json"}
        if bearer:
            headers["authorization"] = "Bearer " + bearer
        if workspace:
            headers["x-workspace-id"] = workspace
        req = Request(origin + path, method=method, headers=headers,
                      data=json.dumps(body).encode() if body is not None else None)
        try:
            with urlopen(req, timeout=15) as response:
                return response.status, json.load(response)
        except HTTPError as exc:
            return exc.code, json.load(exc)

    def create(password=None, confirmed=True):
        email = f"pilot-{uuid.uuid4().hex}@scout.invalid"
        data = {"email": email, "email_confirm": confirmed}
        if password:
            data["password"] = password
        code, profile = call("/auth/v1/admin/users", data)
        assert code == 200, code
        return profile["id"], email

    def sign_in(email, password):
        return call("/auth/v1/token?grant_type=password", {"email": email, "password": password}, key=public)

    def bootstrap(uid, ws, success):
        result = subprocess.run([*db, "-v", "admin_id=" + uid, "-v", "workspace_id=" + ws,
                                 "-v", "workspace_name=Pilot rehearsal"],
                                input=(ROOT / "scripts/provision-admin.sql").read_bytes(), capture_output=True)
        assert (result.returncode == 0) == success, result.stderr.decode()
        q = f"select count(*) from public.workspaces where id='{uuid.UUID(ws)}'::uuid"
        assert subprocess.check_output([*db, "-c", q], text=True).strip() == str(int(success))

    def refused_recovery(uid, password):
        try:
            recovery.reset(origin, secret, uid, password)
        except ValueError:
            return
        raise AssertionError("Recovery succeeded on an ineligible account")

    signup, _ = call("/auth/v1/signup", {"email": f"signup-{uuid.uuid4().hex}@scout.invalid",
                                         "password": secrets.token_urlsafe(32)}, key=public)
    assert signup in (400, 403, 422), signup

    original, replacement = secrets.token_urlsafe(32), secrets.token_urlsafe(32)
    unconfirmed, email = create(original, False)
    refused_recovery(unconfirmed, replacement)
    bootstrap(unconfirmed, str(uuid.uuid4()), False)
    assert call("/auth/v1/admin/users/" + unconfirmed, {"email_confirm": True}, method="PUT")[0] == 200
    assert sign_in(email, original)[0] == 200 and sign_in(email, replacement)[0] == 400

    banned, email = create(original)
    assert call("/auth/v1/admin/users/" + banned, {"ban_duration": "24h"}, method="PUT")[0] == 200
    refused_recovery(banned, replacement)
    bootstrap(banned, str(uuid.uuid4()), False)
    assert call("/auth/v1/admin/users/" + banned, {"ban_duration": "none"}, method="PUT")[0] == 200
    assert sign_in(email, original)[0] == 200 and sign_in(email, replacement)[0] == 400

    admin, admin_email = create()
    ws = str(uuid.uuid4())
    # GoTrue can initialize an unknown generated password for a dashboard-created profile.
    recovery.reset(origin, settings["SERVICE_ROLE_KEY"], admin, original)
    assert sign_in(admin_email, original)[0] == 200
    recovery.reset(origin, secret, admin, replacement)
    assert sign_in(admin_email, original)[0] == 400
    bootstrap(admin, ws, True)
    bootstrap(admin, ws, True)
    status, session = sign_in(admin_email, replacement)
    assert status == 200
    analyst, analyst_email = create(original)
    member = dict(op="set_member", member_id=analyst, role="analyst", status="active")
    status, body = call("/functions/v1/membership-admin", member, key=public, bearer=session["access_token"], workspace=ws)
    assert status == 200, (status, body.get("error", body.get("message", "")))
    status, partner = sign_in(analyst_email, original)
    assert status == 200
    path = f"/rest/v1/workspaces?id=eq.{ws}&select=id"
    assert call(path, None, method="GET", key=public, bearer=partner["access_token"]) == (200, [{"id": ws}])
    assert call("/functions/v1/membership-admin", {**member, "status": "revoked"}, key=public,
                bearer=session["access_token"], workspace=ws)[0] == 200
    assert call(path, None, method="GET", key=public, bearer=partner["access_token"]) == (200, [])
    print("Pilot rehearsal passed: closed signup, account eligibility, password recovery, bootstrap replay, analyst admission and revocation.")


if __name__ == "__main__":
    main()
