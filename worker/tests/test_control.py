import json
from pathlib import Path

import httpx
import pytest
from pydantic import ValidationError
from scout_worker.contracts import CommitBatchRequest, FailRequest
from scout_worker.control_client import ControlClient, ControlError
from scout_worker.runner import run_once

ROOT = Path(__file__).resolve().parents[2]
SOURCES = ROOT / "config/sources"


def fixture(name):
    return json.loads((ROOT / f"packages/contracts/fixtures/valid/wc_{name}.json").read_text())["data"]


class Server:
    def __init__(self):
        self.claim = fixture("claim_response_job")
        self.requests = []
        self.commits = {}
        self.plans = {}
        self.usage_decision = "granted"
        self.lose_response = False
        self.cancel_at = None
        self.error_at = None

    def __call__(self, request):
        assert request.url.path == "/worker-control"
        assert request.headers["authorization"] == "Bearer fake-token"
        data = json.loads(request.content)
        self.requests.append(data)
        op = data["op"]
        if op == "claim":
            return httpx.Response(200, json=self.claim)
        assert (data["lease_id"], data["fence"]) == (
            self.claim["result"]["job"]["lease_id"],
            self.claim["result"]["job"]["fence"],
        )
        if self.error_at and op == self.error_at[0]:
            return httpx.Response(self.error_at[1], json=fixture("error_" + self.error_at[2]))
        response = fixture("heartbeat_response")
        response.update(op=op, result={"kind": op}, cancel_requested=self.cancel_at in self.ops)
        if op == "discovery_plan":
            if data.get("plan") is not None and not response["cancel_requested"]:
                self.plans.setdefault(data["job_id"], data["plan"])
            response["result"]["plan"] = self.plans.get(data["job_id"])
        if op == "reserve_usage":
            response["result"]["decision"] = self.usage_decision
        if op == "commit_batch":
            key = data["idempotency_key"]
            if key in self.commits:
                previous, response = self.commits[key]
                if previous != data["output_hash"]:
                    return httpx.Response(409, json=fixture("error_idempotency_conflict"))
                response["result"]["replayed"] = True
            else:
                response = fixture("commit_batch_response")
                response["result"].update(accepted_claims=[], snapshot_ids=[])
                self.commits[key] = data["output_hash"], response
                if self.lose_response:
                    raise httpx.ReadTimeout("Response lost after server commit")
        return httpx.Response(200, json=response)

    def client(self):
        return ControlClient(
            "https://control.example/worker-control",
            "fake-token",
            transport=httpx.MockTransport(self),
            sleep=lambda _: None,
        )

    def run(self):
        with self.client() as client:
            return run_once(client, SOURCES)

    @property
    def ops(self):
        return [d["op"] for d in self.requests]


def test_claim_commit_resume():
    server = Server()
    server.lose_response = True
    assert server.run() == "partial"
    assert server.ops == [
        "claim",
        "heartbeat",
        "checkpoint",
        "commit_batch",
        "commit_batch",
        "checkpoint",
        "complete",
    ]
    assert server.requests[3] == server.requests[4] and len(server.commits) == 1
    assert server.requests[-1]["missing_work"] == ["Company context or mandate missing from the lease"]
    completed = server.requests[-2]["step"]
    job = server.claim["result"]["job"]["job"]
    job["completed_steps"] = [completed]
    server.requests.clear()
    assert server.run() == "partial" and server.ops == ["claim", "heartbeat", "complete"]
    job["query"] += " changed"
    server.requests.clear()
    assert server.run() == "partial" and "commit_batch" in server.ops and len(server.commits) == 2


def test_empty_queue():
    server = Server()
    server.claim = fixture("claim_response_empty_queue")
    assert server.run() == "empty" and server.ops == ["claim"]


@pytest.mark.parametrize("at", ["heartbeat", "checkpoint"])
def test_cancellation_before_commit(at):
    server = Server()
    server.cancel_at = at
    assert server.run() == "cancelled"
    assert "commit_batch" not in server.ops and server.ops[-1] == "complete"


@pytest.mark.parametrize("code", ["stale_lease", "cancelled"])
def test_server_fence_stops_worker(code):
    server = Server()
    server.error_at = ("commit_batch", 409, code)
    assert server.run() == code
    assert server.ops[-1] == "commit_batch" and not server.commits


def test_idempotency_conflict_commits_nothing():
    server = Server()
    batch = CommitBatchRequest.model_validate(fixture("commit_batch_request"))
    with server.client() as client:
        first = client.call(batch)
        replay = client.call(batch)
        assert first.result.commit_id == replay.result.commit_id and replay.result.replayed
        with pytest.raises(ControlError) as error:
            client.call(batch.model_copy(update={"output_hash": "b" * 64}))
    assert error.value.error.code == "idempotency_conflict"
    assert len(server.commits) == 1 and server.commits[batch.idempotency_key][0] == batch.output_hash


def test_fail_request_and_invalid_credentials():
    server = Server()
    fail = FailRequest.model_validate(fixture("fail_request"))
    with server.client() as client:
        assert client.call(fail).op == "fail"
        server.error_at = ("fail", 401, "invalid_credential")
        with pytest.raises(ControlError) as error:
            client.call(fail)
    assert server.ops == ["fail", "fail"] and error.value.status == 401


def test_payload_limit():
    batch = fixture("commit_batch_request")
    claim = batch["candidate_claims"][0]
    support = claim["support"][0] | {"quote": "x" * 1200}
    batch["candidate_claims"] = [claim | {"support": [support] * 5}] * 50
    server = Server()
    with server.client() as client, pytest.raises(ValueError, match="256 KiB"):
        client.call(CommitBatchRequest.model_validate(batch))
    assert not server.ops


@pytest.mark.parametrize("data", [{}, fixture("claim_response_empty_queue")])
def test_invalid_or_mismatched_response_stops(data):
    transport = httpx.MockTransport(lambda _: httpx.Response(200, json=data))
    with (
        ControlClient("https://control.example/worker-control", "fake", transport=transport) as client,
        pytest.raises((ValidationError, ValueError)),
    ):
        client.call(FailRequest.model_validate(fixture("fail_request")))


def test_cancellation_racing_completion_reports_database_outcome():
    server = Server()
    server.cancel_at = "complete"
    assert server.run() == "cancelled"
    assert server.ops[-1] == "complete"


def test_gateway_outage_replays_identical_commit():
    payloads = []

    def handle(request):
        payloads.append(request.content)
        if len(payloads) == 1:
            return httpx.Response(502, text="Bad gateway")
        return httpx.Response(200, json=fixture("commit_batch_response"))

    with ControlClient(
        "https://control.example/worker-control",
        "fake",
        transport=httpx.MockTransport(handle),
        sleep=lambda _: None,
    ) as client:
        result = client.call(CommitBatchRequest.model_validate(fixture("commit_batch_request")))
    assert result.result.kind == "commit_batch"
    assert len(payloads) == 2 and payloads[0] == payloads[1]


def test_poll_recovers_after_gateway_retry_after():
    from scout_worker.cli import poll_queue

    replies = iter(
        [
            httpx.Response(503, text="Maintenance", headers={"Retry-After": "45"}),
            httpx.Response(200, json=fixture("claim_response_empty_queue")),
        ]
    )
    waits = []

    def sleep(seconds):
        waits.append(seconds)
        if len(waits) == 2:
            raise KeyboardInterrupt

    with ControlClient(
        "https://control.example/worker-control",
        "fake",
        transport=httpx.MockTransport(lambda _: next(replies)),
    ) as client:
        with pytest.raises(KeyboardInterrupt):
            poll_queue(client, SOURCES, None, sleep=sleep)
    assert waits == [45, 30]
