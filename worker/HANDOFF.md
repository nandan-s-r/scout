# Scout worker handoff

Worker items 1–8 are implemented under `worker/`, with two source definitions in `config/sources/`. The package supports Python 3.12+ and was tested with CPython 3.12.3 in `worker/.venv`.

## Verification

From the repository root, install with `cd worker && uv sync --locked --python 3.12`. Installation needs a populated uv cache or package-index access. The exact full-suite command used in this checkout was:

```sh
cd /home/nikhil/Projects/scout/worker
UV_CACHE_DIR=/tmp/scout-uv-cache uv run --offline --locked pytest -q
```

**143 passed, 1 warning**. The warning comes from urllib3 importing optional SOCKS support without PySocks. Tests disable Python sockets and the native curl transport. They exercise the FSID parser only on hand-authored local HTML. All 31 shared valid/invalid fixtures at contract revision `5568491` passed. Ruff checks passed and the installed CLI help entry point ran successfully.

## Implementation

- Qualification records evidence IDs, reasons and timezone-aware assessment times. Age uses the legal entity's calendar anniversary, including 29 February. Geography handles foreign parents. Current stage requires an assessment effective at the research cutoff. Current fundraising evidence uses a caller-supplied recency window. The weekly eligibility predicate takes the control plane's human-review state. INR arithmetic preserves the original decimal string, scale, currency and instrument.
- The source registry loads exact path and domain allowlists, access and retention decisions, limits and source health fields. Unresolved policies disable a source. Both FSID IISc and SIIC IIT Kanpur are disabled. The FSID adapter returns discovery names, descriptions and website links from the saved synthetic listing.
- The gateway vets all DNS answers and pins the connection to one approved IP while preserving the original TLS hostname. Redirects are manually revalidated, with a three-hop limit. DNS, retries and transport share a 20-second budget. The streaming body cap is 3 MiB. Retryable network failures, 429 and 5xx use bounded backoff and jitter. Trafilatura extraction caps text at 120,000 characters and reports wall, error and unavailable states.
- The local SQLite cache records observations transactionally. Identical permitted bytes share a body. Reads by observation ID or latest source/URL preserve the retrieval timestamp. Expiry preserves hash and metadata. An HTTP 200 with empty extraction maps to the v1.0.1 snapshot fields `fetch_status=ok` and `extraction_status=no_usable_text`.
- The typed control client supports all six operations. Fake-server tests cover a lost commit response, identical replay, conflicting hash, stale lease, cancellation, resume, payload limits, authentication failure and empty queue. The short single-job runner heartbeats, checkpoints source planning, commits an empty evidence batch, checkpoints completion and reports a partial job with missing work. A matching completed planning step skips the batch on resume.

## Integration and blockers

From the repository root, run `worker/.venv/bin/scout-worker --sources config/sources` with `SCOUT_CONTROL_URL` set to the complete worker-control endpoint and `SCOUT_WORKER_TOKEN` set to a scoped worker token. This claims one real job. Local Supabase integration belongs to the backend owner and has not been exercised by this worker suite.

The FSID fixture tests the parser contract only. Live markup, robots, terms, rate and retention approval remain outstanding. The runner currently performs source planning only. A live collection scheduler must enforce the source intervals, page/rate budgets, and periodic heartbeat for longer work before running adapters.

The shared checkout mounts `.git` read-only. Staging failed when Git tried to create `.git/index.lock`. The worker-only commit is supplied via a Git bundle created in a temporary local clone.

## Upstream attribution

The Scout implementation and FSID test HTML were written for this task. No external application source or website content was copied. The Python mirror follows Scout's own contracts. Runtime packages are installed as dependencies, with versions and hashes in `uv.lock`. Direct dependencies and licences from the installed distributions:

| Package | Version | Licence |
| --- | --- | --- |
| Trafilatura | 2.4.0 | Apache-2.0 |
| lxml | 6.2.0 | BSD-3-Clause |
| PycURL | 7.49.0 | LGPL-2.1-only OR MIT |
| dnspython | 2.9.2 | ISC |
| Pydantic | 2.14.4 | MIT |
| HTTPX | 0.29.0 | BSD-3-Clause |
| PyYAML | 6.0.4 | MIT |

## Discovery update, 30 November 2026

The discovery worker reads the official National Startup Awards 5.0 annexure published by the Press Information Bureau on 16 January 2026. The source registry records its attribution and reuse terms. Only award-table fields are retained locally. The database receives the release URL, observation time, content hash, bounded excerpt, and supported claims. The FSID directory parser also handles its current listing layout. Its shipped policy and the SIIC direct-site policy still disable those adapters.

The worker reserves one GET in its SQLite ledger, enforces the configured refresh interval across jobs, and reuses the observation if a lease changes before the commit is checkpointed. Run the same worker with the same private cache across restarts. The default cache is `~/.scout/observations.sqlite3`; `--cache` selects another location. A discovery can return partial with candidates, no topical matches, an unavailable source, or a cooldown. Award category and reported state describe the award record. Current stage, legal age, and current operating base need separate evidence.

The default database integration test uses authored HTML. `DOCKER_CONTEXT=default tests/integration/e2e.sh --live-pib` additionally exercises the network gateway against the approved release and respects the once-per-day interval. The 30 November live run returned ECOSTP Technologies for “circular economy” and persisted server-grounded award evidence. The database is disposable. This one source has limited coverage and the run does not measure weekly sourcing yield.

Each matched company now receives a separate quick-screen record with its six mandate dimensions, the request's cutoff, the mandate version, and a stable assessment time for replay. The screen identifies the evidence an analyst needs to resolve identity and topic fit. The PIB award's publication time remains distinct from the worker's retrieval time. A request with an earlier cutoff skips the award release.

### Discovery vocabulary

Edit `config/subthemes.yaml` alongside the `sources/` directory passed to `scout-worker`.
Each entry defines a canonical topic, whole-phrase aliases, an ordered preference for source IDs
and families, and optional evidence questions. Separate phrases can cover plural or spelling
variants. An arbitrary topic with no entry still runs as a literal phrase. Source preferences
reorder the registry within the existing access controls and run budget.

The worker pins the plan before collection and checks each target against its current source
configuration before use. An edited vocabulary applies to subsequent jobs. Existing observations
keep their original matcher and evidence. Keywords used for internal screening never populate
the external search request; only explicitly supplied public search keywords are sent to Tavily.
