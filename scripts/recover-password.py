"""Set a new password for an existing, verified account using the project's Auth admin endpoint."""

import argparse
from datetime import UTC, datetime
from getpass import getpass
import json
import os
from urllib.error import HTTPError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener
from uuid import UUID


class SameEndpoint(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        # The administrative credential belongs only at the chosen endpoint.
        return None


def reset(url, key, user_id, password):
    parsed = urlsplit(url)
    local_http = parsed.scheme == "http" and parsed.hostname in {"127.0.0.1", "localhost", "::1"}
    if (not key or parsed.scheme != "https" and not local_http or not parsed.hostname or
            parsed.username or parsed.password or parsed.path not in ("", "/") or parsed.query or parsed.fragment):
        raise ValueError("Set the Supabase project origin and its administrative credential")
    endpoint = url.rstrip("/") + "/auth/v1/admin/users/" + str(UUID(str(user_id)))
    headers = {"apikey": key, "content-type": "application/json"}
    if not key.startswith("sb_secret_"):
        headers["authorization"] = "Bearer " + key
    opener = build_opener(SameEndpoint)

    def account(method, payload=None):
        req = Request(endpoint, method=method, headers=headers, data=payload)
        try:
            with opener.open(req, timeout=20) as response:
                result = json.load(response)
        except HTTPError as exc:
            raise RuntimeError(f"Supabase Auth returned HTTP {exc.code}") from None
        if result.get("id") != str(user_id):
            raise ValueError("Supabase Auth did not confirm this user")
        return result

    profile = account("GET")
    if not profile.get("email") or not profile.get("email_confirmed_at") or profile.get("is_anonymous"):
        raise ValueError("Verify email ownership and confirm the account in Supabase Auth before recovery")
    banned_until = profile.get("banned_until")
    if profile.get("deleted_at") or (banned_until and datetime.fromisoformat(banned_until) > datetime.now(UTC)):
        raise ValueError("This account is suspended or deleted. Review its status in Supabase Auth.")
    if profile.get("is_sso_user"):
        raise ValueError("Recover this account through its SSO identity provider")
    account("PUT", json.dumps({"password": password}).encode())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("user_id", type=UUID)
    args = parser.parse_args()
    password = getpass("New password: ")
    if not password or password != getpass("Repeat new password: "):
        raise SystemExit("Enter matching passwords.")
    key = os.environ.get("SUPABASE_SECRET_KEY") or os.environ.get("SUPABASE_SERVICE_ROLE_KEY")
    try:
        reset(os.environ["SUPABASE_URL"], key, args.user_id, password)
    except (ValueError, RuntimeError) as exc:
        raise SystemExit(str(exc)) from None
    print("Password updated.")
