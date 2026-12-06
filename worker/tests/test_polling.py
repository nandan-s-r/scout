import httpx
import pytest
from scout_worker import cli
from scout_worker.contracts import ErrorResponse
from scout_worker.control_client import ControlError
from test_control import fixture


def test_polling_backoff_reset_retry_after_and_disconnect(monkeypatch):
    waits = []
    throttled = ErrorResponse.model_validate(fixture("error_rate_limited"))
    throttled.error.retry_after_seconds = 420
    results = iter(
        [
            ("empty", 30),
            ("empty", 30),
            ("partial", 0),
            httpx.ConnectError("offline"),
            ControlError(429, throttled),
            ("empty", 60),
            KeyboardInterrupt(),
        ]
    )

    def poll(*args, **kwargs):
        item = next(results)
        if isinstance(item, BaseException):
            raise item
        return item

    monkeypatch.setattr(cli, "poll_once", poll)
    with pytest.raises(KeyboardInterrupt):
        cli.poll_queue(None, None, None, sleep=waits.append)
    assert waits == [30, 30, 5, 420, 60]


def test_idle_queue_keeps_polling_and_disconnect_backoff_resets(monkeypatch):
    waits = []
    results = iter([
        *(("empty", 30) for _ in range(6)),
        httpx.ConnectError("offline"),
        httpx.ConnectError("offline"),
        ("empty", 30),
        httpx.ConnectError("offline"),
        KeyboardInterrupt(),
    ])

    def poll(*args, **kwargs):
        item = next(results)
        if isinstance(item, BaseException):
            raise item
        return item

    monkeypatch.setattr(cli, "poll_once", poll)
    with pytest.raises(KeyboardInterrupt):
        cli.poll_queue(None, None, None, sleep=waits.append)
    assert waits == [30] * 6 + [5, 10, 30, 5]


def test_revoked_worker_exits_without_another_claim(monkeypatch):
    def rejected(*args, **kwargs):
        raise ControlError(401, ErrorResponse.model_validate(fixture("error_invalid_credential")))

    monkeypatch.setattr(cli, "poll_once", rejected)
    with pytest.raises(ControlError):
        cli.poll_queue(None, None, None, sleep=lambda _: pytest.fail("unexpected retry"))
