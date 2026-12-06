-- Only analysts whose decisions are visible on this company enter the filter.
create view public.company_decision_authors with (security_invoker=true) as
  select distinct workspace_id,profile_id,author_user_id from public.related_company_decisions;
revoke all on public.company_decision_authors from public,anon;
grant select on public.company_decision_authors to authenticated;
