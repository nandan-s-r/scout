"""Read attributable organization facts from an approved company page's structured data."""

import json
from urllib.parse import urlsplit

from lxml import etree, html

from .funding import exact_grants


def hostname(url):
    if not isinstance(url, str) or any(ord(c) < 32 or c.isspace() for c in url):
        return None
    try:
        parts = urlsplit(url)
        if parts.scheme in {"http", "https"} and parts.username is None and parts.password is None:
            return parts.hostname
    except ValueError:
        pass
    return None


def clean(value):
    return " ".join(value.split()) if isinstance(value, str) else ""


def values(value):
    return value if isinstance(value, list) else [value]


def organisation_fields(body, url, company_name):
    """Require one matching organization and its own domain before attributing any fields."""
    try:
        tree = html.fromstring(body)
    except (ValueError, etree.ParserError) as exc:
        raise ValueError("Unreadable company page") from exc
    matches = []
    for raw in tree.xpath('//script[@type="application/ld+json"]/text()'):
        try:
            graph = json.loads(raw, parse_float=str, parse_int=str)
        except (ValueError, RecursionError):
            continue
        for doc in values(graph):
            if not isinstance(doc, dict):
                continue
            for node in [doc, *values(doc.get("@graph"))]:
                if not isinstance(node, dict):
                    continue
                types = values(node.get("@type"))
                if not any(t in ("Organization", "Corporation", "LocalBusiness") for t in types):
                    continue
                if not clean(company_name) or clean(company_name).casefold() not in {
                    clean(node.get("name")).casefold(),
                    clean(node.get("legalName")).casefold(),
                }:
                    continue
                if hostname(node.get("url")) != hostname(url):
                    continue
                matches.append((node,raw))
    if len(matches) != 1:
        return []
    org, raw = matches[0]
    rows = []

    def add(field, value, limit=400):
        value = clean(value)
        if value and len(value) <= limit and len(rows) < 20:
            rows.append({field: value})

    add("name", org.get("name"), 200)
    add("legal.reported_name", org.get("legalName"), 200)
    add("website", org.get("url"), 300)
    add("company.description", org.get("description"))
    for founder in values(org.get("founder")):
        if isinstance(founder, dict) and founder.get("@type") == "Person":
            add("team.reported_founder", founder.get("name"), 120)
    for grant in values(org.get("funding")):
        if isinstance(grant, dict) and grant.get("@type") in ("Grant", "MonetaryGrant"):
            add("funding.reported_grant", grant.get("name"), 200)
    reported = values(org.get("funding"))
    if any(isinstance(g, dict) and g.get("@type") == "MonetaryGrant" and g.get("amount") for g in reported):
        for idx, (grant, quote) in enumerate(exact_grants(raw)):
            if grant in reported and len(rows) < 20:
                rows.append({f"_monetary_grant_{idx}": quote})
    # Founding history is not legal incorporation evidence.
    add("history.reported_founding_date", org.get("foundingDate"), 20)
    return rows
