# @scout/contracts v1.0

Shared contracts between the Supabase backend/web (Claude) and the Python worker (Codex). Owned by Claude;
change requests go in `docs/CONTRACT_REQUESTS.md`.

| Schema | Used by |
|---|---|
| `research_request` | web -> `research-submit` |
| `job` (+ `$defs/step`) | job payload handed to the worker on claim; resume boundary |
| `worker_control` (`$defs/request`, `$defs/response`) | worker <-> `worker-control` |
| `source_snapshot`, `claim`, `qualification_assessment` | inside `commit_batch` |
| `draft` | web -> `draft-request` (no send action exists) |

Fixtures: `fixtures/valid/*` must validate, `fixtures/invalid/*` must be rejected. Each file is
`{schema, description, data}` where `schema` is `<file>#/$defs/<name>` or a file name. Regenerate with
`python3 scripts/gen_fixtures.py`; test with `npm test`. The Python Pydantic mirrors must pass the same fixtures.

Key rules encoded: worker auth is a bearer worker token (never service-role); `fence` on every lease op;
same idempotency_key + same output_hash -> 200 `replayed: true`, different hash -> 409 `idempotency_conflict`;
money is decimal strings; workers cannot set `analyst_confirmed`; max 50 claims / batch; `deep_diligence` not
submittable in R1.

## Pre-call usage reservations

A leased worker sends `reserve_usage` with the current job, lease and fence, one UUID per external attempt, a provider name, and a nonempty `resources` array. Each entry contains a resource and the maximum positive integer units the call could consume. Reserve every measured resource for the call together. Only `decision: granted` on an active, uncancelled lease permits a call. A transport retry uses the same attempt UUID and amounts. A fresh provider call requires a new attempt UUID.

`run_limit` means the job or company cycle exhausted its allowance. `waiting_quota` releases the lease until a free budget window can serve the job. `already_attempted` suppresses a second call after a completed, expired or re-leased attempt. The built-in HTTP fetcher uses job and cycle page allowances even without a provider window. All other providers need configured windows for every requested resource.

Submit one `usage_receipts` entry per resource in `commit_batch`, using the reserved attempt UUID and provider. A charged receipt records actual units, including pages fetched for INR 0. Uncharged receipts release provider allowance. Missing or uncertain receipts conservatively consume the full reservation on expiry. A later definitive receipt can reconcile unknown usage. Run and cycle search/page attempts remain consumed across retries and promotions.
