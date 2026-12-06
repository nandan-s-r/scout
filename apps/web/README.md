# Scout analyst workspace

Run `npm ci` in this directory. For the local stack, run `python3 scripts/local.py web` from the repository root after initializing the local workspace. Sign in with the provisioned account. For a hosted build, set `VITE_SUPABASE_URL` and `VITE_SUPABASE_PUBLISHABLE_KEY` before running `npm run build`. Publish the generated `dist/` directory to the static host. Navigation uses hash routes.

## Browser verification

With Scout's local Supabase running, prepare the development workspace and its evidence fixture from the repository root.

```sh
DOCKER_CONTEXT=default python3 tests/integration/local_stack.py .scout-local/demo
DOCKER_CONTEXT=default python3 scripts/local.py web
```

In a second shell, run the browser suite.

```sh
cd apps/web
npx playwright install chromium
npm run test:browser
```

The fixture workspace has its own account in `.scout-local/demo/login.json` and displays a persistent **Demo · Contains authored fixture data** notice. The seeder refuses existing unmarked workspaces.

The tests submit and cancel a research request, create a shortlist, and record reviews and private follow-ups on Example Optics. Use an isolated local workspace for repeat runs. The default web URL is `http://127.0.0.1:5173`. Override it with `SCOUT_WEB_URL`, the test login with `SCOUT_LOCAL_LOGIN`, or the browser binary with `SCOUT_CHROMIUM_PATH`.

The responsive Chromium rehearsal used **360 × 740**, **390 × 844**, and **1280 × 720** viewports against production assets and a synthetic analyst account. At each size the analyst submitted a research request, filtered the queue, cancelled the job, opened the fixture company’s cited evidence, and saved a private note. On phones the navigation dialog supports keyboard entry, Escape and focus return. Run `npm run test:browser -- responsive.spec.ts` with the local evidence fixture and login described above to repeat it.

For Cloudflare Pages, set the project root to `apps/web`, the build command to `npm run build:pilot`, and the output directory to `dist`. The pilot build checks the HTTPS project URL and browser key before generating assets. Use the selected project's publishable or legacy anon key. Confirm login against that project after deployment.

## Animation components

Scout uses `@animate-ui/react` 2.4.6 RippleButton primitives with Motion 14.14.0, plus adapted React Bits Aurora, BlurText, CountUp and SpotlightCard components. Their source versions and adaptations are recorded in `src/components/react-bits/UPSTREAM.json`; distribution notices are included in `public/third-party-ui-notices.txt`. The motion preference controls the shader, text, counter and pointer effects and respects the system's reduced-motion preference. Pausing effects retains form state. Outreach drafts is no longer exposed in navigation or routes; stored records are retained.

## Analyst citations

In Companies, use **Add company from a source** for a distinct record or open an existing match. In a profile’s Evidence tab, **Add cited evidence** stores the source URL, exact excerpt, observation time and analyst rationale. Private journal entries stay visible to their author. Choosing workspace visibility places the reviewed fact in the shared dossier and makes it available to the next company research job. For incorporation, select the applicable legal entity and cite its official record. Stage assessments carry a separate as-of date.

From the repository root, `python3 tests/integration/manual_evidence.py` runs an isolated local Auth, Edge and worker check with synthetic cited facts.

## Reviewed company identities

Open the intended canonical profile’s **Identity** tab to link a candidate. Select one supported claim from each record and give the reason for the link. Cite a first-party or official rename, the same corporate homepage in both records, or the same Indian corporate identification number in two official records. A name citation can quote the homepage even when another record already owns the domain in Scout.

The Evidence and Decisions tabs identify each linked record by its original company. Each decision retains its original access settings. Further research uses the canonical company and the combined remaining budget. Use **Undo this link** to separate the records and retain the dated review history.


A profile promotion continues the displayed assessment’s query, sector, subtheme and stage filters using its existing budget. For a new topic, submit a separate request from the scouting desk. A human positive relevance decision requires a description identified by that assessment or a cited **Supported research topic** matching the displayed subtheme or, when there is no subtheme, the full request query. Copy the sector onto the citation when the assessment shows it alongside the topic. A company-only refresh has no research topic.


## Typography

Scout uses self-hosted Instrument Serif (regular and italic) for display headings and Manrope Variable for the interface, navigation, forms and research text. IBM Plex Mono remains for data labels. The role tokens and responsive type scale live in `src/typography.css`. Font licenses are included in `public/third-party-font-notices.txt`.


## Opening sequence

Fresh login/landing visits open with a ten-second scene: founders, rockets, robotics, compute, energy, materials and satellite signals drift, connect, converge, and reveal Scout. Authentication initializes in parallel. Skip intro (or Escape) advances early; motion-off and OS reduced-motion preferences bypass the scene. It plays once within a page visit, so switching views does not replay it. Existing signed-in deep links open their workspace directly. Invitation token hashes stay in place for password setup after the scene; recovery/password-reset flows bypass the introduction.


The opening uses a near-black background with restrained gold lines, warm ivory type and yellow signal points. Scout clears before a centered 247VC reveal on warm ivory, then the login page appears at ten seconds. The official 500×175 WebP wordmark from https://247vc.in/wp-content/uploads/2026/05/logo-247VC.webp is stored locally as `public/247vc-logo-official.webp` (12.4 KB), capped at 400 CSS pixels and never blurred or scaled during the reveal. The original supplied logo remains available for the existing footer placements.
