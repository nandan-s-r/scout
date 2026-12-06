"""Resolve a research request against a bounded, locally editable vocabulary and the source registry."""

import re
from pathlib import Path
from typing import Annotated

import yaml
from pydantic import BaseModel, ConfigDict, Field, model_validator

from .collection import digest
from .collectors.catalog import company_page_ready, listing_ready
from .collectors.company import hostname
from .collectors.phrases import phrase_key
from .collectors.registry import Source
from .contracts import DiscoveryPlan, Job, PlanSource, SourceFamily
from .research import domain_hints

Phrase = Annotated[str, Field(min_length=1, max_length=150)]
SourceID = Annotated[str, Field(max_length=100, pattern="^[a-z][a-z0-9_]*$")]
Question = Annotated[str, Field(min_length=1, max_length=300)]


class Theme(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    name: Phrase
    aliases: list[Phrase] = Field(default_factory=list, max_length=30)
    preferred_sources: list[SourceID] = Field(default_factory=list, max_length=32)
    preferred_families: list[SourceFamily] = Field(default_factory=list, max_length=10)
    questions: list[Question] = Field(default_factory=list, max_length=5)


class Vocabulary(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    version: Annotated[str, Field(min_length=1, max_length=50)]
    themes: list[Theme] = Field(max_length=100)

    @model_validator(mode="after")
    def unambiguous(self):
        claimed = set()
        for theme in self.themes:
            keys = {phrase_key(v) for v in [theme.name, *theme.aliases]}
            if "" in keys or keys & claimed:
                raise ValueError("Each vocabulary phrase must identify exactly one topic")
            claimed.update(keys)
        return self


def load_vocabulary(path: Path) -> Vocabulary:
    if not path.exists():
        return Vocabulary(version="literal-v1", themes=[])
    with path.open("rb") as stream:
        body = stream.read(128 * 1024 + 1)
    if len(body) > 128 * 1024:
        raise ValueError("Vocabulary exceeds 128 KiB")
    try:
        document = yaml.safe_load(body)
    except (yaml.YAMLError, RecursionError) as exc:
        raise ValueError("Invalid subtheme vocabulary YAML") from exc
    return Vocabulary.model_validate(document)


def topic_for(job: Job) -> str:
    if job.subtheme and job.subtheme.strip():
        return job.subtheme.strip()
    query = (job.query or "").strip()
    if job.company_context and query.casefold() == ("Research " + job.company_context.display_name).casefold():
        query = ""
    if query:
        # Strip only an unambiguous request frame, leaving arbitrary technical phrases intact.
        query = re.sub(
            r"^.*?\b(?:working on|speciali[sz]ing in|focused on|focusing on)\s+",
            "",
            query,
            count=1,
            flags=re.IGNORECASE,
        )
        query = re.sub(r"^(?:find|discover|research|show me)\s+", "", query, flags=re.IGNORECASE)
        query = re.sub(
            r"^(?:(?:India[- ]based|seed[- ]stage|pre[- ]seed|early[- ]stage)\s+)+",
            "",
            query,
            flags=re.IGNORECASE,
        )
        query = re.sub(r"(?:^|\s+)(?:startups?|companies)(?:\s+in\s+India)?[.!?]?$", "", query, flags=re.IGNORECASE)
    return (query or job.sector or "").strip()[:300]


def source_hash(source):
    return digest(source.model_dump(mode="json", exclude={"last_attempt", "last_success", "error_state"}))


def draft_plan(job: Job, sources: dict[str, Source], vocabulary_path: Path) -> DiscoveryPlan:
    vocab = load_vocabulary(vocabulary_path)
    topic = topic_for(job)
    key = phrase_key(topic)
    theme = next((t for t in vocab.themes if key in {phrase_key(v) for v in [t.name, *t.aliases]}), None)
    phrases = []
    seen = set()
    for value in [topic, theme.name, *theme.aliases] if theme else [topic]:
        ident = phrase_key(value)
        if ident and ident not in seen:
            seen.add(ident)
            phrases.append(value)
    candidates = [s for s in sources.values() if listing_ready(s)]
    if job.kind == "company_research":
        context = job.company_context
        domains = domain_hints(context) if context else set()
        disputed = context and any(
            item.field_path == "website" and item.status == "disputed" for item in context.evidence
        )
        candidates = [
            source
            for source in sources.values()
            if len(domains) == 1
            and not disputed
            and company_page_ready(source)
            and hostname(source.url) in domains
        ]
    ids = theme.preferred_sources if theme else []
    families = theme.preferred_families if theme else []
    candidates.sort(
        key=lambda s: (
            ids.index(s.id) if s.id in ids else len(ids),
            families.index(s.family) if s.family in families else len(families),
            s.id,
        )
    )
    questions = [
        "Which source links the company identity and its own product to the requested technology?",
        "Which evidence establishes the operating base in India and the exact legal incorporation date?",
        "What dated evidence supports the current stage under the mandate?",
    ]
    if theme:
        questions.extend(theme.questions)
    return DiscoveryPlan(
        version=1,
        topic=topic,
        phrases=phrases,
        vocabulary_version=vocab.version,
        evidence_questions=questions,
        page_limit=job.limits.max_pages,
        search_limit=job.limits.max_searches,
        source_targets=[PlanSource(source_id=s.id, config_hash=source_hash(s)) for s in candidates[:100]],
    )


def authorized_targets(plan, sources):
    active, gaps = {}, []
    for target in plan.source_targets:
        current = sources.get(target.source_id)
        if current and current.enabled and source_hash(current) == target.config_hash:
            active[current.id] = current
        else:
            gaps.append(f"{target.source_id}: source configuration changed since planning")
    return active, gaps
