"""Screen attributable rows from permitted directories and official programme lists."""

import re
from dataclasses import dataclass
from functools import partial

from lxml import etree, html

from ..contracts import Claim, ClaimSupport, Job, TextValue, UrlValue
from .feeds import feed_rows
from .incubator import parse_fsid
from .registry import Source
from .phrases import TECH_SECTOR, phrase_matches
from .samarth import parse_samarth

FSID = "fsid_iisc_incubatees"
PIB = "pib_national_startup_awards_2026"
SAMARTH = "pib_cdot_samarth_cohort_two"
NIRMAN = "pib_nirman_cohort_2022"
STOP_WORDS = {
    "deep",
    "tech",
    "deeptech",
    "ventures",
    "start",
    "ups",
    "focused",
    "a",
    "an",
    "and",
    "are",
    "at",
    "based",
    "companies",
    "company",
    "discover",
    "early",
    "find",
    "for",
    "from",
    "in",
    "india",
    "indian",
    "is",
    "limited",
    "ltd",
    "of",
    "on",
    "or",
    "pre",
    "private",
    "pvt",
    "research",
    "seed",
    "series",
    "stage",
    "startup",
    "startups",
    "technology",
    "technologies",
    "that",
    "the",
    "to",
    "with",
    "working",
}


def terms(text: str, version: int = 2):
    folded = text.casefold()
    if version >= 2:
        folded = TECH_SECTOR.sub(r"\1tech", folded)
    return set(re.findall(r"[^\W_]+", folded)) - STOP_WORDS


type ListingRow = dict[str, str]


def _pib_table(body: bytes, headings: list[str], columns: list[str | None]) -> list[ListingRow]:
    try:
        root = html.fromstring(body)
    except (etree.ParserError, ValueError) as exc:
        raise ValueError("Unreadable PIB release") from exc
    # PIB also renders a print copy. Read exactly one table with the release's column headings.
    for table in root.xpath("//table"):
        rows = table.xpath("./tr|./thead/tr|./tbody/tr")
        if not rows:
            continue

        def cells(row):
            return [" ".join(cell.text_content().split()) for cell in row.xpath("./td|./th")]

        if cells(rows[0]) != headings:
            continue
        results = []
        for row in rows[1:]:
            fields = cells(row)
            if len(fields) != len(headings) or not all(fields):
                raise ValueError("Incomplete PIB award row")
            results.append({key: value for key, value in zip(columns, fields, strict=True) if key})
        if results:
            return results
    raise ValueError("Unrecognised or empty PIB award table")


def parse_pib_awards(body: bytes, _url: str) -> list[ListingRow]:
    return _pib_table(
        body,
        ["Award Category", "Startup Name", "State / UT"],
        ["national_startup_awards.category", "name", "national_startup_awards.reported_state"],
    )


def parse_nirman(body: bytes, _url: str) -> list[ListingRow]:
    return _pib_table(body, ["S.No", "Name of the Startup"], [None, "name"])


def fsid_rows(body: bytes, url: str) -> list[ListingRow]:
    return [
        {
            key: value
            for key, value in (
                ("name", c.name),
                ("incubator.listed_sector", c.sector),
                ("product.description", c.description),
                ("website", c.website),
            )
            if value
        }
        for c in parse_fsid(body, url)
    ]


PARSERS = {FSID: fsid_rows, PIB: parse_pib_awards, SAMARTH: parse_samarth, NIRMAN: parse_nirman}


def listing_parser(source: Source):
    if source.listing_format:
        return partial(
            feed_rows,
            company_directory=source.listing_format == "company_directory_feed",
        )
    return PARSERS.get(source.id)


def bounded_rows(rows: list[ListingRow], max_chars: int) -> list[ListingRow]:
    kept = []
    used = 0
    for row in rows:
        length = sum(len(value) + 1 for value in row.values())
        if used + length - 1 > max_chars:
            break
        kept.append(row)
        used += length
    return kept


def listing_text(rows: list[ListingRow]) -> str:
    return " ".join(value for row in rows for value in row.values())


@dataclass
class ListingEvidence:
    excerpt: str
    claims: list[Claim]
    matched: int
    included: int


def screen_listing(
    rows: list[ListingRow],
    job: Job,
    snapshot_id: str,
    source_id: str,
    parser_version: str,
    *,
    match_version: int = 3,
    planned_phrases: list[str] | None = None,
) -> ListingEvidence:
    topic = terms(job.subtheme or job.query or job.sector or "", match_version)
    ranked = []
    start = 0
    for index, row in enumerate(rows):
        line = " ".join(row.values())
        if match_version >= 5:
            fields = [value for field,value in row.items()
                      if field not in {"website","national_startup_awards.reported_state","feed.entry_url"}]
            hits = phrase_matches(fields, planned_phrases or [])
        else:
            hits = topic & terms(line, match_version)
        if hits and 0 < len(row.get("name", "")) <= 200:
            ranked.append((-len(hits), index, start, row))
        start += len(line) + 1
    ranked.sort()
    text = listing_text(rows)
    excerpt_start = ranked[0][2] if ranked and len(text) > 2000 else 0
    excerpt = text[excerpt_start : excerpt_start + 2000]
    compact = match_version >= 3 and len(text) > 2000 and bool(ranked)
    if compact:
        excerpt = ""
    claims = []
    included = 0
    for _, index, start, row in ranked:
        if included >= min(25, job.target_results) or len(claims) + len(row) > 50:
            break
        if compact:
            row = {
                field: value[:500] for field, value in row.items()
                if field != "website" or len(value) <= 500
            }
            line = " ".join(row.values())
            start = len(excerpt) + bool(excerpt)
            if start + len(line) > 2000:
                continue
            excerpt = f"{excerpt} {line}" if excerpt else line
        included += 1
        for field, original in row.items():
            quote = original[:500]
            if field == "website" and len(original) > len(quote):
                start += len(original) + 1
                continue
            value = (
                UrlValue(kind="url", url=quote) if field == "website" else TextValue(kind="text", text=quote)
            )
            claims.append(
                Claim(
                    claim_key=f"{source_id}:{index}:{field}",
                    subject_type="company",
                    subject_ref=f"tmp:company:{index}",
                    field_path=field,
                    value=value,
                    status="excerpt_grounded",
                    source_role="official_record" if source_id in {PIB, SAMARTH, NIRMAN} else "independent",
                    origin_family=source_id,
                    extractor_version=f"{source_id}@{parser_version}",
                    support=[
                        ClaimSupport(
                            snapshot_id=snapshot_id,
                            quote=quote,
                            start_offset=start,
                            end_offset=start + len(quote),
                        )
                    ],
                )
            )
            start += len(original) + 1
    return ListingEvidence(excerpt, claims, len(ranked), included)
