"""Map attributed claims into the six independent mandate dimensions."""

from collections import defaultdict
from datetime import date, datetime

from ..collectors.company import clean, hostname
from ..collectors.discovery import terms
from ..collectors.phrases import phrase_matches
from ..contracts import (
    DateValue,
    DimensionResult,
    QualificationAssessment,
    TextValue,
    UrlValue,
)
from .rules import Assessment, Fact


def topic_label(value):
    return " ".join((value or "").lower().split())


def assessment(job, evidence, *, plan=None):
    cutoff = date.fromisoformat(job.mandate.research_as_of)
    assessed_at = datetime.fromisoformat(job.company_context.inputs_as_of)
    rules = Assessment(cutoff, assessed_at)
    facts = defaultdict(list)
    disputes = defaultdict(list)
    category_fields = {
        "feed.category", "samarth.programme_sector", "incubator.listed_sector", "national_startup_awards.category"
    }
    paths = {
        "name": "company_identity",
        "website": "company_identity",
        "legal.incorporation_date": "incorporation_age",
        "incorporation_date": "incorporation_age",
        "headquarters.country": "india_base",
        "operating_base.country": "india_base",
        "parent.country": "india_base",
        "stage.assessed_current": "current_stage",
        "company.description": "subtheme_relevance",
        "product.description": "subtheme_relevance",
        "subtheme.relevance": "subtheme_relevance",
        "product.startup": "product_startup",
    }
    sector = topic_label(job.sector)
    subtheme = topic_label(job.subtheme)
    query = topic_label(job.query)
    # Older servers send the profile refresh label as a query. A company name
    # gives us no technology to qualify, even if the record has past reviews.
    generic_refresh = not subtheme and query == topic_label("Research " + job.company_context.display_name)
    requested = "" if generic_refresh else subtheme or query or sector
    expected_sector = sector if subtheme or (query and query != sector) else ""
    topic = terms(requested)
    for item in evidence:
        dimension = "subtheme_relevance" if item.field_path in category_fields else paths.get(item.field_path)
        if not dimension or item.status not in {"excerpt_grounded", "analyst_confirmed", "disputed"}:
            continue
        if item.field_path == "subtheme.relevance":
            # Term bags lose word order and qualifiers. Only an exact scoped
            # human determination may pass or dispute the requested mandate.
            if (
                not requested
                or not isinstance(item.value, TextValue)
                or topic_label(item.value.text) != requested
                or topic_label(item.topic_sector) != expected_sector
            ):
                continue
        if item.status == "disputed":
            if dimension == "subtheme_relevance" and item.field_path != "subtheme.relevance" and (
                not topic or not isinstance(item.value, TextValue) or not topic <= terms(item.value.text)
            ):
                continue
            disputes[dimension].append(item.claim_id)
            continue
        value = item.value
        field = item.field_path
        fact = None
        if field in {"name", "website"}:
            # A reviewed alias keeps its historical name and original claim subject.
            if field == "name" and item.subject_id != job.company_id:
                continue
            if field == "name" and isinstance(value, TextValue):
                same = clean(value.text).casefold() == clean(job.company_context.display_name).casefold()
                fact = Fact(item.claim_id, dimension, "name_only" if same else "conflict")
            if field == "website" and isinstance(value, UrlValue) and hostname(value.url):
                fact = Fact(item.claim_id, "domain", hostname(value.url))
        elif dimension == "incorporation_age" and item.subject_type == "legal_entity":
            if isinstance(value, DateValue):
                legal_date = value.date if value.precision == "day" else value.date[:4]
                fact = Fact(item.claim_id, "legal_incorporation_date", legal_date, item.subject_id)
        elif isinstance(value, TextValue) and value.text.strip():
            if dimension == "india_base":
                kind = {
                    "headquarters.country": "hq_country",
                    "operating_base.country": "operating_base_country",
                    "parent.country": "parent_country",
                }[field]
                country = value.text.strip().upper()
                fact = Fact(item.claim_id, kind, "IN" if country == "INDIA" else country)
            elif dimension == "current_stage" and item.status == "analyst_confirmed" and item.valid_from:
                fact = Fact(
                    item.claim_id,
                    "assessed_current_stage",
                    value.text,
                    as_of=date.fromisoformat(item.valid_from),
                )
            elif field == "subtheme.relevance" and item.status == "analyst_confirmed":
                fact = Fact(item.claim_id, dimension, "supported")
            elif dimension == "subtheme_relevance" and requested and (
                phrase_matches([value.text], plan.phrases) if plan else topic and topic <= terms(value.text)
            ):
                fact = Fact(item.claim_id, dimension, "category_match" if field in category_fields else "topic_mentioned")
            elif (
                dimension == "product_startup"
                and item.status == "analyst_confirmed"
                and value.text in {"supported", "contradicted"}
            ):
                fact = Fact(item.claim_id, dimension, value.text)
        if fact is not None:
            facts[dimension].append(fact)
    identity = facts["company_identity"]
    domains = {f.value for f in identity if f.kind == "domain"}
    if job.company_context.primary_domain:
        domains.add(job.company_context.primary_domain.lower())
    has_name = any(f.value == "name_only" for f in identity)
    if len(domains) == 1 and has_name and not any(f.value == "conflict" for f in identity):
        # A domain attributed by only one directory still needs independent confirmation.
        website_sources = {
            x.snapshot_id
            for x in evidence
            if x.field_path == "website"
            and isinstance(x.value, UrlValue)
            and hostname(x.value.url) in domains
            and x.status in {"excerpt_grounded", "analyst_confirmed"}
        }
        checked = bool(
            job.company_context.primary_domain
            or any(x.status == "analyst_confirmed" and x.field_path == "website" for x in evidence)
        )
        identity_state = "pass" if checked else "review"
        identity_reason = (
            "Company name and canonical domain agree"
            if checked
            else f"Reported company website needs confirmation ({len(website_sources)} source observations)"
        )
    else:
        identity_state = "review" if identity else "unknown"
        identity_reason = "Company identity requires an unambiguous name and domain"
    relevance = facts["subtheme_relevance"]
    reviewed = [f for f in relevance if f.value == "supported"]
    if reviewed:
        relevance_result = rules.evidence_dimension("subtheme_relevance", reviewed)
    elif relevance:
        relevance_result = rules.result(
            "review",
            "Source category matches the topic; verify the company's own technology"
            if any(f.value == "category_match" for f in relevance)
            else "Description mentions the topic; verify technical relevance",
            relevance,
        )
    else:
        relevance_result = rules.evidence_dimension("subtheme_relevance", [])
    results = {
        "company_identity": rules.result(identity_state, identity_reason, identity),
        "india_base": rules.india_base(facts["india_base"]),
        "incorporation_age": rules.age(facts["incorporation_age"]),
        "current_stage": rules.stage(facts["current_stage"], set(job.stages or ["pre-seed", "seed", "pre-Series A"])),
        "subtheme_relevance": relevance_result,
        "product_startup": rules.evidence_dimension("product_startup", facts["product_startup"]),
    }
    dimensions = {}
    for name, result in results.items():
        state, reason = result.state, result.reason
        if disputes[name]:
            state, reason = "review", "An analyst disputed evidence for this dimension"
        if job.company_context.evidence_truncated and state != "review":
            state, reason = "review", "The company's evidence exceeded the bounded review window"
        dimensions[name] = DimensionResult(
            state=state,
            reasons=[reason],
            evidence_claim_keys=list(dict.fromkeys([*result.evidence_ids, *disputes[name]])),
        )
    return QualificationAssessment(
        subject_ref=job.company_id,
        mandate_version_id=job.mandate.mandate_version_id,
        research_as_of=job.mandate.research_as_of,
        assessed_at=job.company_context.inputs_as_of,
        rules_version="company-screen-v3",
        dimensions=dimensions,
    )
