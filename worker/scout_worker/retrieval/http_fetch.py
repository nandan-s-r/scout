"""One bounded GET, with each destination resolved, vetted and pinned before use."""

import random
import socket
import sys
import time
from queue import Empty, Queue
from threading import Thread
from dataclasses import dataclass
from datetime import UTC, datetime
from email.utils import parsedate_to_datetime
from ipaddress import ip_address, ip_network
from urllib.parse import urljoin, urlsplit

import dns.exception
import dns.resolver
import pycurl

from ..collectors.registry import Source
from .text import wall_status

MAX_BYTES = 3 * 1024 * 1024
TIMEOUT = 20
MAX_REDIRECTS = 3
# Transition mechanisms can encapsulate a non-public IPv4 destination.
DENIED = tuple(
    map(
        ip_network,
        ["168.63.129.16/32", "64:ff9b::/96", "64:ff9b:1::/48", "2002::/16", "2001::/32", "::ffff:0:0/96"],
    )
)


class FetchError(Exception):
    def __init__(self, status: str):
        self.status = status
        super().__init__(status)


@dataclass(frozen=True)
class Response:
    status: int
    headers: dict[str, str]
    body: bytes


@dataclass(frozen=True)
class Fetch:
    canonical_url: str
    final_url: str
    retrieved_at: datetime
    status: str
    response: Response | None


def resolve(host: str, timeout: float):
    try:
        return [ip_address(host)]
    except ValueError:
        if sys.platform == "win32":
            # Windows DNS handles VPN/interface priorities that raw DNS queries
            # can bypass. Keep the collection deadline even if the OS stalls.
            answers = Queue(maxsize=1)

            def lookup():
                try:
                    records = socket.getaddrinfo(host + ".", None, type=socket.SOCK_STREAM)
                    answers.put(list(dict.fromkeys(ip_address(item[4][0]) for item in records)))
                except Exception as exc:
                    answers.put(exc)

            Thread(target=lookup, name="scout-dns", daemon=True).start()
            try:
                result = answers.get(timeout=max(0, timeout))
            except Empty:
                raise TimeoutError("System DNS lookup exceeded the collection deadline") from None
            if isinstance(result, Exception):
                raise result
            return result
        answers = dns.resolver.resolve_name(host + ".", lifetime=timeout, search=False)
        return list(answers.addresses())


def public_address(addresses):
    parsed = [ip_address(a) for a in addresses]
    if not parsed or any(
        not a.is_global or a.is_multicast or a.is_reserved or any(a in network for network in DENIED)
        for a in parsed
    ):
        raise FetchError("disallowed_by_policy")
    return parsed[0]


def request(url, address, timeout, *, max_bytes=MAX_BYTES) -> Response:
    parts = urlsplit(url)
    body = bytearray()
    headers = {}
    oversized = False

    def write(chunk):
        nonlocal oversized
        if len(chunk) + len(body) > max_bytes:
            oversized = True
            return 0
        body.extend(chunk)
        return len(chunk)

    def header(line):
        if line.startswith(b"HTTP/"):
            headers.clear()
        elif b":" in line:
            key, value = line.decode("latin1").split(":", 1)
            headers[key.lower()] = value.strip()
        return len(line)

    with pycurl.Curl() as curl:
        curl.setopt(pycurl.URL, url)
        curl.setopt(pycurl.PROTOCOLS, pycurl.PROTO_HTTP | pycurl.PROTO_HTTPS)
        curl.setopt(pycurl.PROXY, "")
        port = parts.port or (443 if parts.scheme == "https" else 80)
        if str(address) != parts.hostname:
            pinned = f"[{address}]" if address.version == 6 else str(address)
            curl.setopt(pycurl.RESOLVE, [f"{parts.hostname}:{port}:{pinned}"])
        curl.setopt(pycurl.FOLLOWLOCATION, False)
        curl.setopt(pycurl.SSL_VERIFYPEER, True)
        curl.setopt(pycurl.SSL_VERIFYHOST, 2)
        curl.setopt(pycurl.TIMEOUT_MS, max(1, int(timeout * 1000)))
        curl.setopt(pycurl.ACCEPT_ENCODING, "identity")
        curl.setopt(pycurl.MAXFILESIZE_LARGE, max_bytes)
        curl.setopt(pycurl.WRITEFUNCTION, write)
        curl.setopt(pycurl.HEADERFUNCTION, header)
        try:
            curl.perform()
        except pycurl.error as exc:
            if oversized or exc.args[0] == pycurl.E_FILESIZE_EXCEEDED:
                raise FetchError("too_large") from exc
            if exc.args[0] == pycurl.E_OPERATION_TIMEDOUT:
                raise FetchError("timeout") from exc
            if exc.args[0] in {pycurl.E_COULDNT_CONNECT, pycurl.E_RECV_ERROR, pycurl.E_SEND_ERROR}:
                raise OSError("Transient connection error") from exc
            raise FetchError("network_error") from exc
        return Response(curl.getinfo(pycurl.RESPONSE_CODE), headers, bytes(body))


def retry_delay(header: str, now: datetime) -> float:
    if header.isascii() and header.isdigit():
        return float(header)
    try:
        return max(0, (parsedate_to_datetime(header) - now).total_seconds())
    except (TypeError, ValueError, OverflowError):
        return 0


def fetch(
    source: Source,
    url: str,
    *,
    resolver=resolve,
    transport=None,
    max_bytes=MAX_BYTES,
    timeout=TIMEOUT,
    max_redirects=MAX_REDIRECTS,
    max_retries=2,
    clock=time.monotonic,
    sleep=time.sleep,
    jitter=random.uniform,
    now=lambda: datetime.now(UTC),
) -> Fetch:
    current = url
    deadline = clock() + min(timeout, TIMEOUT)
    byte_limit = min(max_bytes, MAX_BYTES)
    redirects = retries = 0
    response = None

    def remaining():
        seconds = deadline - clock()
        if seconds <= 0:
            raise FetchError("timeout")
        return seconds

    while True:
        response = None
        try:
            if not source.permits(current):
                raise FetchError("disallowed_by_policy")
            address = public_address(resolver(urlsplit(current).hostname, remaining()))
            if transport is None:
                response = request(current, address, remaining(), max_bytes=byte_limit)
            else:
                response = transport(current, address, remaining())
            remaining()
            if len(response.body) > byte_limit:
                raise FetchError("too_large")
            if response.status in {301, 302, 303, 307, 308}:
                location = response.headers.get("location")
                if not location or redirects >= min(max_redirects, MAX_REDIRECTS):
                    raise FetchError("http_error")
                try:
                    current = urljoin(current, location)
                except ValueError as exc:
                    raise FetchError("disallowed_by_policy") from exc
                redirects += 1
                continue
            wall = wall_status(response.body)
            if wall and wall != "http_error":
                status = wall
                break
            status = {401: "login_required", 403: "blocked", 404: "not_found"}.get(
                response.status, "http_error"
            )
            if 200 <= response.status < 300:
                status = wall or "ok"
                break
            if response.status != 429 and not 500 <= response.status < 600:
                break
        except FetchError as exc:
            status = exc.status
            response = None
            break
        except (dns.exception.Timeout, TimeoutError):
            status = "timeout"
        except (OSError, dns.exception.DNSException):
            status = "network_error"
        if retries >= min(max_retries, 2):
            break
        delay = 2**retries + jitter(0, 0.5)
        if response:
            delay = max(delay, retry_delay(response.headers.get("retry-after", ""), now()))
        if delay >= deadline - clock():
            break
        sleep(delay)
        retries += 1
    return Fetch(url, current, now(), status, response)
