# Operate Scout

## Hosted pilot

Use the fund’s dedicated Supabase and Cloudflare Pages projects. Check their free-plan limits and billing settings before provisioning. Keep private data, test logins, worker credentials and provider credentials outside the web build.

1. In Supabase Auth, enable email/password sign-in, disable public signup and anonymous sign-in, and set the Site URL to the exact Pages HTTPS origin. The local Auth configuration is in `supabase/config.toml`. Hosted Auth settings are a separate dashboard step.
2. Select the release commit locally. Authenticate the Supabase CLI through its login flow, then run the commands below from the repository root. Review the migration list and dry run before applying it. The per-function configuration allows the worker endpoint to validate Scout worker credentials. User endpoints keep the gateway JWT check enabled and verify the session again with Supabase Auth. Each operation checks current workspace membership. Edge clients use the project’s default secret from `SUPABASE_SECRET_KEYS` when available and support the legacy service-role key.
3. Provision the first administrator using the procedure below. In Cloudflare Pages, connect this repository, use `apps/web` as the root directory, `npm ci && npm run build:pilot` as the build command and `dist` as the output directory. Configure Node 22 and only `VITE_SUPABASE_URL` and `VITE_SUPABASE_PUBLISHABLE_KEY` for this environment.
4. Open the Pages URL from two devices. Sign in as different analysts, submit one pilot request, follow its queue entry, open its evidence and verify that each analyst’s private note and draft are visible only to their owner. Verify anonymous and revoked accounts cannot read the workspace. Record the commit, deployment URLs, date, coverage and any failures in the pilot log.

```sh
supabase login
supabase link --project-ref "$SCOUT_PROJECT_REF"
supabase migration list --linked
supabase db push --linked --include-all --dry-run
supabase db push --linked --include-all
supabase functions deploy --project-ref "$SCOUT_PROJECT_REF"
```

Projects created from an earlier Scout revision can have newer migration timestamps recorded before some release migrations. The dry run lists the pending files across that history. Review them against this repository and take a backup before upgrading a populated hosted workspace. The upgrade from the pre-release default branch preserved a pre-existing company and produced the same public function and view definitions as a fresh install.

For a release that changes the worker contract, stop the pilot poller after its active job finishes. Apply the database migrations and deploy the Edge Functions from the same revision before restarting the updated worker and opening the new Pages build. Retain the worker's observation database through the update. The first poll rechecks the queue, and the research queue displays the latest heartbeat.

Use the platform guides when connecting the hosting accounts. [Cloudflare Pages React deployments](https://developers.cloudflare.com/pages/framework-guides/deploy-a-react-site/) · [Supabase Edge deployments](https://supabase.com/docs/guides/functions/deploy) · [Supabase function authentication](https://supabase.com/docs/guides/functions/auth-headers)

## First administrator and members

In Supabase **Authentication → Users → Add user**, provision each approved person using one of these flows.

- **Create new user** with a unique password. Verify email ownership through the team’s identity channel before marking the address confirmed. Deliver the password through the team’s private credential manager.
- **Send invitation** after configuring the project’s email delivery and exact HTTPS Site URL. The recipient opens the one-time link and selects **Set your password** in Scout. They can then sign in with that password. An authenticated person without an active workspace membership sees **Workspace access required**.

Record the Supabase user UUID for each account. Ask the first admin to sign in successfully before bootstrapping the workspace. The bootstrap command requires an active, confirmed email/password profile. Resolve any suspended account through the project’s normal review process.

Choose a new workspace UUID, then run the following against the named Scout database with an authorized `psql` connection. The script creates one workspace, its first admin and a current India mandate in one transaction. Repeating the command for the same active admin is safe. Store the workspace UUID for later administration.

```sh
PGSERVICE=scout-production psql -X -v workspace_id="$SCOUT_WORKSPACE_UUID" \
  -v admin_id="$SCOUT_ADMIN_USER_UUID" -v workspace_name="247VC" \
  -f scripts/provision-admin.sql
```

The first admin selects **Check membership** after bootstrap, then opens **Operations → Workspace members** to activate the remaining provisioned UUIDs with the intended roles. Each signed-in member can select **Check membership** to enter. Membership revocation is enforced on the next request.

For password recovery, verify the person through the existing team identity channel. When project email delivery is available, send a Supabase Auth password recovery link to the verified address. Opening the link brings the recipient to Scout’s **Set your password** form. For operator-assisted recovery of an active, confirmed email/password profile, use an authorized admin machine. There, load `SUPABASE_URL` and `SUPABASE_SECRET_KEY` (or the legacy `SUPABASE_SERVICE_ROLE_KEY`) from the project secret manager, then run `python3 scripts/recover-password.py USER_UUID`. Enter the replacement password at the hidden prompts. Transfer it through the team credential manager, then clear the administrative environment. During a suspected compromise also revoke the user’s membership while investigating active sessions.

## Windows worker

Use the actual spare laptop to record Windows edition/build, 64-bit architecture, free RAM and disk. Check its TLS trust store, sleep settings and network. Install Git and uv for that user. Clone this repository and select the same release as the backend. From PowerShell in the checkout root:

```powershell
uv python install 3.12
uv sync --project worker --python 3.12 --locked --no-dev
.\worker\.venv\Scripts\python.exe -m scout_worker check-source pib_national_startup_awards_2026 --sources config\sources --cache "$env:LOCALAPPDATA\Scout\observations.sqlite3"
```

Before connecting the laptop to the workspace, run the fixture check from the checkout root. It uses a temporary observation database, a loopback HTTP server and a synthetic worker token.

```powershell
.\worker\.venv\Scripts\python.exe tests\integration\windows-worker.py
```

From the workspace’s **Operations → Worker nodes**, register the laptop by name. Enter the one-time token into the following configuration prompt. Windows DPAPI encrypts it for the scheduled user on that machine. Rotate the credential from the same worker row and repeat Configure after replacing a token.

```powershell
.\scripts\worker-windows.ps1 Configure -ControlUrl "https://PROJECT_REF.supabase.co/functions/v1/worker-control"
.\scripts\worker-windows.ps1 Doctor
.\scripts\worker-windows.ps1 Once
.\scripts\worker-windows.ps1 Run
```

Doctor checks the environment and local ledger. Once polls the actual endpoint. Submit a quick screen in the web app and check the heartbeat, lease and resulting evidence there. For local diagnostics, run `python -m scout_worker export-local-diagnostics` in the worker environment with the configured endpoint, token, sources and cache. Redirect stdout to a private JSON file. The report includes runtime versions, disk capacity, adapter count and configuration errors.

After the manual pilot passes, open Windows Task Scheduler as the worker’s low-privilege account. Configure a task at logon using `powershell.exe` with arguments `-NoProfile -File "C:\path\to\scout\scripts\worker-windows.ps1" Run`. Select **Do not start a new instance** and enable restart on failure. Use the same account that ran Configure so DPAPI can unlock its credential. Test a network disconnect, sleep/wake and restart with a queued job. Record time to reclaim and inspect the job’s evidence IDs for duplicates.

## Source registry

Each worker reports its active configuration on startup and after a change. Operations shows adapter readiness, permitted retention and the most recent actual source observation. A worker can serve discovery listings, company profile pages, or both. Run `scout-worker doctor` to see the source IDs for each role. The shareable diagnostics export reports only their counts. Use `scout-worker check-source SOURCE_ID` to check policy and the local refresh ledger. A company page needs body retention approval and an evidenced matching domain before a profile job will use it. A configured publication date after the job’s research cutoff skips the page before retrieval. A removed listing stays visible with its history. Differing active-worker policies appear as `policy_conflict` with unresolved retention until the workers agree. Catalog URLs contain only public origins. Retrieval and extraction failures stay visible until a later successful observation.

The control plane reserves each registered source ID and its page allowance together before collection. Workers in the same workspace share that source’s earliest next request time. A response with a later publisher `Retry-After` extends the hold. The encrypted database backup preserves those holds. Keep the notebook’s observation ledger for replaying its original evidence after interruptions.

Upgrade the database and Edge functions before switching workers. Older workers can receive a generic run-limit result during a source cooldown. A lone legacy worker without a reported source registry can enforce unknown publisher intervals only from its own ledger. Upgrade it before moving its jobs to another notebook.

## Reviewing historical evidence

A shared founder, company identity link or technical assessment requires citations visible to the workspace. Private decisions and drafts can draw on evidence visible to their owner. Before sharing a decision history, Scout rechecks the citations and research jobs across its revisions.

After an upgrade, some older person records have no source attached to the name itself. Review the original supporting material before using those names in a new shared role. An older technical assessment with a private counterclaim requires the evidence scope to be resolved before a new shared revision can use that counterclaim.

## Weekly operations CSV

Analysts and admins can open **Operations → Weekly operations report**, select a date, and download the CSV. Its inclusive dates are Monday through Sunday in Asia/Kolkata. The current week contains activity through download time. Each row has the week, generation timestamp, reporting period, metric and value. A workspace containing authored fixtures is marked in the file.

- **Screening.** The cohort contains each canonical company with a visible assessment or a visible analyst dimension review in that week. Linked records count once using their current identity mapping. As in the detailed weekly review, a researched profile takes precedence over a quick screen, then the most recent active assessment determines the representative record. The current effective screening bucket determines the count. Reviewed qualified contributes to **qualified**, Outside mandate contributes to **rejected**, and the remaining buckets contribute to **review**. These counts can change when evidence, reviews, identity links or the mandate change after the week.
- **Evidence coverage.** The numerator counts effective dimensions with at least one cited evidence key on the representative record. The denominator is six dimensions per company in the cohort. The CSV includes their percentage, rounded to two decimal places. With zero companies the denominator is zero and the percentage is blank. Coverage measures citation presence and carries no independent verification of quality.
- **Provider use.** Resources count once per visible job attempt, including when daily and monthly budget windows overlap. The week is determined by reservation time, or the recorded ledger time for older receipts. Charged units use the settled amount. Pending and uncertain units use the reservation amount. Uncharged attempts are separate. Resource groups retain their native units, such as page fetches or tokens. The report names HTTP, Tavily and Groq and groups other identifiers under **other**. Older attempts without any recorded reservation time appear only in the all-time undated count.
- **Queue and workers.** The report records the oldest currently queued job visible to the downloading analyst, with its ID, creation time and age in seconds. These fields are blank if the queue is empty. Current worker counts use the same six-minute heartbeat threshold as Operations. These measurements describe download time even for a past or quiet week.

## Encrypted backup and restore

Use a dedicated Scout database. The operator needs a PostgreSQL client matching the server major, GnuPG, Bash and GNU coreutils. Create libpq service entries for the authorized source and an isolated restore target. Configure TLS certificate verification and authenticate through your password manager or protected libpq password file. The restore role must own the application tables and be able to populate Auth users and identities.

The archive contains public application data and sequences, the private memo and memo-revision tables in `scout_internal`, email/password users, identity links and the ordered migration versions required for recovery. Financial scenario assumptions and calculated results are stored in the public schema under author-only access policies. If a workspace already contains private memos and its last archive predates the memo-table backup change, take a fresh export while the source is available. Use the exact source revision to supply migration SQL and function code. Keep project configuration and the worker’s source-policy-limited SQLite cache under separate encrypted backups. Manage provider keys, database credentials, Auth signing keys and the backup decryption key in the team secret manager. Each restore retires saved worker credentials.

```sh
PGSERVICE=scout-production scripts/scout-backup.sh export \
  "/secure/backups/scout-$(date -u +%Y%m%dT%H%M%SZ).sql.gpg" "$BACKUP_KEY_FINGERPRINT"
```

Copy the ciphertext to an approved location outside the worker laptop. Check **Operations → Encrypted database backup** for completion time and archive SHA-256. Keep the decryption key separately. Pause migrations throughout an export.

For recovery, prepare an empty, isolated Supabase project with compatible Auth and PostgreSQL versions. Apply the same Scout migrations and keep workers disconnected. Use a private encrypted filesystem or tmpfs for `TMPDIR`. Compare the ciphertext SHA-256 against the recorded value, then restore:

```sh
PGSERVICE=scout-recovery TMPDIR=/secure/scratch \
  scripts/scout-backup.sh restore /secure/backups/CHOSEN_ARCHIVE.sql.gpg
```

The tool decrypts before issuing SQL, checks migration versions and refuses populated targets. It imports in one transaction, suppressing application triggers during replay while retaining foreign-key checks. Test sign-in, private note visibility, evidence links and queue reads. Register fresh worker credentials only when the recovered environment is ready. [Supabase backup and restore guidance](https://supabase.com/docs/guides/platform/migrating-within-supabase/backup-restore)

The research queue shows the latest enabled worker heartbeat and the latest successful source collection in the workspace. Operations shows each registered worker separately. An idle worker can sleep for five minutes between polls. A heartbeat becomes overdue after six minutes, measured by Postgres. Queued requests remain available for the next worker check-in.

## Rehearsal results

On 30 November 2026, a clean local Supabase project applied the release migrations using `scripts/dev-stack.sh`. On first run, each project ID gets its own loopback Docker network. The helper reuses existing dedicated loopback networks. For projects created on the old shared `scout_development` network, run the helper from each nondefault project’s checkout first. It briefly stops that project, preserves its data volumes and restarts its services on a dedicated network. Then rerun it for the default project. After upgrading an existing checkout, rerun the helper to apply migrations and reload that project’s Edge runtime with the checked-out contract files. When a function is added, removed or changes its gateway JWT requirement, the helper briefly stops the local stack and starts it with its existing data volumes so the CLI registers the new routes. A network upgrade rehearsal retained the original Auth login, workspace UUID, admin membership, current mandate and registered worker while a peer stayed online. A second run preserved an operator-named dedicated network and the running database container. The rehearsal also verified that an atomically replaced contract file was visible inside the running Edge container after this step. For simultaneous stacks, configure a distinct project ID and unused ports in the rehearsal checkout before startup. `python3 tests/integration/pilot_auth.py` verified closed signup, rejection of suspended and unconfirmed profiles, successful operator-assisted recovery, repeatable first-admin bootstrap, and analyst admission and revocation through the Edge endpoint.

The production pilot build ran on a local HTTPS origin. A Chromium test opened real Supabase Auth invitation and recovery callbacks, refreshed the password form, set a replacement password and verified that the previous password failed. In separate browser sessions, the first administrator activated the invited analyst in Operations. The analyst entered the workspace and lost access after revocation. Run `npm run test:browser -- password-links` in `apps/web` with `SCOUT_WEB_URL` set to a loopback client connected to the same disposable stack. The test generates Auth links without sending email. Hosted delivery, DNS, TLS and access from two physical devices still require the hosted pilot.

On 30 November 2026, `DOCKER_CONTEXT=default tests/integration/restore-drill.sh` ran against two isolated PostgreSQL containers with GoTrue and the Scout migrations. A synthetic discovery job committed source evidence and generated a company research child. Its owner cited that evidence in two revisions each of a private decision, draft and memo. The owner also saved two private financial scenario revisions with different follow-on investments.

The target rejected a truncated ciphertext and retained zero users, workspaces and claims. Retrying with the intact archive restored both accounts, the mandate, the parent/child relationship and the original claim, support and snapshot UUIDs. The owner’s memo reads resolved the original claim, support and snapshot for both revisions. Scenario reads matched the original assumptions and results, including exit ownership of 14% and 13%, and the second exit-value input of `9007199254740993.123456`. The target preserved the exact quote, content hash, retrieval time, citation links and authorship. A second workspace member could see none of the private records. After recovery, the owner saved third revisions of the draft, memo and scenario, then shared the decision. Only the decision became visible to the second member. An unrelated internal table retained zero rows. A pre-workbench archive restored on its matching earlier schema, and the newer target rejected it on the migration-version check. The restored worker authentication lookup rejected the old credential. Attempting another restore into this populated target failed.

On 30 November 2026, Wine 11.0 executed the official AMD64 Windows CPython 3.12.10 build and the locked Windows wheels. The worker suite passed 204 tests. Doctor and diagnostics reported SQLite 3.49.1, three enabled listing adapters and libcurl with OpenSSL 3.6.5 and Schannel. Native PycURL fetched a synthetic HTML fixture over loopback. The Windows parser extracted text, stored the permitted metadata, and reopened the observation ledger across processes in a Windows directory containing spaces, `%`, `#` and `é`. The worker sent a claim with its source catalog, a heartbeat, two checkpoints, a batch commit and a completion request. The fixture had no company context, so the worker correctly reported a partial outcome. [Official Windows CPython package](https://www.python.org/downloads/release/python-31210/)

To reproduce on x86-64 Linux with Wine, uv, Python 3, curl and sha256sum, run `tests/integration/windows-worker-wine.sh` from the checkout. It creates a temporary Wine prefix, verifies the Python archive and wheel hashes, runs the Windows suite and fixture, then removes the prefix. The initial downloads need network access. The worker uses local fixtures throughout. Run DPAPI setup, Task Scheduler, trust-store, sleep/wake and hardware measurements on the physical laptop.

A Chromium test against the local Auth/Edge stack registered a worker, rotated its token and verified the old token received HTTP 401 while the replacement reached request validation. A separate disposable Auth account accepted the replacement password and rejected the old password. The Windows hardware, hosted project configuration, team account recovery and remote-device pilot require an on-device rehearsal.
