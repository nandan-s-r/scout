# Scout

Scout is 247VC’s private research workspace for India-first, early-stage deep-tech scouting. An analyst submits a topic, an outbound Python worker collects from approved sources, and each candidate links back to its source, observation time and supporting quotes. Analysts can review claims and mandate dimensions, compare companies, maintain shortlists and prepare outreach for manual review.

Live workspace: [Scout](https://scout-demo-umber.vercel.app/). Public source: [nandan-s-r/scout](https://github.com/nandan-s-r/scout).

Team members sign in with their work email. New members need an administrator's invitation: open the setup link, set a password, and join the workspace. Personal provider keys can be added in **API keys**. Public source access does not grant access to research data or workspace accounts.

## Run Scout locally

Use Node 22, Python 3.12, uv, Docker and the Supabase CLI. Run these commands from the repository root. If the Docker CLI points at a different daemon from Supabase, set `DOCKER_CONTEXT` to the local context containing your Linux containers.

```sh
(cd apps/web && npm ci)
(cd worker && uv sync --locked --python 3.12)
scripts/dev-stack.sh
python3 scripts/local.py init
python3 scripts/local.py web
```

Open the URL printed by Vite. For a production asset preview on local port 54430, use `python3 scripts/local.py preview` in place of `web`. Sign in with the generated local email and password in `.scout-local/login.json`. Initialization creates one development workspace, an admin, a current mandate and a scoped worker. The file also contains the local worker credential. Keep it on this machine. The static web client receives only the Supabase URL and publishable key.

In a second terminal, start the worker.

```sh
python3 scripts/local.py worker
```

Select **Scouting desk**, enter a topic such as `telecom`, and submit it. Open **Research queue** to follow the discovery and its company research jobs. In **Companies**, open a profile to inspect its assessments, claims and sources. A published cohort selection can establish participation while current stage and incorporation age remain unknown.

Choose **Stored search** to look up a company name or a cited technology, product or sector. Open the matched field to see its value and source. Stored searches use existing workspace evidence and consume no collection budget.

For a narrower request, enter a sector and an optional free-text subtheme. The job’s **Research plan** shows the matching phrases, source priorities, evidence questions and page/search allowance. Edit `config/subthemes.yaml` to add local vocabulary for future jobs. New terms can bring a candidate into review. Qualification still requires evidence for the requested topic. Only explicitly entered public search keywords go to the optional search provider.

The default source ledger lives in `~/.scout/observations.sqlite3`. Keep it across restarts to preserve source refresh intervals. If the current run encounters a cooldown, its queue entry records the gap. For a walkthrough with authored Example Optics data, run `python3 tests/integration/local_stack.py .scout-local/demo` and sign in with the separate credentials in `.scout-local/demo/login.json`. The **Demo · Contains authored fixture data** banner follows this workspace throughout the client. Use the independently collected source workspace for live acceptance.

## Patent and scientific literature evaluation

Open **Companies → a company → Technical proof**. **Capture an inPASS patent record** opens the official IP India search. Complete its CAPTCHA yourself, then save the application number, applicants, status, observation date and verbatim excerpt. These are analyst-entered observations; publication, grant, applicant identity and actual ownership remain distinct.

**PaperQA literature evaluation** accepts up to six public HTTPS paper/PDF links and/or the company's captured patent excerpts. The Python worker uses Future House [PaperQA](https://github.com/Future-House/paper-qa), pinned to `2026.8.12`, with Gemini and local sparse retrieval. Answers retain original passages, page labels, source URLs, timestamps and content hashes. You can save an explicitly unreviewed analysis to private company notes. Reviews never automatically change verified claims, technical assessments, or investment decisions.

Install the optional dependency with `cd worker && uv sync --locked --extra literature`. On Windows, open **Configure PaperQA.cmd** and enter the Gemini key in its masked local prompt. Setup checks model metadata access, saves the key using Windows DPAPI, and restarts only this Scout worker. The default model is `gemini/gemini-3.8-flash`; override `-GeminiModel` on `scripts/worker-windows.ps1 -Action ConfigureLiterature` if necessary. Model generation access and quota are established by the first successful evaluation, not by metadata access alone. No API key is included in the web app.

For another host, set `SCOUT_LITERATURE_ENABLED=1`, `GEMINI_API_KEY`, `SCOUT_PAPERQA_MODEL=gemini/gemini-3.8-flash`, a private `PQA_HOME` and a tokenizer cache, then start the existing worker. Deploy the additive literature migration and `literature-review` Edge Function alongside the existing backend. The function checks either the authenticated workspace membership or the existing scoped worker token; anonymous access and browser writes to its tables are denied.

Limits: three pending and ten submitted reviews per workspace per UTC day; six sources, five retrieved passages, 3 MiB per fetched document, and the first 12 PDF pages / 24,000 characters per document. Partial coverage is reported. Scanned PDFs require OCR. Retrieval follows only public HTTPS redirects on the submitted host. Model work runs in a process with a ten-minute deadline, without worker or search-provider credentials. A lost result delivery is replayed from the local outbox without repeating model work; expired-lease results remain as `.unreconciled` files in the private cache for operator recovery. Queued reviews can be cancelled; running provider calls are not advertised as cancellable.

Gemini uses the configured project's quota and billing. The worker does not silently switch models, use paid web search, or automate inPASS CAPTCHA solving. **Operations → Patent and literature integrations** shows setup/readiness. Until a Gemini key is supplied, review submission stays disabled; patent capture and existing Scout research continue to work.

## Company workbench

Open a company and select **Workbench**. Under **Memos**, write a private investment memo, select a sourced claim and insert its citation into a section. Each save creates a revision. Open an earlier revision to read or download it with the evidence currently available to you.

Under **Scenarios**, enter a priced equity round, any follow-on rounds and an assumed exit value in one currency. The calculator returns gross ownership and proceeds, MOIC and a dated IRR when the cash flows support it. You can calculate without saving or keep a private, versioned set of assumptions. [Model definitions and numerical conventions](docs/investment-scenarios.md)

## Verify the installation

```sh
(cd packages/contracts && npm ci && npm test)
(cd worker && uv run --locked pytest -q)
(cd apps/web && npm run build)
tests/security/run.sh
(cd tests/integration && npm ci)
tests/integration/e2e.sh
python3 tests/integration/access.py
python3 tests/integration/local_stack.py
```

The shell suites create disposable Postgres containers. The last two commands exercise the running local Auth, Edge and REST services with synthetic accounts. Run `python3 tests/integration/browser_stack.py` to seed an isolated workspace, build production assets and exercise them in Chromium. Install Chromium first using `npx playwright install chromium` from `apps/web`, or set `SCOUT_CHROMIUM_PATH` to your installed browser. See [the web README](apps/web/README.md) for additional browser options.

## Deployment and evidence

The hosted design uses an invite-only Supabase project, static Vercel assets and a worker with a revocable token. Run `python -m scout_worker doctor` inside the worker environment before scheduling a laptop. From the repository root, `worker/.venv/bin/scout-worker check-source pib_nirman_cohort_2022` reports the chosen source’s policy and refresh readiness without collecting data.

- [Operator guide](docs/operations.md) covers setup, provisioning, the Windows worker and backup recovery.
- [Live source benchmark](docs/live-source-benchmark.md) records the measured C-DOT cohort run and its coverage.
- [Build status](docs/build-status.txt) tracks verified functionality and pilot requirements.
- [Build plan](docs/scout-plan.txt), [contracts](packages/contracts/README.md), [migrations](supabase/migrations) and [upstream licences](UPSTREAM.md) document the implementation.

### First run on the spare Windows laptop

Open PowerShell in the repository root under the Windows account that will run Scout. Check the Windows version, available memory (KiB), free disk space (bytes) and power/network availability on that machine. The pilot targets 64-bit CPython 3.12. With uv installed, these commands install the locked worker dependencies and display the actual interpreter width.

```powershell
Get-CimInstance Win32_OperatingSystem | Select-Object Caption, Version, OSArchitecture, FreePhysicalMemory
Get-PSDrive -PSProvider FileSystem | Select-Object Name, Free
uv sync --project worker --locked --no-dev --python 3.12
.\worker\.venv\Scripts\python.exe -c "import struct; print(struct.calcsize('P') * 8, 'bit Python')"
```

Use the complete worker-control URL and the scoped token issued for this worker. The masked prompt keeps the token out of PowerShell command history. The worker reads it from this session's environment.

```powershell
$env:SCOUT_CONTROL_URL = Read-Host 'Worker-control HTTPS URL'
$scoutCredential = [pscredential]::new('scout-worker', (Read-Host 'Worker token' -AsSecureString))
$env:SCOUT_WORKER_TOKEN = $scoutCredential.GetNetworkCredential().Password
Remove-Variable scoutCredential
.\worker\.venv\Scripts\scout-worker.exe doctor
```

After the local checks pass, queue one discovery in the analyst workspace and run the command below. Inspect the job status, source evidence and any missing work in the workspace. An empty queue verifies connectivity only. Keep the same Windows account and cache directory across restarts so the worker can replay saved observations.

```powershell
.\worker\.venv\Scripts\scout-worker.exe run --once
```

For an attended polling session, run the same command without `--once`. Press Ctrl+C to stop and close the PowerShell session to discard its credential environment.

### Weekly pilot review

In **Operations → Weekly operations report**, analysts and admins can download the activity, screening, evidence coverage, provider usage, current queue and worker counts for an India week. The operator guide defines each CSV metric.

For the per-company review, run `psql -v workspace_id=WORKSPACE_UUID -v week_of=YYYY-MM-DD -f scripts/weekly-review.sql` in an authorized database session. The report shows distinct companies with an assessment or analyst review during the Monday-to-Sunday week in India. Each row includes the company name, assessment and six analyst decisions as of week end. Linked company records count once. The report also shows how many of those assessments currently meet the reviewed qualification criteria.
# Personal scraping credits

On **Scouting desk → My scraping credits**, each analyst can connect a personal Firecrawl or Tavily API key and scrape one public HTTPS page per request through that provider's hosted MCP server. The same panel is available under **Company → Technical proof**, where a capture excerpt can be saved to private company notes. This is an explicit personal scraping tool; existing discovery jobs continue to use the configured workspace search provider.

Connections are scoped to the signed-in user and workspace. Keys are encrypted in Supabase Vault, never returned to the browser, and removed on disconnect. Capture history is private to its owner, including from other workspace admins through Scout. Trusted database operators retain infrastructure access. Keys are not automatically imported from an agent's MCP configuration or from the firm's worker credential.

Each connection has a daily request limit (1–100, reset at 00:00 UTC). This counts attempts and is not a provider credit balance or monetary ceiling. Provider charges and any provider-side retries follow the account's own plan; configure spending limits there. Scout submits only one single-page tool call, does not retry that call automatically, and never switches to firm credentials. Replaying the same request retrieves its state without another tool call; explicitly starting a new billable request permits a fresh scrape. An interrupted request may have consumed credits even if no capture was saved.

Public page URLs are sent only to the selected provider. Captured text is bounded to 16,000 characters, displayed as inert text, and remains unreviewed. Private uploads, logged-in pages, arbitrary MCP endpoints, browser automation actions, and inPASS CAPTCHA bypass are not supported. API keys are validated by the provider when a scrape runs; saving a key alone does not prove it is valid.

Implementation: `personal-scraping` Edge Function authenticates the user with Supabase `getUser`, then calls the service-only `personal_scraping_control` RPC. Deploy the `personal_scraping_credits` migration and the function together. No Python worker changes or additional model key are required.


### Personal API keys

Open **API keys** in the Manage section of the sidebar (`#/keys`). Each analyst can save, replace or disconnect their own Google Gemini, Groq, Firecrawl and Tavily keys through masked fields. Keys are encrypted in Supabase Vault and never returned by the browser-facing status API. Saving checks format, not provider permissions or balance; the first explicit request checks actual access.

- Gemini: company → Technical proof → PaperQA. The worker reports installed PaperQA capability independently of whether a shared Gemini key exists. Personal review keys travel only in the authenticated worker response and isolated evaluator environment, never in review JSON, cache receipts or browser responses.
- Groq: researched-profile jobs extract candidate quotes only from sources already approved for public model processing. Personal requests use `openai/gpt-oss-20b`; quoted passages still require review.
- Tavily: the submitting request author's key is used for Basic discovery search and personal MCP extraction. Search needs explicit public keywords. It never uses a shared job owner's key.
- Firecrawl: explicit single-page personal MCP scraping on the desk or company Technical proof tab.

The Windows launcher enables `SCOUT_PERSONAL_KEYS_ENABLED=1`. Other worker installations must enable this flag to resolve personal Tavily/Groq credentials. The `provider-credentials` endpoint authenticates a scoped worker and checks workspace, active lease, fence, cancellation and the request author's membership before returning a key. Browser roles have no execute permission on this RPC and no read access to credentials or the usage ledger. Missing connections retain existing workspace-provider behavior; personal failures and exhausted personal limits do not fall back to shared credits.

Limits reset at 00:00 UTC and count attempts: Groq counts jobs (possibly multiple bounded extraction calls), Tavily counts a search-job attempt plus each personal page extraction, Firecrawl counts personal page scrapes, Gemini counts queued personal reviews including cancelled/failed attempts. Existing workspace/job budgets still apply. Disconnect deletes the Vault secret but cannot cancel a provider request already running. API-key setup does not automatically make a paid provider request.


### Team invitations and password setup

**Team** appears under Manage for workspace administrators. Enter a colleague’s work email, choose Analyst or Viewer, and create a private invitation link. Copy it and share it directly with that colleague. Scout generates no invitation email and stores no setup token in the invitation table. Open the hosted Scout site when creating links for colleagues on other computers; localhost links work only on the computer running Scout.

New colleagues open the link (or paste it under **Set up access** on the welcome page), choose a password of at least 12 characters, and enter Scout. Supabase verifies the one-time invite token before changing the password. Workspace membership is granted only after authenticated acceptance by the exact invited, verified email and user ID. Existing verified Scout users receive a join link and sign in using their own password; administrators never receive their recovery/login tokens. Invitations expire after one hour, have a 20-per-workspace UTC-day issue limit, and can be revoked while pending. Replacing a pending invitation revokes its previous workspace invitation. Accepted memberships are not downgraded by invitation replay.

The first page also supports sign-in and email password recovery, with show/hide password controls. Recovery email delivery and redirect destinations depend on the Supabase Auth mail and URL configuration; configure the hosted Scout URL in Auth before using recovery with your team. New-user invitation links use a token hash in the URL fragment and verify directly in Scout, so their setup flow does not depend on SMTP or a redirect allowlist. Keep open signup disabled for this private workspace.

The welcome page (`#/welcome`) can be previewed while signed in using **Team → View welcome page**. Its React Bits Aurora, orbit animation, scan sweep, signal bars and Animate UI actions respect the shared animation toggle and system reduced-motion preference. Form contents survive a motion toggle.
