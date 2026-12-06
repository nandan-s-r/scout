import re
from datetime import datetime
from ipaddress import ip_address
from pathlib import Path
from typing import Literal
from urllib.parse import urlsplit

import yaml
from pydantic import (
    AwareDatetime,
    BaseModel,
    ConfigDict,
    Field,
    ValidationInfo,
    field_validator,
    model_validator,
)


class Source(BaseModel):
    model_config = ConfigDict(extra="forbid", frozen=True)
    id: str = Field(pattern=r"^[a-z][a-z0-9_]*$")
    url: str
    domains: tuple[str, ...] = Field(min_length=1)
    allowed_paths: tuple[str, ...] = Field(min_length=1)
    access_method: Literal["http_text"]
    public_model_processing_allowed: bool = Field(False, exclude_if=lambda approved: not approved)
    listing_format: Literal["rss_atom", "company_directory_feed"] | None = None
    published_at: AwareDatetime | None = None
    parser_version: str
    family: str
    terms_notes: str = Field(min_length=1)
    terms_decision: Literal["allowed", "denied", "unresolved"]
    robots_decision: Literal["allowed", "denied", "unresolved"]
    permitted_retention: Literal["metadata_only", "body_allowed", "listing_fields_only", "unresolved"]
    fetch_interval_seconds: int = Field(gt=0)
    requests_per_minute: int = Field(gt=0)
    max_pages: int = Field(gt=0)
    last_attempt: datetime | None
    last_success: datetime | None
    error_state: str | None
    enabled: bool

    @field_validator("enabled")
    @classmethod
    def apply_policy(cls, enabled: bool, info: ValidationInfo):
        return (
            enabled
            and info.data.get("terms_decision") == info.data.get("robots_decision") == "allowed"
            and info.data.get("permitted_retention")
            in {"body_allowed", "metadata_only", "listing_fields_only"}
        )

    @model_validator(mode="after")
    def check_entry(self):
        if not self.matches(self.url):
            raise ValueError("Entry URL must match the domain and exact path allowlists")
        return self

    @property
    def policy_resolved(self):
        return (
            self.terms_decision == self.robots_decision == "allowed"
            and self.permitted_retention != "unresolved"
        )

    def matches(self, url: str) -> bool:
        # Exact paths only. Reject ambiguous syntax before parsers can normalise it.
        if not url.isascii() or re.search(r"[\x00-\x20\x7f\\]", url):
            return False
        try:
            parts = urlsplit(url)
            host = parts.hostname
            if not host or host not in self.domains or parts.scheme not in {"http", "https"}:
                return False
            try:
                if str(ip_address(host)) != host or "%" in host:
                    return False
            except ValueError:
                # libcurl also accepts legacy numeric IPv4 spellings. Only pass DNS names.
                if not re.fullmatch(r"(?:[a-z0-9-]+\.)+[a-z][a-z0-9-]*", host):
                    return False
                if re.fullmatch(r"0x[0-9a-f]+", host.rsplit(".", 1)[-1]):
                    return False
            if parts.username is not None or parts.password is not None or parts.fragment:
                return False
            if parts.port not in {None, 443 if parts.scheme == "https" else 80}:
                return False
            if parts.query != urlsplit(self.url).query:
                return False
            path = parts.path or "/"
            return (
                path in self.allowed_paths
                and "%" not in path
                and "//" not in path
                and not ({".", ".."} & set(path.split("/")))
            )
        except ValueError:
            return False

    def permits(self, url: str) -> bool:
        return self.enabled and self.policy_resolved and self.matches(url)


def load_sources(directory: Path) -> dict[str, Source]:
    sources = {}
    for path in sorted(directory.glob("*.yaml")):
        source = Source.model_validate(yaml.safe_load(path.read_text(encoding="utf-8")))
        if source.id in sources:
            raise ValueError(f"Duplicate source ID {source.id}")
        sources[source.id] = source
    return sources
