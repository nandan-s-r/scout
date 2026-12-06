"""Read bounded RSS/Atom entries without following links or resolving XML entities."""

from urllib.parse import urljoin, urlsplit

from lxml import etree


def feed_rows(body: bytes, url: str, *, company_directory: bool) -> list[dict[str, str]]:
    parser = etree.XMLParser(resolve_entities=False, no_network=True, load_dtd=False, huge_tree=False)
    try:
        root = etree.fromstring(body, parser=parser)
    except etree.XMLSyntaxError as exc:
        raise ValueError("Unreadable feed") from exc
    if root.getroottree().docinfo.doctype:
        raise ValueError("Feed DTDs are unsupported")

    atom = "{http://www.w3.org/2005/Atom}"
    if root.tag == atom + "feed":
        items = root.findall(atom + "entry")
        prefix = atom
    elif root.tag == "rss":
        items = root.findall("channel/item")
        prefix = ""
    else:
        raise ValueError("Unsupported feed layout")
    rows = []
    for item in items:
        title = " ".join((item.findtext(prefix + "title") or "").split())
        if not title or len(title) > (200 if company_directory else 500):
            continue
        # Ordinary feed titles are articles. An operator must explicitly select the
        # directory format after verifying titles are organization names in this source.
        row = {"name" if company_directory else "feed.title": title}
        category = item.find(prefix + "category")
        if category is not None:
            value = (category.get("term") if prefix else category.text) or ""
            if value.strip():
                row["feed.category"] = " ".join(value.split())[:200]
        if not company_directory:
            if prefix:
                links = [
                    link.get("href")
                    for link in item.findall(prefix + "link")
                    if link.get("rel", "alternate") == "alternate"
                ]
            else:
                links = [item.findtext("link")]
            for link in links:
                if not link:
                    continue
                try:
                    article = urljoin(url, link.strip())
                    parts = urlsplit(article)
                except ValueError:
                    continue
                if (
                    parts.scheme in {"http", "https"}
                    and parts.hostname
                    and parts.username is None
                    and len(article) <= 500
                ):
                    row["feed.entry_url"] = article
                    break
        rows.append(row)
    if not rows:
        raise ValueError("No usable feed entries")
    return rows
