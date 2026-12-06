"""The workspace registry receives only bounded source identifiers and policy metadata."""

from ipaddress import ip_address
from math import ceil
from typing import get_args
from urllib.parse import urlsplit

from ..contracts import SourceFamily, SourcePolicySummary
from .discovery import listing_parser
from .registry import Source


def public_origin(url: str) -> str:
    parts = urlsplit(url)
    host = parts.hostname or ""
    # Exclude private naming conventions and addresses. Paths, query strings,
    # fragments and credentials have no place in the shared source catalog.
    if "." not in host or host.rsplit(".", 1)[-1] in {"local", "internal", "test", "invalid", "example", "localhost", "arpa"}:
        return ""
    try:
        ip_address(host)
    except ValueError:
        return f"{parts.scheme}://{host}"
    return ""


def public_source(source: Source) -> bool:
    return source.family in get_args(SourceFamily) and source.family != "founder_provided"


def listing_ready(source: Source) -> bool:
    return (
        public_source(source)
        and source.enabled
        and source.permitted_retention in {"body_allowed", "listing_fields_only"}
        and listing_parser(source) is not None
    )


def company_page_ready(source: Source) -> bool:
    return source.family == "company_site" and source.enabled and source.permitted_retention == "body_allowed"


def source_readiness(source: Source) -> str:
    if not source.enabled:
        return "disabled"
    if listing_ready(source) or company_page_ready(source):
        return "ready"
    if source.permitted_retention == "metadata_only" or (
        source.family == "company_site" and source.permitted_retention != "body_allowed"
    ):
        return "retention_restricted"
    return "missing_parser"


def source_catalog(sources: dict[str, Source]) -> list[SourcePolicySummary]:
    entries = []
    for source in sorted(sources.values(), key=lambda s: s.id):
        if not public_source(source):
            continue
        entries.append(SourcePolicySummary(
            id=source.id, origin=public_origin(source.url),
            family=source.family,
            terms=source.terms_decision, robots=source.robots_decision,
            retention=source.permitted_retention, readiness=source_readiness(source),
            interval_seconds=max(source.fetch_interval_seconds, ceil(60 / source.requests_per_minute)),
        ))
    return entries
