-- Invoker RPC wrappers perform these writes after validating the verified
-- actor's workspace role and ownership. Restore the server-role privileges
-- that older Supabase projects supplied automatically. No browser grant changes.
grant insert on public.analyst_evidence_entries, public.analyst_notes,
  public.analyst_tasks, public.audit_events, public.claim_support,
  public.claims, public.companies, public.company_domains,
  public.company_identity_links, public.company_person_roles,
  public.draft_revisions, public.drafts, public.funding_events,
  public.funding_submissions, public.investment_decision_revisions,
  public.investment_decisions, public.legal_entities, public.people,
  public.professional_records, public.qualification_reviews,
  public.research_jobs, public.research_requests, public.sender_profiles,
  public.shortlist_members, public.shortlists, public.source_snapshots,
  public.technical_evidence to service_role;
grant update on public.analyst_tasks, public.claims, public.companies,
  public.company_identity_links, public.drafts, public.investment_decisions,
  public.legal_entities, public.qualification_reviews, public.research_cycles,
  public.research_jobs, public.research_requests, public.usage_attempts,
  public.usage_budget_windows, public.usage_ledger to service_role;
grant delete on public.company_domains, public.shortlist_members to service_role;
