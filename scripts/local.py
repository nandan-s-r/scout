"""Run Scout against its own local Supabase stack. Local credentials stay outside the web build."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import tomllib
import urllib.error
import urllib.request
import uuid

ROOT = Path(__file__).resolve().parents[1]
with (ROOT / "supabase/config.toml").open("rb") as file:
    STACK = tomllib.load(file)
API = f"http://127.0.0.1:{int(STACK['api']['port'])}"
DB_CONTAINER = "supabase_db_" + STACK["project_id"]


def settings():
    raw = subprocess.check_output(
        ["supabase", "status", "-o", "json"], cwd=ROOT, stderr=subprocess.DEVNULL
    )
    config = json.loads(raw)
    if config["API_URL"] != API:
        raise SystemExit(f"Expected Scout's local Supabase at {API}")
    return config


class ApiError(RuntimeError):
    def __init__(self, path, status, code):
        super().__init__(f"{path} returned {status} ({code})")
        self.code = code


def request(path, payload, key, token=None):
    req = urllib.request.Request(
        API + path,
        data=json.dumps(payload).encode(),
        headers={
            "content-type": "application/json",
            "apikey": key,
            "authorization": f"Bearer {token or key}",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=25) as response:
            return json.load(response)
    except urllib.error.HTTPError as exc:
        try:
            reason = json.load(exc).get("error_code", "request_failed")
        except (ValueError, AttributeError):
            reason = "request_failed"
        raise ApiError(path, exc.code, reason) from None


def initialize(state, config, *, authored_fixtures: bool = False):
    credentials = state / "login.json"
    if credentials.exists():
        data = json.loads(credentials.read_text())
    else:
        data = {
            "workspace_id": str(uuid.uuid4()),
            "email": f"analyst-{uuid.uuid4().hex[:12]}@scout.invalid",
            "password": secrets.token_urlsafe(24),
            "worker_token": "scout_wk_" + secrets.token_urlsafe(32),
        }
        with os.fdopen(
            os.open(credentials, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "w"
        ) as f:
            json.dump(data, f, indent=2)
    login = {k: data[k] for k in ("email", "password")}
    try:
        session = request(
            "/auth/v1/token?grant_type=password", login, config["ANON_KEY"]
        )
    except ApiError as exc:
        if exc.code != "invalid_credentials":
            raise
        request(
            "/auth/v1/admin/users",
            {**login, "email_confirm": True},
            config["SERVICE_ROLE_KEY"],
        )
        session = request(
            "/auth/v1/token?grant_type=password", login, config["ANON_KEY"]
        )
    sql = r"""
begin;
insert into public.workspaces(id, name, contains_authored_fixtures)
values (:'ws', case when :'fixtures'::boolean then 'Scout demo' else 'Scout development' end, :'fixtures'::boolean)
on conflict (id) do nothing;
select :'fixtures'::boolean and not contains_authored_fixtures as refuse_fixture_seed
from public.workspaces where id=:'ws' \gset
\if :refuse_fixture_seed
  do $$ begin raise exception 'Choose a new local state directory to seed authored fixtures. This workspace is unmarked.'; end $$;
\endif
insert into public.workspace_members(workspace_id,user_id,role)
values (:'ws',:'actor','admin') on conflict (workspace_id,user_id) do nothing;
insert into public.mandate_versions(workspace_id,is_current,created_by)
select :'ws', true, :'actor' where not exists
(select 1 from public.mandate_versions where workspace_id=:'ws' and is_current);
select public.admin_register_worker(:'actor', :'ws', 'Local worker', :'digest') where not exists
(select 1 from public.worker_tokens where workspace_id=:'ws' and token_hash=:'digest');
commit;
"""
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
            f"ws={uuid.UUID(data['workspace_id'])}",
            "-v",
            f"actor={uuid.UUID(session['user']['id'])}",
            "-v",
            f"fixtures={str(authored_fixtures).lower()}",
            "-v",
            "digest=" + hashlib.sha256(data["worker_token"].encode()).hexdigest(),
        ],
        input=sql,
        text=True,
        stdout=subprocess.DEVNULL,
        check=True,
    )
    print(f"Development login is in {credentials}", flush=True)
    return data


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["init", "web", "preview", "worker"])
    parser.add_argument("--state", type=Path, default=ROOT / ".scout-local")
    args = parser.parse_args()
    config = settings()
    if args.action in {"web", "preview"}:
        os.chdir(ROOT / "apps/web")
        web_env = dict(
            os.environ,
            VITE_SUPABASE_URL=API,
            VITE_SUPABASE_PUBLISHABLE_KEY=config["PUBLISHABLE_KEY"],
        )
        if args.action == "preview":
            subprocess.run(["npm", "run", "build"], env=web_env, check=True)
            command = [
                "npm",
                "run",
                "preview",
                "--",
                "--host",
                "127.0.0.1",
                "--port",
                "54430",
                "--strictPort",
            ]
        else:
            command = ["npm", "run", "dev", "--", "--host", "127.0.0.1"]
        os.execvpe("npm", command, web_env)
    args.state.mkdir(mode=0o700, parents=True, exist_ok=True)
    if args.action == "init":
        initialize(args.state, config)
    else:
        data = json.loads((args.state / "login.json").read_text())
        os.chdir(ROOT / "worker")
        os.execvpe(
            "uv",
            [
                "uv",
                "run",
                "--locked",
                "scout-worker",
                "run",
                "--sources",
                str(ROOT / "config/sources"),
            ],
            dict(
                os.environ,
                SCOUT_WORKER_TOKEN=data["worker_token"],
                SCOUT_CONTROL_URL=API + "/functions/v1/worker-control",
            ),
        )


if __name__ == "__main__":
    main()
