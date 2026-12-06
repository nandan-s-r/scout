"""Strict wire models for Scout contracts v1.0. Omitted optional fields stay off the wire."""

import re
from datetime import date, datetime
from typing import Annotated, Literal
from urllib.parse import urlsplit

from pydantic import (
    AfterValidator,
    BaseModel,
    ConfigDict,
    Field,
    TypeAdapter,
    model_validator,
)


def unique(values):
    if len(values) != len(set(values)):
        raise ValueError("Duplicate items")
    return values


def iso_date(value):
    date.fromisoformat(value)
    return value


def timestamp(value):
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}[Tt]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:[Zz]|[+-]\d{2}:\d{2})", value):
        raise ValueError("Expected RFC 3339 timestamp")
    datetime.fromisoformat(value.upper())
    return value


def uri(value):
    if not urlsplit(value).scheme or re.search(r"[\s\x00-\x1f]", value):
        raise ValueError("Expected absolute URI")
    return value


class WireModel(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)


SchemaVersion = Literal["1.0"]

Stage = Literal["pre-seed", "seed", "pre-Series A"]

Identifier = Annotated[
    str, Field(pattern="^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
]


class ResearchRequest(WireModel):
    schema_version: SchemaVersion
    request_type: Literal["live_discovery", "company_research", "stored_filter"]
    public_search_query: Annotated[str, Field(min_length=2, max_length=150, pattern=r"\S", exclude_if=lambda s: s is None)] = None
    query: Annotated[str, Field(max_length=300, min_length=2, exclude_if=lambda s: s is None)] = None
    continuation_assessment_id: Annotated[Identifier, Field(exclude_if=lambda s: s is None)] = None
    sector: Annotated[str, Field(max_length=100)] | None = None
    subtheme: Annotated[str, Field(max_length=150)] | None = None
    stages: Annotated[list[Stage], Field(max_length=3), AfterValidator(unique)] = None
    depth: Literal["quick_screen", "researched_profile"]
    target_results: Annotated[int, Field(ge=1, le=50)] = 25
    company_id: Identifier = None
    mandate_version: Literal["server-selected-current-version"] = None
    idempotency_key: Identifier

    @model_validator(mode="after")
    def require_company(self):
        if self.continuation_assessment_id is not None and (self.request_type != "company_research" or self.depth != "researched_profile"):
            raise ValueError("continuation requires company_research at researched_profile depth")
        if self.query is None and self.continuation_assessment_id is None:
            raise ValueError("a query or a continuation assessment is required")
        if self.request_type == "company_research" and self.company_id is None:
            raise ValueError("company_research requires company_id")
        return self


JobKind = Literal["discovery", "company_research", "draft"]

JobState = Literal[
    "queued",
    "leased",
    "running",
    "waiting_quota",
    "waiting_review",
    "completed",
    "partial",
    "failed",
    "cancelled",
]

Depth = Literal["quick_screen", "researched_profile", "deep_diligence"]

CalendarDate = Annotated[str, Field(pattern="^\\d{4}-\\d{2}-\\d{2}$"), AfterValidator(iso_date)]


class Mandate(WireModel):
    mandate_version_id: Identifier
    geography: Literal["IN"]
    max_incorporation_age_years: Literal[10]
    research_as_of: CalendarDate


class JobLimits(WireModel):
    max_searches: Annotated[int, Field(ge=0)]
    max_pages: Annotated[int, Field(ge=0)]
    max_active_seconds: Annotated[int, Field(ge=0)]
    max_fetch_bytes: int = 3145728
    max_extracted_chars: int = 120000
    fetch_timeout_seconds: int = 20
    max_redirects: int = 3


StepStatus = Literal["pending", "running", "completed", "failed", "skipped"]

Sha256 = Annotated[str, Field(pattern="^[0-9a-f]{64}$")]


class PlanSource(WireModel):
    source_id: Annotated[str, Field(max_length=100, pattern="^[a-z][a-z0-9_]*$")]
    config_hash: Sha256


PlanText = Annotated[str, Field(min_length=1, max_length=300)]


class DiscoveryPlan(WireModel):
    version: Literal[1]
    topic: Annotated[str, Field(max_length=300)]
    phrases: Annotated[list[PlanText], Field(max_length=32)]
    source_targets: Annotated[list[PlanSource], Field(max_length=100)]
    evidence_questions: Annotated[list[PlanText], Field(max_length=8)]
    vocabulary_version: Annotated[str, Field(min_length=1, max_length=50)]
    page_limit: Annotated[int, Field(ge=0, le=2147483647)]
    search_limit: Annotated[int, Field(ge=0, le=2147483647)]


class JobStep(WireModel):
    step_key: Annotated[str, Field(pattern="^[a-z_]+:[A-Za-z0-9_-]+(:[A-Za-z0-9_.-]+)*:v\\d+$")]
    status: StepStatus
    input_hash: Sha256
    policy_version: str
    schema_version: SchemaVersion
    output_hash: Sha256 | None = None
    output_refs: list[Identifier] = None


Timestamp = Annotated[str, AfterValidator(timestamp)]

SourceFamily = Literal[
    "incubator",
    "company_site",
    "investor_site",
    "funding_publisher",
    "grant_programme",
    "legal_registry",
    "research_ip",
    "developer",
    "founder_provided",
    "search_result",
]


class SourceSnapshot(WireModel):
    extraction_status: Literal["extracted", "no_usable_text", "not_extracted"] = "not_extracted"
    snapshot_id: Identifier
    source_id: Annotated[str, Field(max_length=100, min_length=1)]
    canonical_url: Annotated[str, Field(pattern="^https?://"), AfterValidator(uri)]
    final_url: Annotated[str, Field(pattern="^https?://"), AfterValidator(uri)]
    fetch_status: Literal[
        "ok",
        "blocked",
        "captcha",
        "login_required",
        "consent_wall",
        "not_found",
        "http_error",
        "timeout",
        "too_large",
        "disallowed_by_policy",
        "network_error",
    ]
    http_status: Annotated[int, Field(ge=100, le=599)] | None = None
    content_type: Annotated[str, Field(max_length=200)] | None = None
    content_hash: Sha256 | None = None
    byte_length: Annotated[int, Field(ge=0, le=3145728)] | None = None
    extracted_chars: Annotated[int, Field(ge=0, le=120000)] | None = None
    retrieved_at: Timestamp
    published_at: Timestamp | None = None
    source_family: SourceFamily
    parser_version: Annotated[str, Field(max_length=50)]
    from_cache: bool = False
    excerpt: Annotated[str, Field(max_length=2000)] | None = None


SubjectType = Literal["company", "legal_entity", "person", "company_person_role", "funding_event"]


class TextValue(WireModel):
    kind: Literal["text"]
    text: Annotated[str, Field(max_length=2000)]


class DateValue(WireModel):
    kind: Literal["date"]
    date: CalendarDate
    precision: Literal["day", "month", "year"]


DecimalString = Annotated[str, Field(pattern="^-?\\d+(\\.\\d+)?$")]

Currency = Annotated[str, Field(pattern="^[A-Z]{3}$")]


class MoneyValue(WireModel):
    kind: Literal["money"]
    amount: DecimalString
    currency: Currency
    original_text: Annotated[str, Field(max_length=200)] = None
    instrument: Literal["equity", "debt", "convertible", "grant", "unknown"] = None


class NumberValue(WireModel):
    kind: Literal["number"]
    number: DecimalString
    unit: str | None = None


class BooleanValue(WireModel):
    kind: Literal["boolean"]
    bool: bool


class UrlValue(WireModel):
    kind: Literal["url"]
    url: Annotated[str, AfterValidator(uri)]


class UnknownValue(WireModel):
    kind: Literal["unknown"]
    reason: Annotated[str, Field(max_length=500, min_length=3)]


ClaimValue = TextValue | DateValue | MoneyValue | NumberValue | BooleanValue | UrlValue | UnknownValue


class ExistingEvidence(WireModel):
    topic_sector: Annotated[str, Field(min_length=1, max_length=100, exclude_if=lambda s: s is None)] = None
    claim_id: Identifier
    subject_type: Literal["company", "legal_entity"]
    subject_id: Identifier
    field_path: str
    value: ClaimValue
    valid_from: CalendarDate | None
    status: Literal["candidate", "schema_validated", "excerpt_grounded", "analyst_confirmed", "disputed"]
    snapshot_id: Identifier


class CompanyContext(WireModel):
    display_name: str
    primary_domain: str | None
    inputs_as_of: Timestamp
    evidence_truncated: bool
    evidence: Annotated[list[ExistingEvidence], Field(max_length=50)]


class Job(WireModel):
    job_id: Identifier
    parent_job_id: Identifier | None = None
    kind: JobKind
    state: JobState
    workspace_id: Identifier
    request_id: Identifier
    company_id: Identifier | None = None
    research_cycle_id: Identifier | None = None
    depth: Depth
    target_results: Annotated[int, Field(ge=1, le=50)] = 25
    public_search_query: Annotated[str, Field(min_length=2, max_length=150, pattern=r"\S", exclude_if=lambda s: s is None)] = None
    query: str = None
    sector: str | None = None
    subtheme: str | None = None
    stages: list[Stage] = None
    mandate: Mandate = None
    company_context: CompanyContext = None
    limits: JobLimits
    completed_steps: list[JobStep]


WorkerClaimStatus = Literal["candidate", "schema_validated", "excerpt_grounded"]


class ClaimSupport(WireModel):
    snapshot_id: Identifier
    quote: Annotated[str, Field(max_length=1200, min_length=1)]
    start_offset: Annotated[int, Field(ge=0)]
    end_offset: Annotated[int, Field(ge=1)]
    normalisation: Literal["collapse_whitespace_v1"] = "collapse_whitespace_v1"


class Claim(WireModel):
    claim_key: Annotated[str, Field(max_length=200)]
    subject_type: SubjectType
    subject_ref: Annotated[str, Field(max_length=200)]
    field_path: Annotated[str, Field(max_length=100, pattern="^[a-z_]+(\\.[a-z_]+)*$")]
    value: ClaimValue
    valid_from: CalendarDate | None = None
    event_date: CalendarDate | None = None
    status: WorkerClaimStatus
    source_role: Literal["first_party", "independent", "syndicated", "official_record", "unknown"]
    origin_family: Annotated[str, Field(max_length=200)] | None = None
    extractor_version: Annotated[str, Field(max_length=100)]
    model_version: Annotated[str, Field(max_length=100)] | None = None
    prompt_version: Annotated[str, Field(max_length=100)] | None = None
    support: Annotated[list[ClaimSupport], Field(max_length=5, min_length=1)]


RuleState = Literal["pass", "fail", "unknown", "review"]


class DimensionResult(WireModel):
    state: RuleState
    reasons: Annotated[list[Annotated[str, Field(max_length=300)]], Field(min_length=1)]
    evidence_claim_keys: list[str]


class Dimensions(WireModel):
    company_identity: DimensionResult
    india_base: DimensionResult
    incorporation_age: DimensionResult
    current_stage: DimensionResult
    subtheme_relevance: DimensionResult
    product_startup: DimensionResult


class QualificationAssessment(WireModel):
    subject_ref: Annotated[str, Field(max_length=200)]
    mandate_version_id: Identifier
    research_as_of: CalendarDate
    assessed_at: Timestamp
    rules_version: Annotated[str, Field(max_length=50)]
    dimensions: Dimensions


class Draft(WireModel):
    schema_version: SchemaVersion
    recipient_person_id: Identifier
    goal: Annotated[str, Field(max_length=500, min_length=5)]
    evidence_claim_ids: Annotated[list[Identifier], Field(max_length=20, min_length=1)]
    relationship_context: Annotated[str, Field(max_length=1000)] | None = None
    format: Literal["email", "linkedin_message", "short_note"]
    sender_profile_id: Identifier | None = None
    tone: Annotated[str, Field(max_length=100)] | None = None
    max_words: Annotated[int, Field(ge=30, le=400)] | None = None
    idempotency_key: Identifier


class SourcePolicySummary(WireModel):
    id: Annotated[str, Field(pattern=r"^[a-z][a-z0-9_]*$", max_length=100)]
    origin: Annotated[str, Field(max_length=260, pattern=r"^(?:https?://[a-z0-9.-]+)?$")]
    family: Literal["incubator", "company_site", "investor_site", "funding_publisher", "grant_programme",
                    "legal_registry", "research_ip", "developer", "search_result"]
    terms: Literal["allowed", "denied", "unresolved"]
    robots: Literal["allowed", "denied", "unresolved"]
    retention: Literal["listing_fields_only", "metadata_only", "body_allowed", "unresolved"]
    readiness: Literal["ready", "disabled", "retention_restricted", "missing_parser"]
    interval_seconds: Annotated[int, Field(ge=1, le=2147483647)]


class ClaimRequest(WireModel):
    op: Literal["claim"]
    schema_version: SchemaVersion
    worker_version: Annotated[str, Field(max_length=50)]
    capabilities: Annotated[list[Literal["http_text", "browser"]], AfterValidator(unique)] = None
    source_catalog: Annotated[list[SourcePolicySummary], Field(max_length=256)] = None


class Progress(WireModel):
    current_step_key: str | None = None
    pages_fetched: Annotated[int, Field(ge=0)] = None
    searches_used: Annotated[int, Field(ge=0)] = None
    message: Annotated[str, Field(max_length=200)] | None = None


class LeaseFields(WireModel):
    job_id: Identifier
    lease_id: Identifier
    fence: Annotated[int, Field(ge=1)]


class HeartbeatRequest(LeaseFields):
    op: Literal["heartbeat"]
    schema_version: SchemaVersion
    progress: Progress = None


class PlanRequest(LeaseFields):
    op: Literal["discovery_plan"]
    schema_version: SchemaVersion
    plan: DiscoveryPlan | None = None


class PlanResult(WireModel):
    kind: Literal["discovery_plan"]
    plan: DiscoveryPlan | None


class CheckpointRequest(LeaseFields):
    op: Literal["checkpoint"]
    schema_version: SchemaVersion
    step: JobStep


Resource = Literal["search_call", "model_call", "page_fetch", "input_tokens", "output_tokens", "total_tokens", "browser_seconds"]


class ResourceAmount(WireModel):
    resource: Resource
    units: Annotated[int, Field(ge=1, le=2147483647)]


class ReserveUsageRequest(LeaseFields):
    source_id: Annotated[str, Field(max_length=100, pattern=r"^[a-z][a-z0-9_]*$")] = None
    op: Literal["reserve_usage"]
    schema_version: SchemaVersion
    attempt_id: Identifier
    provider: Annotated[str, Field(min_length=1, max_length=50)]
    resources: Annotated[list[ResourceAmount], Field(min_length=1, max_length=6)]


class ReserveUsageResult(WireModel):
    kind: Literal["reserve_usage"]
    decision: Literal["granted", "run_limit", "already_attempted", "waiting_quota", "source_cooldown", "source_unavailable"]
    retry_at: Timestamp = None


class UsageReceipt(WireModel):
    source_not_before: Timestamp = None
    provider_request_id: Annotated[str, Field(min_length=1, max_length=128, pattern=r"^[a-zA-Z0-9_.:-]+$")] = None
    retry_after_seconds: Annotated[int, Field(ge=1, le=2147483647)] = None
    attempt_id: Identifier
    provider: Annotated[str, Field(max_length=50)]
    resource: Resource
    units: Annotated[int, Field(ge=0)]
    outcome: Literal["charged", "not_charged", "unknown"]


class CommitBatchRequest(LeaseFields):
    op: Literal["commit_batch"]
    schema_version: SchemaVersion
    idempotency_key: Identifier
    step_key: str
    snapshots: Annotated[list[SourceSnapshot], Field(max_length=20)]
    snapshot_refs: list[Identifier] = None
    candidate_claims: Annotated[list[Claim], Field(max_length=50)]
    qualification_assessments: Annotated[list[QualificationAssessment], Field(max_length=25)] = None
    usage_receipts: list[UsageReceipt]
    output_hash: Sha256


class CompleteRequest(LeaseFields):
    op: Literal["complete"]
    schema_version: SchemaVersion
    outcome: Literal["completed", "partial"]
    summary: Annotated[str, Field(max_length=1000)] | None = None
    missing_work: list[Annotated[str, Field(max_length=200)]] = None


class FailRequest(LeaseFields):
    op: Literal["fail"]
    schema_version: SchemaVersion
    error_code: Annotated[str, Field(max_length=50)]
    safe_message: Annotated[str, Field(max_length=500)]
    retryable: bool


ControlRequest = (
    ClaimRequest | ReserveUsageRequest | HeartbeatRequest | PlanRequest | CheckpointRequest | CommitBatchRequest | CompleteRequest | FailRequest
)


class Budgets(WireModel):
    run_searches_remaining: int
    run_pages_remaining: int
    run_seconds_remaining: int
    month_searches_remaining: int


class LeasedJob(WireModel):
    lease_id: Identifier
    fence: Annotated[int, Field(ge=1)]
    job: Job


class ClaimResult(WireModel):
    kind: Literal["claim"]
    job: None | LeasedJob
    poll_after_seconds: Annotated[int, Field(ge=1)] = None


class AckResult(WireModel):
    kind: Literal["heartbeat", "checkpoint", "complete", "fail"]


class AcceptedClaim(WireModel):
    claim_key: str
    claim_id: Identifier


class RejectedClaim(WireModel):
    claim_key: str
    code: Literal["quote_not_in_snapshot", "unknown_subject", "forbidden_status", "invalid_value"]
    message: str


class CommitResult(WireModel):
    kind: Literal["commit_batch"]
    commit_id: Identifier
    replayed: bool
    accepted_claims: list[AcceptedClaim]
    rejected_claims: list[RejectedClaim]
    snapshot_ids: list[Identifier]


class OkResponse(WireModel):
    ok: Literal[True]
    op: Literal["claim", "reserve_usage", "heartbeat", "discovery_plan", "checkpoint", "commit_batch", "complete", "fail"]
    request_id: str
    server_time: Timestamp
    lease_expires_at: Timestamp | None = None
    cancel_requested: bool
    budgets: Budgets | None = None
    result: ClaimResult | AckResult | CommitResult | ReserveUsageResult | PlanResult


class FieldError(WireModel):
    path: str
    message: str


class ErrorEnvelope(WireModel):
    code: Literal[
        "invalid_contract",
        "invalid_credential",
        "forbidden",
        "stale_lease",
        "idempotency_conflict",
        "payload_too_large",
        "quota_exceeded",
        "rate_limited",
        "unavailable",
        "cancelled",
        "not_found",
    ]
    safe_message: Annotated[str, Field(max_length=500)]
    retryable: bool
    retry_after_seconds: Annotated[int, Field(ge=0)] | None = None
    request_id: Annotated[str, Field(max_length=100, min_length=1)]
    field_errors: list[FieldError] = None


class ErrorResponse(WireModel):
    ok: Literal[False]
    request_id: str
    server_time: Timestamp
    cancel_requested: bool = None
    error: ErrorEnvelope


ControlResponse = OkResponse | ErrorResponse


CONTRACTS = {
    "research_request.schema.json": ResearchRequest,
    "job.schema.json": Job,
    "job.schema.json#/$defs/step": JobStep,
    "source_snapshot.schema.json": SourceSnapshot,
    "claim.schema.json": Claim,
    "qualification_assessment.schema.json": QualificationAssessment,
    "draft.schema.json": Draft,
    "worker_control.schema.json#/$defs/request": ControlRequest,
    "worker_control.schema.json#/$defs/response": ControlResponse,
}
ADAPTERS = {name: TypeAdapter(model) for name, model in CONTRACTS.items()}
