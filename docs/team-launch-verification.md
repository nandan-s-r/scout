# Scout team launch verification

Website: https://scout-247vc.vercel.app/

Team signup: https://scout-247vc.vercel.app/#/join

Verified on 7 December 2026 (Asia/Kolkata), against the owner's Scout Supabase project `lqcifuaqobjoimipccdq`.

## Signup and email verification

- A real signup request created an unconfirmed account using an owned test mailbox.
- Password sign-in was rejected before verification (`email_not_confirmed`).
- The actual confirmation email arrived. Its destination was the live Vercel website.
- The issued callback opened the live workspace as an analyst after the hash callback fix.
- Password sign-in, automatic domain membership, and workspace reads returned HTTP 200 afterward.
- The disposable account and its sessions were removed.
- The administrator password recovery email arrived with a live HTTPS return URL.

The signup was submitted through the same Auth API payload used by the form; the email callback and resulting workspace were checked in Chrome. Legacy callbacks with a route before the Auth fragment are normalized before the SDK initializes. New signup and recovery links return to the site root.

## Website and workspace API

- Production deployment is ready; entry JavaScript and CSS return HTTP 200.
- The entry assets reference the owner's backend and contain no server secret key.
- All 38 tested screen data relations return HTTP 200 for an analyst.
- Stored company search, profile export, weekly operations export, and provider settings return HTTP 200.
- Anonymous data access and analyst access to administrator operations are denied.
- All 12 Edge endpoints reject unauthenticated requests.
- The live research worker has a recent heartbeat.
- Existing research is preserved: 5 companies, 9 research jobs, 11 source snapshots.

## Fixes found during verification

1. Added explicit authenticated read grants required by projects with automatic Data API grants disabled.
2. Fixed email callbacks whose hash route prevented the SDK from consuming the Auth fragment.
3. Added explicit service-role read and audit privileges for profile and weekly exports.
4. Added explicit service-role writes used by checked research and analyst RPC wrappers.

Browser write privileges and membership/owner RLS were preserved. Export RPCs retain their invoker execution model.

## Regression checks

- 83 contract tests passed.
- Hosted domain-signup tests passed for verification, exact domain matching, metadata rejection, idempotency, preserved roles, revoked access, and disabled signup policy.
- `tests/integration/hosted-service-workflows.sql` passed under the real service role: exports, private notes, shortlists, research submission, idempotency replay, claim, heartbeat, completion, stale-lease rejection, and cancellation. All fixture data was rolled back.
- The queue lifecycle check exercises deployed database RPCs. It does not represent a new external research collection by the Windows worker.
- Supabase health check reported no warning or critical service-health issues.

## Remaining setup and limits

**Team-wide launch is pending a configured email sender.** The Google SMTP setup has not completed successfully. A successful delivery to the owned test mailbox does not establish unrestricted or sufficiently rated delivery to all teammates through Supabase's default sender.

PaperQA live model answers remain dependent on a Gemini key, which was deferred. Personal Groq, Gemini, Firecrawl, and Tavily connections require the relevant user's keys; the settings flow is verified, but live calls for unconfigured providers cannot be verified.

Database advisory warnings include deliberate checked SECURITY DEFINER helpers, definition-time-bound SQL functions retained for inlining, optional leaked-password protection, and policy performance recommendations. These were not represented as resolved runtime failures.
