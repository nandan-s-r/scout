# Upstream code record

No external application source has been copied into Scout as of 2026-11-28 (VentureScout, OpenPitch, Fireround,
Arthaive, Capbase: referenced by the plan, not yet copied). Runtime dependencies only:

| Where | Package | Version | Licence |
|---|---|---|---|
| packages/contracts, tests/integration | ajv / ajv-formats | 8.17.1 / 3.0.1 | MIT |
| tests/integration | pg | 8.16.3 | MIT |
| supabase/functions | @supabase/supabase-js (npm:) | 2.86.0 | MIT |
| worker | see worker/HANDOFF.md (Trafilatura Apache-2.0, lxml BSD-3, PycURL LGPL-2.1/MIT, dnspython ISC, Pydantic MIT, HTTPX BSD-3, PyYAML MIT) | uv.lock | |

## Analyst web client

The interface is implemented in Scout. Its directly installed packages are pinned in `apps/web/package-lock.json`.

| Dependency | Version | Licence |
| --- | --- | --- |
| React and React DOM | 19.3.1 | MIT |
| Supabase JavaScript client | 2.119.2 | MIT |
| Lucide React | 1.84.0 | ISC |
| DM Sans and IBM Plex Mono, distributed by Fontsource | 5.3.0 | OFL-1.1 |
| Vite | 7.3.8 | MIT |
| TypeScript | 5.9.3 | Apache-2.0 |
| Playwright Test | 1.65.1 | Apache-2.0 |

The enabled government source definitions record their publication URLs, attribution, access policy and retained fields in `config/sources/`. The HTML used in the integration suite is authored test data.
