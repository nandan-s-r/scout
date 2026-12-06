import re
from dataclasses import dataclass

import trafilatura
from lxml import etree, html

MAX_CHARS = 120_000


@dataclass(frozen=True)
class Extraction:
    status: str
    text: str = ""


WALLS = (
    ("captcha", r"\bcaptcha\b|verify (?:that )?you are human|i.m not a robot"),
    ("login_required", r"^(?:sign in|log ?in)(?:\s*[|–-].*)?$|(?:sign in|log ?in) (?:to continue|to view)"),
    ("consent_wall", r"consent required|before you continue|accept cookies to continue"),
    ("blocked", r"access denied|just a moment|checking your browser|security challenge"),
    ("http_error", r"^(?:404|403|500|503)\b|page not found|internal server error|service unavailable"),
)


def wall_status(body: bytes) -> str | None:
    try:
        root = html.fromstring(body)
    except (etree.ParserError, ValueError):
        return None
    for node in root.xpath("//script|//style"):
        node.drop_tree()
    headings = [" ".join(node.text_content().split()) for node in root.xpath("//title|//h1")]
    visible = " ".join(root.text_content().split())
    if len(visible) < 500:
        headings.append(visible)
    for state, pattern in WALLS:
        if any(re.search(pattern, t, re.IGNORECASE) for t in headings):
            return state
    if root.xpath('//input[translate(@type,"PASSWORD","password")="password"]') and len(visible) < 500:
        return "login_required"
    return None


def extract(body: bytes, http_status: int = 200) -> Extraction:
    state = wall_status(body)
    if state:
        return Extraction(state)
    if http_status in {401, 403, 404}:
        return Extraction({401: "login_required", 403: "blocked", 404: "not_found"}[http_status])
    if not 200 <= http_status < 300:
        return Extraction("http_error")
    text = trafilatura.extract(body, include_comments=False, include_tables=True) if body.strip() else None
    return Extraction("ok", text[:MAX_CHARS]) if text else Extraction("unavailable")
