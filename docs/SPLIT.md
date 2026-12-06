# Scout build — work split between Claude and Codex (AGREED 2026-11-28 after Codex review — see docs/.codex-reply.md)

Source of truth: `docs/scout-plan.txt` (text of `docs/Scout_247VC_Complete_Build_Plan.pdf`, v1.1, 27 Nov 2026).
Repo layout follows plan section 15.

## Principle
Split on a hard file boundary so we never edit the same files. The only shared surface is
`packages/contracts/` (JSON Schema + fixtures). Claude owns it; Codex reads it and mirrors it in Pydantic.
If Codex needs a contract change, it writes the request into `docs/CONTRACT_REQUESTS.md` instead of editing schemas.

## Claude owns
- `packages/contracts/` — JSON Schemas v1.0: research_request, job, job_step, worker_control (claim/heartbeat/
  checkpoint/commit_batch/complete/fail + response + error envelope), source_snapshot, claim (+claim_support),
  qualification_assessment, draft. Shared fixtures under `packages/contracts/fixtures/`.
- `supabase/migrations/` — schema (sec 11), RLS (sec 14), queue RPCs: atomic claim w/ SKIP LOCKED, leases,
  fencing, idempotent commit_batch, usage reservation, cancellation (sec 12).
- `supabase/functions/` — research-submit, research-cancel, analyst-mutate, draft-request, worker-control,
  membership-admin, `_shared/`.
- `apps/web/` — React/Vite/TS UI (later milestone).
- `tests/security/` (RLS/anon/nonmember), top-level README, UPSTREAM.md, docs/build-status.txt.

## Codex owns — `worker/` (Python 3.12 package `scout_worker`) + `tests/` under `worker/tests/`
1. `retrieval/http_fetch.py` — fetch gateway per sec 13/14: http/https only, reject private/loopback/link-local/
   metadata IPs after DNS resolution and on every redirect, max 3 redirects, 20 s timeout, 3 MiB cap, TLS verify on,
   Retry-After + jittered backoff on 429/5xx, no retry on auth/blocked/schema errors.
2. `retrieval/text.py` — Trafilatura extraction, 120,000 char cap; detect CAPTCHA/login/consent/challenge/error
   pages and return an explicit blocked/unavailable state (never guess content).
3. `retrieval/cache.py` — content-hash body dedup; a cache hit keeps the ORIGINAL retrieval timestamp.
4. `qualification/dates.py` + `rules.py` — 4-state (pass/fail/unknown/review) rules: legal incorporation age
   ≤10 calendar years (equality allowed, leap-day → last valid Feb day, year-only → review), India base
   (no inference from names/"Indian founder" snippets), stage (historic round label ≠ current stage). Evidence IDs
   + timestamp on every result.
5. `qualification/money.py` — deterministic INR crore/lakh normalisation using Decimal (never float); no FX.
6. `collectors/registry.py` + `config/sources/*.yaml` loader — source definition fields from sec 8; a source with
   unresolved access policy is disabled.
7. `collectors/incubator.py` — FSID IISc incubatee parser, tested against SAVED fixture HTML only. No live
   scraping until robots/terms are reviewed (adapter stays disabled in config).
8. `control_client.py` — typed client for the worker-control endpoint, built against
   `packages/contracts` (Pydantic mirrors in `scout_worker/contracts.py`), with a fake server for tests.

All with pytest, `pyproject.toml`, no network in tests, no secrets, no paid services.

## Order
- Codex starts now on items 1–7 (no contract dependency).
- Claude writes `packages/contracts` first; Codex does item 8 after contracts land.
- Integration: Claude runs worker against local Supabase once queue RPCs exist.

## Rules for both
- Never edit the other side's files. Commit to separate branches? → No: same repo, disjoint paths, small commits.
- Record any reused upstream code in UPSTREAM.md (repo, commit, licence, paths).
- docs/build-status.txt: each agent appends what it finished, commands/tests run, and blockers.

## Agreed amendments (from Codex review)
- Codex also owns top-level `config/sources/` and `docs/CONTRACT_REQUESTS.md`.
- Claude is the sole editor of `UPSTREAM.md` and `docs/build-status.txt`; Codex reports attribution, test results and
  blockers in `worker/HANDOFF.md`, and Claude copies them across.
- Extra acceptance criteria for retrieval/cache: two real fetches of identical bytes = two observation rows backed by
  ONE stored body; a cache read preserves the original retrieval timestamp.
- Codex adds minimal `cli.py` + `runner.py` so a job can run end to end: claim -> checkpoint -> commit_batch -> complete.
- Claude's contract fixtures will include: empty queue, expired lease (409 stale_lease), acknowledged cancellation,
  and a commit_batch whose response was lost.
- Idempotency rule (answer to Codex Q3): retrying commit_batch with the SAME idempotency_key and SAME output_hash
  returns 200 with the original commit result and `"replayed": true`. Same key with a DIFFERENT output_hash returns
  409 `idempotency_conflict` and commits nothing.
