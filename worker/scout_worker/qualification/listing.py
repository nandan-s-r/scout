"""Translate a directory candidate into the six mandate dimensions at the job's cutoff."""

from collections import defaultdict
from datetime import date, datetime

from ..contracts import Claim, DimensionResult, Dimensions, Job, QualificationAssessment
from .rules import Assessment


def _review(reason: str, claims: list[Claim]) -> DimensionResult:
    return DimensionResult(
        state="review", reasons=[reason], evidence_claim_keys=[c.claim_key for c in claims]
    )


def listing_assessments(
    job: Job, claims: list[Claim], assessed_at: str, *, match_version: int = 4
) -> list[QualificationAssessment]:
    if job.mandate is None:
        return []
    rules = Assessment(date.fromisoformat(job.mandate.research_as_of), datetime.fromisoformat(assessed_at))

    def dimension(result):
        return DimensionResult(
            state=result.state, reasons=[result.reason], evidence_claim_keys=list(result.evidence_ids)
        )

    groups = defaultdict(list)
    for claim in claims:
        groups[claim.subject_ref].append(claim)
    results = []
    for subject, facts in groups.items():
        names = [c for c in facts if c.field_path in {"name", "website"}]
        topic_fields = {"national_startup_awards.category", "incubator.listed_sector", "product.description"}
        if match_version >= 4:
            topic_fields.update({"samarth.programme_sector", "feed.category"})
        subject_evidence = [c for c in facts if c.field_path in topic_fields]
        descriptions = [c for c in facts if c.field_path == "product.description"]
        geography = dimension(rules.india_base([]))
        for claim in facts:
            if claim.field_path == "national_startup_awards.reported_state":
                geography = DimensionResult(
                    state="unknown",
                    reasons=[
                        "The award lists a state. Current headquarters or operating base needs separate evidence."
                    ],
                    evidence_claim_keys=[claim.claim_key],
                )
        product = (
            _review("Confirm that the listed description refers to this company's own product.", descriptions)
            if descriptions
            else dimension(rules.evidence_dimension("product_startup", []))
        )
        results.append(
            QualificationAssessment(
                subject_ref=subject,
                mandate_version_id=job.mandate.mandate_version_id,
                research_as_of=job.mandate.research_as_of,
                assessed_at=assessed_at,
                rules_version="listing-screen-v1",
                dimensions=Dimensions(
                    company_identity=_review("Resolve the listed company to its legal entity.", names),
                    india_base=geography,
                    incorporation_age=dimension(rules.age([])),
                    current_stage=dimension(rules.stage([], set(job.stages or []))),
                    subtheme_relevance=_review(
                        "Confirm the listing match against the company's technology and the requested subtheme.",
                        subject_evidence or names,
                    ),
                    product_startup=product,
                ),
            )
        )
    return results
