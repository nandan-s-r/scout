"""Assess structured, evidence-linked facts about one candidate at a supplied cutoff."""

import re
from dataclasses import dataclass
from datetime import date, datetime
from typing import Literal

from .dates import within_ten_years

type State = Literal["pass", "fail", "unknown", "review"]


@dataclass(frozen=True)
class Fact:
    evidence_id: str
    kind: str
    value: str
    entity: str | None = None
    as_of: date | None = None

    def __post_init__(self):
        if not self.evidence_id.strip() or not self.value.strip():
            raise ValueError("A fact requires evidence and a value")


@dataclass(frozen=True)
class Result:
    state: State
    reason: str
    evidence_ids: tuple[str, ...]
    assessed_at: datetime


@dataclass(frozen=True)
class Assessment:
    research_as_of: date
    assessed_at: datetime

    def __post_init__(self):
        if self.assessed_at.utcoffset() is None:
            raise ValueError("Assessment timestamp requires a timezone")

    def result(self, state: State, reason: str, facts: list[Fact]) -> Result:
        return Result(state, reason, tuple(dict.fromkeys(f.evidence_id for f in facts)), self.assessed_at)

    def age(self, facts: list[Fact]) -> Result:
        legal = [f for f in facts if f.kind == "legal_incorporation_date"]
        if not legal:
            return self.result("unknown", "Legal incorporation evidence missing", facts)
        if len({(f.entity, f.value) for f in legal}) != 1 or not legal[0].entity:
            return self.result("review", "Legal entity or date needs resolution", legal)
        try:
            value = legal[0].value
            if not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", value):
                raise ValueError
            incorporated = date.fromisoformat(value)
        except ValueError:
            return self.result("review", "Exact legal date unresolved", legal)
        fits = within_ten_years(incorporated, self.research_as_of)
        return self.result("pass" if fits else "fail", "Compared legal date with mandate window", legal)

    def india_base(self, facts: list[Fact]) -> Result:
        bases = {f.value for f in facts if f.kind in {"operating_base_country", "hq_country"}}
        if any(f.kind == "parent_country" and f.value != "IN" for f in facts) and (
            "IN" in bases or any(f.kind == "operations_country" and f.value == "IN" for f in facts)
        ):
            return self.result("review", "India operations under foreign parent", facts)
        if not bases:
            return self.result("unknown", "Operating base or HQ evidence missing", facts)
        if len(bases) > 1 or not all(re.fullmatch("[A-Z]{2}", b) for b in bases):
            return self.result("review", "Operating geography unresolved", facts)
        return self.result("pass" if bases == {"IN"} else "fail", "Reported operating geography", facts)

    def stage(self, facts: list[Fact], stages: set[str]) -> Result:
        # as_of is the effective date of the current-stage assessment, never a round date.
        current = [f for f in facts if f.kind == "assessed_current_stage" and f.as_of == self.research_as_of]
        values = {f.value for f in current}
        if not values or values == {"unknown"}:
            return self.result("unknown", "No current stage assessment at cutoff", facts)
        if len(values) != 1:
            return self.result("review", "Current assessments disagree", current)
        return self.result(
            "pass" if values <= stages else "fail", "Compared assessed stage with mandate", current
        )

    def evidence_dimension(
        self,
        dimension: Literal["company_identity", "subtheme_relevance", "product_startup"],
        facts: list[Fact],
    ) -> Result:
        """Evaluate separately sourced findings already linked to this entity and mandate."""
        findings = [f for f in facts if f.kind == dimension]
        values = {f.value for f in findings}
        if not findings or values == {"unknown"}:
            return self.result("unknown", f"No resolved {dimension} evidence", facts)
        if values == {"supported"}:
            return self.result("pass", f"Evidence supports {dimension}", findings)
        if values == {"contradicted"}:
            return self.result("fail", f"Evidence contradicts {dimension}", findings)
        return self.result("review", f"Resolve evidence for {dimension}", findings)

    def fundraising_intent(self, facts: list[Fact], recent_since: date) -> Result:
        if recent_since > self.research_as_of:
            raise ValueError("Recency window must precede cutoff")
        recent = [
            f
            for f in facts
            if f.kind in {"founder_confirmed_fundraising", "reported_current_fundraising"}
            and f.as_of is not None
            and recent_since <= f.as_of <= self.research_as_of
        ]
        values = {f.value for f in recent}
        if values == {"yes"}:
            return self.result("pass", "Explicit recent fundraising intent", recent)
        if values == {"no"}:
            return self.result("fail", "Recent report explicitly rules out fundraising", recent)
        if recent:
            return self.result("review", "Fundraising evidence unresolved", recent)
        return self.result("unknown", "No explicit recent fundraising evidence", facts)


MANDATORY = {
    "company_identity",
    "incorporation_age",
    "india_base",
    "current_stage",
    "subtheme_relevance",
    "product_startup",
}


def counts_as_qualified(
    dimensions: dict[str, Result], *, researched_profile: bool, dossier_reviewed: bool
) -> bool:
    """Reporting predicate. Human review state is supplied by the control plane."""
    return (
        researched_profile
        and dossier_reviewed
        and all(name in dimensions and dimensions[name].state == "pass" for name in MANDATORY)
    )
