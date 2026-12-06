-- Checked export RPCs deliberately run as invokers. New Supabase projects
-- without automatic table grants need explicit privileges for that server role.
-- Browser roles retain the read-only membership/owner RLS from prior migrations.
grant select on public.workspaces, public.workspace_members,
  public.mandate_versions, public.companies, public.legal_entities,
  public.company_domains, public.people, public.company_person_roles,
  public.funding_events, public.sources, public.source_snapshots,
  public.claims, public.claim_support, public.qualification_assessments,
  public.research_requests, public.research_cycles, public.worker_nodes,
  public.research_jobs, public.job_steps, public.job_events,
  public.usage_budget_windows, public.usage_ledger, public.usage_attempts,
  public.shortlists, public.shortlist_members, public.analyst_notes
  to service_role;
grant insert on public.audit_events to service_role;
grant usage on sequence public.audit_events_id_seq to service_role;
