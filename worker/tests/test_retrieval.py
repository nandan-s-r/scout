from datetime import UTC, datetime
from ipaddress import ip_address
from threading import Event

import pytest
from scout_worker.retrieval import http_fetch as http
from scout_worker.retrieval.cache import Cache
from scout_worker.retrieval.text import extract


def test_windows_uses_system_dns_and_checks_every_address(monkeypatch):
    monkeypatch.setattr(http.sys, "platform", "win32")
    calls = []

    def lookup(host, port, **kwargs):
        calls.append((host, port, kwargs))
        return [
            (None, None, None, None, (address, 0))
            for address in ["8.8.8.8", "8.8.8.8", "127.0.0.1"]
        ]

    monkeypatch.setattr(http.socket, "getaddrinfo", lookup)
    answers = http.resolve("source.example", 1)
    assert calls == [("source.example.", None, {"type": http.socket.SOCK_STREAM})]
    assert answers == [ip_address("8.8.8.8"), ip_address("127.0.0.1")]
    with pytest.raises(http.FetchError, match="disallowed_by_policy"):
        http.public_address(answers)


def test_windows_system_dns_preserves_failures(monkeypatch):
    monkeypatch.setattr(http.sys, "platform", "win32")

    def fail(*args, **kwargs):
        raise http.socket.gaierror("Unresolvable hostname")

    monkeypatch.setattr(http.socket, "getaddrinfo", fail)
    with pytest.raises(http.socket.gaierror, match="Unresolvable"):
        http.resolve("source.example", 1)


def test_windows_system_dns_obeys_deadline(monkeypatch):
    monkeypatch.setattr(http.sys, "platform", "win32")
    release = Event()
    finished = Event()

    def lookup(*args, **kwargs):
        release.wait(2)
        finished.set()
        return [(None, None, None, None, ("8.8.8.8", 0))]

    monkeypatch.setattr(http.socket, "getaddrinfo", lookup)
    try:
        with pytest.raises(TimeoutError, match="collection deadline"):
            http.resolve("source.example", 0.01)
    finally:
        release.set()
        assert finished.wait(1)


def reply(
    status=200,
    body=b"<html><body><article><p>Synthetic fixture describes a prototype optical sensor in its laboratory setting.</p></article></body></html>",
    **headers,
):
    return http.Response(status, headers, body)


class Network:
    def __init__(self, responses):
        self.responses = iter(responses)
        self.calls = []
        self.sleeps = []

    def send(self, url, address, timeout):
        assert 0 < timeout <= 20
        self.calls.append((url, address))
        item = next(self.responses)
        if isinstance(item, Exception):
            raise item
        return item

    def fetch(self, source, url=None, resolver=lambda host, timeout: ["8.8.8.8"]):
        return http.fetch(
            source,
            url or source.url,
            resolver=resolver,
            transport=self.send,
            jitter=lambda a, b: 0.25,
            sleep=self.sleeps.append,
        )


@pytest.mark.parametrize(
    "url",
    [
        "file:///list",
        "ftp://source.example/list",
        "https://other.example/list",
        "https://source.example:8443/list",
        "https://me@source.example/list",
        "https://source.example/disallowed",
        "https://source.example/list%2f..",
        "https://source.example/list\n",
        "https://source.example\\@other.example/list",
    ],
)
def test_rejected_before_dns(approved, url):
    assert (
        Network([]).fetch(approved, url, resolver=lambda *_: pytest.fail("DNS")).status
        == "disallowed_by_policy"
    )


@pytest.mark.parametrize(
    "address",
    [
        "127.0.0.1",
        "10.0.0.1",
        "::1",
        "fe80::1",
        "169.254.169.254",
        "168.63.129.16",
        "::ffff:127.0.0.1",
        "fd00::1",
        "224.0.0.1",
        "100.100.100.200",
        "64:ff9b::7f00:1",
    ],
)
def test_all_answers_checked(approved, address):
    assert (
        Network([]).fetch(approved, resolver=lambda *_: ["8.8.8.8", address]).status == "disallowed_by_policy"
    )


@pytest.mark.parametrize("location", ["https://other.example/list", "/private", "https://["])
def test_redirect_policy(approved, location):
    net = Network([reply(302, location=location)])
    assert net.fetch(approved).status == "disallowed_by_policy"
    assert len(net.calls) == 1


def test_redirect_reresolves(approved):
    answers = iter([["8.8.8.8"], ["127.0.0.1"]])
    net = Network([reply(302, location="/next")])
    assert net.fetch(approved, resolver=lambda *_: next(answers)).status == "disallowed_by_policy"
    assert net.calls == [(approved.url, ip_address("8.8.8.8"))]


@pytest.mark.parametrize("count,state", [(3, "ok"), (4, "http_error")])
def test_redirect_bound(approved, count, state):
    net = Network([reply(302, location="/next")] * count + [reply()])
    assert net.fetch(approved).status == state
    assert len(net.calls) == 4


def test_retry_delay_and_attempts(approved):
    net = Network([reply(429, **{"retry-after": "3"}), reply(503), reply()])
    assert net.fetch(approved).status == "ok"
    assert net.sleeps == [3, 2.25]
    net = Network([OSError(), OSError(), OSError()])
    assert net.fetch(approved).status == "network_error"
    assert len(net.calls) == 3
    assert http.retry_delay("Thu, 01 Jan 2026 00:00:07 GMT", datetime(2026, 1, 1, tzinfo=UTC)) == 7


@pytest.mark.parametrize(
    "response,status",
    [
        (reply(401), "login_required"),
        (reply(403), "blocked"),
        (reply(400), "http_error"),
        (reply(404), "not_found"),
        (reply(503, b"<h1>Just a moment</h1>"), "blocked"),
        (reply(429, **{"retry-after": "600"}), "http_error"),
        (reply(200, b"x" * (http.MAX_BYTES + 1)), "too_large"),
    ],
    ids=["auth", "forbidden", "invalid", "missing", "challenge", "long-delay", "size"],
)
def test_terminal_responses(approved, response, status):
    net = Network([response])
    assert net.fetch(approved).status == status
    assert not net.sleeps


def test_deadline_includes_dns(approved):
    times = iter([0, 0, 21])
    result = http.fetch(
        approved,
        approved.url,
        clock=lambda: next(times),
        resolver=lambda *_: ["8.8.8.8"],
        transport=lambda *_: pytest.fail("deadline expired"),
    )
    assert result.status == "timeout"


def test_curl_transport_options_and_stream_cap(monkeypatch):
    opts = {}

    class Curl:
        def __enter__(self):
            return self

        def __exit__(self, *args):
            pass

        def setopt(self, option, value):
            opts[option] = value

        def perform(self):
            write = opts[http.pycurl.WRITEFUNCTION]
            assert write(b"a" * http.MAX_BYTES) == http.MAX_BYTES
            assert write(b"b") == 0
            raise http.pycurl.error(23, "write error")

    monkeypatch.setattr(http.pycurl, "Curl", Curl)
    with pytest.raises(http.FetchError, match="too_large"):
        http.request("https://source.example/list", ip_address("8.8.8.8"), 20)
    curl = http.pycurl
    assert opts[curl.RESOLVE] == ["source.example:443:8.8.8.8"]
    assert opts[curl.SSL_VERIFYHOST] == 2 and opts[curl.SSL_VERIFYPEER]
    assert not opts[curl.FOLLOWLOCATION] and opts[curl.PROXY] == "" and opts[curl.TIMEOUT_MS] == 20000


@pytest.mark.parametrize(
    "html,status",
    [
        ("<h1>Verify you are human</h1>", "captcha"),
        ("<title>Log in</title>", "login_required"),
        ("<h1>Consent required</h1>", "consent_wall"),
        ("<h1>Checking your browser</h1>", "blocked"),
        ("<title>Page not found</title>", "http_error"),
        ("", "unavailable"),
    ],
)
def test_walls(html, status):
    assert extract(html.encode()).status == status
    assert extract(html.encode()).text == ""


def test_extract_and_cap():
    text = "Measurements from the synthetic optical sensor are described in this report. " * 2000
    result = extract(f"<html><main><p>{text}</p></main></html>".encode())
    assert result.status == "ok" and result.text.startswith("Measurements") and len(result.text) == 120000


def test_cache(tmp_path, approved):
    net = Network([reply(), reply()])
    cache = Cache(tmp_path / "cache.db")
    fetch1 = net.fetch(approved)
    id1 = cache.record(approved, fetch1)
    assert cache.latest(approved.id, approved.url).retrieved_at == fetch1.retrieved_at
    fetch2 = net.fetch(approved)
    id2 = cache.record(approved, fetch2)
    assert id1 != id2
    with cache.connect() as db:
        assert db.execute("select count(*) from observations").fetchone() == (2,)
        assert db.execute("select count(*) from bodies").fetchone() == (1,)
    latest = Cache(cache.path).latest(approved.id, approved.url)
    assert latest.snapshot_id == id2 and latest.retrieved_at == fetch2.retrieved_at
    assert latest.body == fetch2.response.body
    cache.expire(id1)
    assert cache.latest(approved.id, approved.url).body == latest.body
    cache.expire(id2)
    expired = cache.latest(approved.id, approved.url)
    assert (
        expired.body is None
        and expired.body_state == "expired"
        and expired.content_hash == latest.content_hash
    )


def test_metadata_only_cannot_read_shared_bytes(tmp_path, approved):
    cache = Cache(tmp_path / "cache.db")
    observed = Network([reply()]).fetch(approved)
    cache.record(approved, observed)
    restricted = approved.model_copy(update={"id": "restricted", "permitted_retention": "metadata_only"})
    cache.record(restricted, observed)
    assert cache.latest(restricted.id, approved.url).body is None


def test_no_http_response_and_empty_page_keep_explicit_states(tmp_path, approved):
    cache = Cache(tmp_path / "cache.db")
    timeout = Network([TimeoutError()] * 3).fetch(approved)
    timed_out = cache.get(cache.record(approved, timeout))
    assert timed_out.fetch_status == "timeout"
    assert timed_out.content_hash is timed_out.body is timed_out.http_status is None
    empty = Network([reply(body=b"")]).fetch(approved)
    missing = cache.get(cache.record(approved, empty))
    assert missing.fetch_status == "ok" and missing.extracted_chars == 0
    snapshot = missing.as_snapshot(from_cache=True)
    assert snapshot.extraction_status == "no_usable_text" and snapshot.from_cache
    assert snapshot.retrieved_at == empty.retrieved_at.isoformat()
    assert missing.body is None
