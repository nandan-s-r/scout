# Hosted Scout authentication

Production site: **https://scout-247vc.vercel.app/**

In the Supabase project **Scout 247VC** (`lqcifuaqobjoimipccdq`), owned by the **247VC** organization in Nandan's account, Authentication → URL Configuration must use:

- Site URL: `https://scout-247vc.vercel.app`
- Redirect URLs: `https://scout-247vc.vercel.app/`, `https://scout-247vc.vercel.app/#/desk`, `https://scout-247vc.vercel.app/#/set-password`, and `https://scout-247vc.vercel.app/#/join`.

Retain any separately approved development URLs. A localhost address must not be the hosted project's default Site URL. Keep email confirmation enabled.

Team delivery requires a configured SMTP sender. Supabase's default email service has recipient and sending limits. Use an approved email service; Google SMTP requires an App Password when the account permits it. The SMTP username and From address must match the Google account that generated the App Password. Never use the ordinary Google password. Keep the sender credential outside the repository.

After moving an existing workspace without transferring passwords, its administrator must use **Forgot password** to choose a new Scout password through the verified mailbox. Existing research IDs and workspace roles can be preserved without copying Auth passwords, sessions, provider secrets, or worker credentials.

The web client requests a return to its own origin for signup, resend, and password recovery. Supabase must allow that exact production destination; otherwise Auth can fall back to the default Site URL. A local `supabase/config.toml` edit alone does not update these hosted settings.

Before sharing with the team, create a disposable account with an inbox you control, check that its confirmation email arrives, inspect the link's `redirect_to` destination, open the link, verify that the browser reaches the hosted workspace, and confirm the resulting membership is an analyst. Test that the account cannot join before confirmation. Remove the disposable account after verification.
