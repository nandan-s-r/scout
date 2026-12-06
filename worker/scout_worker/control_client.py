"""Send scoped worker credentials only to the configured control endpoint."""

import random
import time
from datetime import UTC, datetime
from email.utils import parsedate_to_datetime
from math import ceil
from urllib.parse import urlsplit

import httpx
from pydantic import TypeAdapter, ValidationError

from .contracts import ControlRequest, ControlResponse, ErrorResponse, OkResponse

REQUEST = TypeAdapter(ControlRequest)
RESPONSE = TypeAdapter(ControlResponse)
MAX_BODY = 256 * 1024


TRANSIENT_HTTP = {429, 500, 502, 503, 504}


def retry_after(response: httpx.Response) -> int:
    value = response.headers.get("Retry-After", "").strip()
    if value.isascii() and value.isdigit() and len(value) <= 9:
        return int(value)
    try:
        date = parsedate_to_datetime(value)
        return max(0, ceil((date - datetime.now(UTC)).total_seconds()))
    except (ValueError, TypeError, OverflowError):
        return 0


class GatewayError(Exception):
    def __init__(self, response: httpx.Response):
        self.retry_after_seconds = retry_after(response)
        super().__init__(f"Control gateway returned HTTP {response.status_code}")


class ControlError(Exception):
    def __init__(self, status: int, response: ErrorResponse):
        self.status = status
        self.error = response.error
        super().__init__(f"{self.error.code} ({self.error.request_id})")


class ControlClient:
    def __init__(self, endpoint: str, token: str, *, transport=None, sleep=time.sleep):
        url = urlsplit(endpoint)
        local = url.hostname in {"localhost", "127.0.0.1", "::1"}
        if (
            not url.hostname
            or url.username is not None
            or url.query
            or url.fragment
            or not (url.scheme == "https" or local and url.scheme == "http")
        ):
            raise ValueError("Expected an HTTPS control endpoint or local development endpoint")
        if not token.strip():
            raise ValueError("Worker token is required")
        self.reported_source_digest: str | None = None
        self.endpoint = endpoint
        self.sleep = sleep
        self.http = httpx.Client(
            transport=transport,
            timeout=20,
            trust_env=False,
            follow_redirects=False,
            headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
        )

    def __enter__(self):
        return self

    def __exit__(self, *args):
        self.http.close()

    def call(self, request: ControlRequest) -> OkResponse:
        payload = REQUEST.validate_python(request).model_dump_json(exclude_unset=True).encode()
        if len(payload) > MAX_BODY:
            raise ValueError("Control request exceeds 256 KiB")
        # These writes recover the original result after a lost reply.
        attempts = 3 if request.op in {"commit_batch", "reserve_usage", "discovery_plan"} else 1
        for attempt in range(attempts):
            delay = 2**attempt + random.uniform(0, 0.5)
            try:
                response = self.http.post(self.endpoint, content=payload)
            except httpx.TransportError:
                if attempt + 1 == attempts:
                    raise
            else:
                try:
                    envelope = RESPONSE.validate_json(response.content)
                except ValidationError as exc:
                    if response.status_code not in TRANSIENT_HTTP:
                        raise
                    error = GatewayError(response)
                    delay = max(delay, error.retry_after_seconds)
                    if attempt + 1 == attempts or delay > 20:
                        raise error from exc
                    self.sleep(delay)
                    continue
                if isinstance(envelope, OkResponse):
                    if (
                        response.status_code != 200
                        or envelope.op != request.op
                        or envelope.result.kind != request.op
                    ):
                        raise ValueError("Unexpected control response for operation")
                    return envelope
                error = ControlError(response.status_code, envelope)
                delay = max(delay, envelope.error.retry_after_seconds or 0)
                if (
                    response.status_code not in TRANSIENT_HTTP
                    or not envelope.error.retryable
                    or envelope.error.code not in {"rate_limited", "unavailable"}
                    or envelope.cancel_requested
                    or delay > 20
                    or attempt + 1 == attempts
                ):
                    raise error
            self.sleep(delay)
        raise AssertionError("Unreachable")
