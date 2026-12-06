"""Extract only the named Stage-II selections in C-DOT's March 2026 cohort report."""

import re

from lxml import etree, html


def parse_samarth(body: bytes, _url: str) -> list[dict[str, str]]:
    try:
        # PIB declares UTF-8 in its release. Its bullet marker is outside ASCII.
        root = html.fromstring(body, parser=html.HTMLParser(encoding="utf-8"))
    except (etree.ParserError, ValueError) as exc:
        raise ValueError("Unreadable Samarth release") from exc
    paragraphs = [" ".join(p.text_content().split()) for p in root.xpath("//p")]
    article = " ".join(paragraphs)
    programme = "Cohort-II of the 'Samarth' Incubation Program"
    sector = "Telecom and ICT sector"
    decision = "selected for the Stage-II grant"
    if programme not in article or sector not in article:
        raise ValueError("Samarth cohort context unavailable")
    for i, p in enumerate(paragraphs):
        if "following top five startups" not in p or decision not in p or "Cohort-II" not in p:
            continue
        names = []
        for item in paragraphs[i + 1 :]:
            if not item:
                continue
            match = re.fullmatch(r"[·•]\s*(.{2,200})", item)
            if not match:
                break
            names.append(match[1])
        # Never infer names from the surrounding narrative, captions or the previous cohort.
        if len(names) != 5 or len(set(names)) != 5:
            raise ValueError("Incomplete or ambiguous Stage-II recipient list")
        return [
            {
                "name": name,
                "samarth.programme": programme,
                "samarth.programme_sector": sector,
                "samarth.selection": decision,
            }
            for name in names
        ]
    raise ValueError("Samarth Stage-II recipient list unavailable")
