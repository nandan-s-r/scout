-- Fresh projects can disable automatic Data API grants. Grant only the
-- original browser-readable core tables; their membership/owner RLS still
-- determines which rows the signed-in analyst may read. Writes use RPCs.
grant select on public.workspaces, public.workspace_members,
  public.mandate_versions, public.companies, public.legal_entities,
  public.company_domains, public.people, public.company_person_roles,
  public.funding_events, public.sources, public.source_snapshots,
  public.claims, public.claim_support, public.qualification_assessments,
  public.research_requests, public.research_cycles, public.worker_nodes,
  public.research_jobs, public.job_steps, public.job_events,
  public.usage_budget_windows, public.shortlists, public.shortlist_members,
  public.analyst_notes to authenticated;
