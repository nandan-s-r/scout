"""Extract a MonetaryGrant only when its complete source object and exact amount are retained."""

import json
import re

from ..contracts import Claim, ClaimSupport, MoneyValue, TextValue


def exact_grants(raw):
    """Find bounded JSON object spans without parsing source numbers as binary floats."""
    starts = []
    string = escaped = False
    for at, char in enumerate(raw):
        if string:
            if escaped:
                escaped = False
            elif char == "\\":
                escaped = True
            elif char == '"':
                string = False
        elif char == '"':
            string = True
        elif char == "{":
            starts.append(at)
        elif char == "}" and starts:
            start = starts.pop()
            if at - start >= 1200:
                continue
            quote = raw[start : at + 1]
            if '"MonetaryGrant"' not in quote:
                continue
            grant = json.loads(quote, parse_float=str, parse_int=str)
            if grant.get("@type") == "MonetaryGrant":
                yield grant, quote


def grant_claims(quote, source, index, snapshot, offset):
    grant = json.loads(quote, parse_float=str, parse_int=str)
    amount = grant.get("amount")
    if not isinstance(amount, dict) or amount.get("@type") != "MonetaryAmount":
        return []
    currency, numeric = amount.get("currency"), amount.get("value")
    if not (
        isinstance(currency, str)
        and re.fullmatch("[A-Z]{3}", currency)
        and isinstance(numeric, str)
        and re.fullmatch(r"[0-9]{1,35}(?:\.[0-9]{1,15})?", numeric)
    ):
        return []
    fields = {
        "funding.amount": MoneyValue(
            kind="money", amount=numeric, currency=currency, original_text=numeric, instrument="grant"
        ),
        "funding.instrument": TextValue(kind="text", text="grant"),
    }
    for field, value in [
        ("funding.round_label", grant.get("name")),
        (
            "funding.reported_party",
            (grant.get("funder") or {}).get("name") if isinstance(grant.get("funder"), dict) else None,
        ),
    ]:
        if isinstance(value, str) and 0 < len(value.strip()) <= 200:
            fields[field] = TextValue(kind="text", text=value)
    return [
        Claim(
            claim_key=f"{source.id}:grant:{index}:{field}",
            subject_type="funding_event",
            subject_ref=f"tmp:grant:{index}",
            field_path=field,
            value=value,
            status="excerpt_grounded",
            source_role="first_party",
            origin_family=snapshot.final_url.split("/")[2],
            extractor_version="company-grant-jsonld-v1",
            support=[
                ClaimSupport(
                    snapshot_id=snapshot.snapshot_id,
                    quote=quote,
                    start_offset=offset,
                    end_offset=offset + len(quote),
                )
            ],
        )
        for field, value in fields.items()
    ]
