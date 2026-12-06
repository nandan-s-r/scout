"""Local observation ledger. Only policy-permitted successful bodies are retained."""

import hashlib
import json
import sqlite3
from contextlib import closing
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path
from uuid import uuid4

from ..collectors.registry import Source
from ..contracts import SourceSnapshot
from .http_fetch import Fetch, retry_delay
from .text import Extraction, extract


@dataclass(frozen=True)
class Observation:
    snapshot_id: str
    source_id: str
    canonical_url: str
    final_url: str
    retrieved_at: datetime
    fetch_status: str
    http_status: int | None
    content_type: str | None
    source_family: str
    parser_version: str
    content_hash: str | None
    byte_length: int | None
    extracted_chars: int
    body_state: str
    extraction_status: str
    body: bytes | None

    def as_snapshot(self, *, from_cache: bool) -> SourceSnapshot:
        fields = {key: getattr(self, key) for key in SourceSnapshot.model_fields if hasattr(self, key)}
        fields["retrieved_at"] = self.retrieved_at.isoformat()
        return SourceSnapshot.model_validate(fields | {"from_cache": from_cache})


def next_collection(db, source: Source) -> float:
    latest = 0
    if db is not None:
        (latest,) = db.execute(
            "SELECT max(next_attempt_at) FROM collection_attempts WHERE source_id=?", (source.id,)
        ).fetchone()
    interval = max(source.fetch_interval_seconds, 60 / source.requests_per_minute)
    configured = source.last_attempt.timestamp() + interval if source.last_attempt else 0
    return max(latest or 0, configured)


def refresh_timestamp(seconds: float) -> str | None:
    try:
        return datetime.fromtimestamp(seconds, UTC).isoformat()
    except (ValueError, OSError, OverflowError):
        # Retry-After can legally contain more seconds than a datetime can represent.
        return None


def source_refresh_time(path: Path, source: Source) -> float:
    if not path.exists():
        return next_collection(None, source)
    with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        has_attempts = db.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='collection_attempts'"
        ).fetchone()
        return next_collection(db if has_attempts else None, source)


class Cache:
    def __init__(self, path: Path):
        self.path = path
        with closing(self.connect()) as db, db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS bodies (hash TEXT PRIMARY KEY, body BLOB NOT NULL);
                CREATE TABLE IF NOT EXISTS observations (
                    snapshot_id TEXT PRIMARY KEY, source_id TEXT, canonical_url TEXT, final_url TEXT,
                    retrieved_at TEXT, fetch_status TEXT, http_status INTEGER, content_type TEXT,
                    source_family TEXT, parser_version TEXT, content_hash TEXT, byte_length INTEGER,
                    extracted_chars INTEGER, body_state TEXT, extraction_status TEXT);
                CREATE TABLE IF NOT EXISTS collection_attempts (
                    attempt_key TEXT PRIMARY KEY, source_id TEXT NOT NULL, job_id TEXT NOT NULL,
                    next_attempt_at REAL NOT NULL, snapshot_id TEXT, listing_fields TEXT, summary TEXT, missing TEXT);
                CREATE INDEX IF NOT EXISTS collection_interval ON collection_attempts(source_id, next_attempt_at);
                CREATE INDEX IF NOT EXISTS observations_url ON observations(source_id, canonical_url);
            """)

    def connect(self):
        return sqlite3.connect(self.path)

    def reserve_collection(
        self, key: str, source: Source, now: datetime, *, job_id: str, page_limit: int, allow_new: bool
    ) -> tuple[str, str | None]:
        """Reserve the one GET before going online, including across process restarts."""
        interval = max(source.fetch_interval_seconds, 60 / source.requests_per_minute)
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            existing = db.execute(
                "SELECT snapshot_id FROM collection_attempts WHERE attempt_key=?", (key,)
            ).fetchone()
            if existing:
                return ("recorded" if existing[0] else "interrupted", existing[0])
            (used,) = db.execute(
                "SELECT count(*) FROM collection_attempts WHERE job_id=?", (job_id,)
            ).fetchone()
            if not allow_new or used >= page_limit:
                return ("budget", None)
            if next_collection(db, source) > now.timestamp():
                return ("cooldown", None)
            db.execute(
                "INSERT INTO collection_attempts(attempt_key, source_id, job_id, next_attempt_at) VALUES (?,?,?,?)",
                (key, source.id, job_id, now.timestamp() + interval),
            )
            return ("reserved", None)

    def release_unused(self, key: str):
        """Drop the local hold when the server denied the provider call."""
        with closing(self.connect()) as db, db:
            db.execute("DELETE FROM collection_attempts WHERE attempt_key=? AND snapshot_id IS NULL", (key,))

    def record(
        self,
        source: Source,
        fetch: Fetch,
        extraction: Extraction | None = None,
        *,
        attempt_key: str | None = None,
        listing_fields=None,
        planned_phrases=None,
    ) -> str:
        response = fetch.response
        digest = hashlib.sha256(response.body).hexdigest() if response else None
        if response and fetch.status == "ok" and extraction is None:
            extraction = extract(response.body, response.status)
        status = extraction.status if extraction and fetch.status == "ok" else fetch.status
        extraction_status = "not_extracted"
        if status == "unavailable":
            status = fetch.status
            extraction_status = "no_usable_text"
        elif extraction and status == "ok":
            extraction_status = "extracted"
        retain = (
            response is not None
            and extraction_status == "extracted"
            and source.permits(fetch.final_url)
            and source.permitted_retention == "body_allowed"
        )
        snapshot_id = str(uuid4())
        with closing(self.connect()) as db, db:
            if retain:
                db.execute("INSERT OR IGNORE INTO bodies VALUES (?,?)", (digest, response.body))
            db.execute(
                "INSERT INTO observations VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                (
                    snapshot_id,
                    source.id,
                    fetch.canonical_url,
                    fetch.final_url,
                    fetch.retrieved_at.astimezone(UTC).isoformat(timespec="microseconds"),
                    status,
                    response.status if response else None,
                    (response.headers.get("content-type") or "")[:200] or None if response else None,
                    source.family,
                    source.parser_version,
                    digest,
                    len(response.body) if response else None,
                    len(extraction.text) if extraction else 0,
                    "available" if retain else "metadata_only",
                    extraction_status,
                ),
            )
            if attempt_key:
                retry_after = response.headers.get("retry-after", "") if response else ""
                delay = max(
                    source.fetch_interval_seconds,
                    60 / source.requests_per_minute,
                    retry_delay(retry_after, fetch.retrieved_at),
                )
                fields = (
                    json.dumps(
                        {
                            "rows": listing_fields,
                            **({"published_at": source.published_at.isoformat()} if source.published_at else {}),
                            "match_version": 4 if planned_phrases is None else 5,
                            "planned_phrases": planned_phrases,
                            "assessed_at": datetime.now(UTC).isoformat(),
                        }
                    )
                    if listing_fields is not None
                    else None
                )
                db.execute(
                    "UPDATE collection_attempts SET snapshot_id=?, listing_fields=?, next_attempt_at=max(next_attempt_at, ?) "
                    "WHERE attempt_key=?",
                    (snapshot_id, fields, fetch.retrieved_at.timestamp() + delay, attempt_key),
                )
        return snapshot_id

    def source_not_before(self, key):
        with closing(self.connect()) as db:
            row = db.execute("SELECT next_attempt_at FROM collection_attempts WHERE attempt_key=?", (key,)).fetchone()
        if not row:
            return None
        # Saturate an HTTP Retry-After that exceeds the wire timestamp's year range.
        return refresh_timestamp(row[0]) or "9999-12-31T23:59:59Z"

    def collection_data(self, key: str):
        with closing(self.connect()) as db:
            (fields,) = db.execute(
                "SELECT listing_fields FROM collection_attempts WHERE attempt_key=?", (key,)
            ).fetchone()
        return json.loads(fields) if fields else []

    def collection_publication(self, key: str) -> str | None:
        data = self.collection_data(key)
        return data.get("published_at") if isinstance(data, dict) else None

    def listing_fields(self, key: str):
        data = self.collection_data(key)
        # Early observations stored a bare row list. Preserve their original commit on replay.
        if isinstance(data, list):
            return data, None, 1, None
        return data["rows"], data["assessed_at"], data.get("match_version", 1), data.get("planned_phrases")

    def save_outcome(self, key, missing, summary):
        with closing(self.connect()) as db, db:
            db.execute(
                "UPDATE collection_attempts SET missing=?, summary=? WHERE attempt_key=?",
                (missing, summary, key),
            )

    def outcome(self, key):
        with closing(self.connect()) as db:
            return db.execute(
                "SELECT missing, summary FROM collection_attempts WHERE attempt_key=? AND missing IS NOT NULL",
                (key,),
            ).fetchone()

    def latest(self, source_id: str, url: str) -> Observation | None:
        with closing(self.connect()) as db:
            row = db.execute(
                """
                SELECT snapshot_id FROM observations o
                WHERE o.source_id = ? AND o.canonical_url = ?
                ORDER BY o.retrieved_at DESC, o.rowid DESC LIMIT 1
            """,
                (source_id, url),
            ).fetchone()
        return self.get(row[0]) if row else None

    def get(self, snapshot_id: str) -> Observation | None:
        with closing(self.connect()) as db:
            row = db.execute(
                """
                SELECT o.*, b.body FROM observations o LEFT JOIN bodies b
                    ON o.body_state = 'available' AND o.content_hash = b.hash
                WHERE o.snapshot_id = ?
            """,
                (snapshot_id,),
            ).fetchone()
        if row:
            return Observation(*row[:4], datetime.fromisoformat(row[4]), *row[5:])
        return None

    def expire(self, snapshot_id: str):
        with closing(self.connect()) as db, db:
            db.execute(
                "UPDATE observations SET body_state='expired' WHERE snapshot_id=? AND body_state='available'",
                (snapshot_id,),
            )
            db.execute("""DELETE FROM bodies WHERE NOT EXISTS (
                SELECT 1 FROM observations WHERE content_hash=bodies.hash AND body_state='available')""")
