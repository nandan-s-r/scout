# Hosted Scout authentication

Production site: **https://scout-247vc.vercel.app/**

In the Supabase project **Scout 247VC** (`gspplsdyitlfnnllxpfw`), Authentication → URL Configuration must use:

- Site URL: `https://scout-247vc.vercel.app`
- Redirect URLs: `https://scout-247vc.vercel.app/`, `https://scout-247vc.vercel.app/#/desk`, `https://scout-247vc.vercel.app/#/set-password`, and `https://scout-247vc.vercel.app/#/join`.

Retain any separately approved development URLs. A localhost address must not be the hosted project's default Site URL. Keep email confirmation enabled.

The web client requests a return to its own origin for signup, resend, and password recovery. Supabase must allow that exact production destination; otherwise Auth can fall back to the default Site URL. A local `supabase/config.toml` edit alone does not update these hosted settings.

Before sharing with the team, create a disposable account with an inbox you control, check that its confirmation email arrives, inspect the link's `redirect_to` destination, open the link, verify that the browser reaches the hosted workspace, and confirm the resulting membership is an analyst. Test that the account cannot join before confirmation. Remove the disposable account after verification.
