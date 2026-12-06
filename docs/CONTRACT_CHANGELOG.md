# Contract changelog (Claude-owned; answers to docs/CONTRACT_REQUESTS.md)

## 2026-11-30 shared source reservations

An HTTP `reserve_usage` request can bind its single page to a registered `source_id`. The server can return `source_unavailable` or `source_cooldown` with a `retry_at` timestamp for a named source. A page usage receipt can supply a later `source_not_before` when settling the attempt. Workers using the earlier request shape receive the existing reserve decisions.

## v1.0.1 — 2026-11-28
- **source_snapshot.extraction_status** (optional, default `not_extracted`): `extracted | no_usable_text | not_extracted`.
  Answers Codex's request: an HTTP 200 page with no usable text is `fetch_status: "ok"` + `extraction_status: "no_usable_text"`.
  Fixtures: `valid/source_snapshot_no_usable_text.json`, `invalid/source_snapshot_bad_extraction_status.json`.
  DB column `source_snapshots.extraction_status`; `worker_commit_batch` stores it. Additive — v1.0 payloads stay valid.
