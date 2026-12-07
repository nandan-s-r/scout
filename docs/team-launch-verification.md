# Scout login and team access verification

Website: https://scout-247vc.vercel.app/
Team signup: https://scout-247vc.vercel.app/#/join

Updated 7 December 2026 (Asia/Kolkata), against the owner's Scout Supabase project `lqcifuaqobjoimipccdq`.

## Final access flow

- Keep email and password login.
- New colleagues use **Create account**, their exact `@247vc.in` work email, and a password of at least 12 characters.
- Email confirmation is disabled. New signups receive a session immediately and join as analysts; no email link or administrator invitation is required.
- Existing administrator roles are preserved. Separate administrator credentials are provisioned privately, never in source control.
- Anonymous signup and the superseded guest-entry endpoint are disabled. Membership and owner RLS remain enforced.
- Forgotten passwords use administrator-assisted reset; the website no longer sends users into the unfinished SMTP recovery flow.

## Verification

- 83 contract tests passed and the production TypeScript/Vite build passed.
- The personal administrator and separate administrator both passed live Auth password sign-in and administrator access checks.
- A disposable account created through the live browser signup form received a confirmed session without an email step and entered the analyst workspace.
- All 38 screen-data relations returned HTTP 200 for that analyst.
- Provider settings, profile export, weekly export, and administrator membership management returned HTTP 200.
- Analysts could not use administrator controls; unauthenticated workspace data remained inaccessible.
- Production assets use the owner's backend and contain no server secret key.
- Supabase's security advisor reported no error-level findings after the permission change.

The final browser regression passed on the live production hostname: both administrator logins, Team access, immediate teammate signup, analyst-only navigation, company directory and qualified count, API-key settings, reload, sign-out and password sign-in, wrong-password rejection, non-work-email rejection, and mobile layout. The final run recorded no browser exceptions and no failed data requests. Disposable signup accounts and sessions were removed. The detailed browser and API reports are kept locally.

Production frontend deployment: `dpl_CHFNHfmEfkE3yXdsCSecJaY7vpZj`, source commit `b3e7296276da198010ce2a13151fe2fc79a41500`.

## Preserved data and service limits

Existing research data was preserved. Personal Gemini, Groq, Firecrawl, and Tavily connections still require the appropriate provider keys. A successful login does not establish that an unconfigured provider can perform live research. Gemini model setup was previously deferred.

## Changes

The email confirmation step was removed from the signup UI and hosted Auth configuration. The old callback normalization remains for previously issued password links. Superseded guest access was closed, and a narrow service-role column privilege restores the row lock used by administrator account management. No browser write privileges or ownership policies were broadened.
