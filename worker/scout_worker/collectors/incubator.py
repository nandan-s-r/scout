"""Parse the public FSID listing without following company or social links."""

from dataclasses import dataclass
from urllib.parse import urljoin, urlsplit

from lxml import etree, html

from ..retrieval.text import wall_status


@dataclass(frozen=True)
class Incubatee:
    name: str
    website: str | None
    description: str | None
    listing_url: str
    source_id: str = "fsid_iisc_incubatees"
    sector: str = ""


def _text(nodes):
    return " ".join(" ".join(word for node in nodes for word in node.itertext()).split())


def _website(listing_url, links):
    for link in links:
        try:
            website = urljoin(listing_url, link)
            parts = urlsplit(website)
            if parts.scheme in {"https", "http"} and parts.hostname and parts.username is None:
                return website
        except ValueError:
            continue
    return None


def parse_fsid(body: bytes, listing_url: str) -> list[Incubatee]:
    if status := wall_status(body):
        raise ValueError(f"Unavailable listing ({status})")
    try:
        root = html.fromstring(body)
    except (etree.ParserError, ValueError) as exc:
        raise ValueError("Unrecognised incubatee listing") from exc
    results = []
    for listing in root.xpath('//*[@id="companies"]'):
        for card in listing.find_class("company-item-row"):
            name = _text(card.find_class("name"))
            if not name:
                continue
            links = [
                a.get("href")
                for group in card.find_class("social-links")
                for a in group.xpath(
                    './/a[@href][.//img[contains(@src,"website") or contains(@alt,"Website")]]'
                )
            ]
            results.append(
                Incubatee(
                    name,
                    _website(listing_url, links),
                    _text(card.find_class("description")) or None,
                    listing_url,
                    sector=_text(card.find_class("domain")),
                )
            )
    for card in root.xpath('//*[@id="incubatees"]//article'):
        name = _text(card.xpath("(.//h2|.//h3)[1]"))
        if name:
            results.append(
                Incubatee(
                    name,
                    _website(listing_url, card.xpath('.//a[@rel="external"]/@href')),
                    _text(card.xpath(".//p[1]")) or None,
                    listing_url,
                )
            )
    if not results:
        raise ValueError("Unrecognised or empty incubatee listing")
    return results
