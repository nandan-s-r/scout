-- Scout R1 core schema (plan sections 11, 12, 14).
-- Browser access is READ-ONLY under membership RLS. All writes go through Edge Functions calling
-- service-only RPCs. Worker-only and secret tables have RLS on and NO policies (deny all to anon/authenticated).

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------- workspaces & membership
create table public.workspaces (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  created_at timestamptz not null default now()
);

create table public.workspace_members (
  workspace_id uuid not null references public.workspaces(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  role text not null check (role in ('admin', 'analyst', 'viewer')),
  status text not null default 'active' check (status in ('active', 'revoked')),
  created_at timestamptz not null default now(),
  revoked_at timestamptz,
  primary key (workspace_id, user_id)
);

-- Membership is read from the table on every check (never from user_metadata / JWT claims),
-- so revocation takes effect on the next request even if the session token is still valid.
create or replace function public.is_member(ws uuid, roles text[] default array['admin','analyst','viewer'])
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.workspace_members m
    where m.workspace_id = ws and m.user_id = auth.uid() and m.status = 'active' and m.role = any(roles)
  );
$$;
revoke all on function public.is_member(uuid, text[]) from public, anon;
grant execute on function public.is_member(uuid, text[]) to authenticated, service_role;

create table public.mandate_versions (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces(id),
  geography text not null default 'IN' check (geography = 'IN'),
  max_incorporation_age_years int not null default 10 check (max_incorporation_age_years = 10),
  stages text[] not null default array['pre-seed','seed','pre-Series A'],
  -- fund size / cheque / ownership intentionally absent: null until the owner supplies them (plan sec 22)
  is_current boolean not null default false,
  created_by uuid references auth.users(id),
  created_at timestamptz not null default now(),
  unique (id, workspace_id)
);
create unique index mandate_one_current on public.mandate_versions (workspace_id) where is_current;

-- ---------------------------------------------------------------- entities
create table public.companies (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces(id),
  display_name text not null,
  primary_domain text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, workspace_id)
);
create index companies_ws_name on public.companies (workspace_id, lower(display_name));

create table public.legal_entities (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null,
  company_id uuid not null,
  legal_name text not null,
  registration_id text,
  incorporation_date date,            -- only from legal evidence, never a footer/founding year
  incorporation_claim_id uuid,
  created_at timestamptz not null default now(),
  foreign key (company_id, workspace_id) references public.companies (id, workspace_id),
  unique (id, workspace_id)
);

create table public.company_domains (
  workspace_id uuid not null,
  company_id uuid not null,
  domain text not null,
  created_at timestamptz not null default now(),
  primary key (workspace_id, domain),
  foreign key (company_id, workspace_id) references public.companies (id, workspace_id)
);

-- Name equality is NOT a unique constraint: same-name people stay separate (plan sec 11).
create table public.people (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces(id),
  display_name text not null,
  created_at timestamptz not null default now(),
  unique (id, workspace_id)
);

create table public.company_person_roles (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null,
  company_id uuid not null,
  person_id uuid not null,
  title text,
  started_on date,
  ended_on date,
  created_at timestamptz not null default now(),
  foreign key (company_id, workspace_id) references public.companies (id, workspace_id),
  foreign key (person_id, workspace_id) references public.people (id, workspace_id),
  unique (id, workspace_id)
);

create table public.funding_events (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces(id),
  company_id uuid,
  created_at timestamptz not null default now(),
  foreign key (company_id, workspace_id) references public.companies (id, workspace_id),
  unique (id, workspace_id)
);

-- ---------------------------------------------------------------- sources & evidence
create table public.sources (
  workspace_id uuid not null references public.workspaces(id),
  id text not null,
  url text not null,
  source_family text not null,
  access_method text not null,
  enabled boolean not null default false,   -- unresolved access policy = disabled
  robots_decision text,
  terms_notes text,
  config jsonb not null default '{}'::jsonb,
  last_attempt_at timestamptz,
  last_success_at timestamptz,
  error_state text,
  primary key (workspace_id, id)
);

create table public.source_snapshots (
  id uuid primary key,
  workspace_id uuid not null references public.workspaces(id),
  source_id text not null,
  canonical_url text not null,
  final_url text not null,
  fetch_status text not null,
  http_status int,
  content_type text,
  content_hash text,                 -- bodies dedup by hash; each real fetch keeps its own row
  byte_length int,
  extracted_chars int,
  retrieved_at timestamptz not null, -- original retrieval time; cache reads never refresh it
  published_at timestamptz,
  source_family text not null,
  parser_version text not null,
  from_cache boolean not null default false,
  excerpt text,
  extraction_status text not null default 'not_extracted'
    check (extraction_status in ('extracted','no_usable_text','not_extracted')),
  job_id uuid,
  commit_id uuid,
  created_at timestamptz not null default now(),
  unique (id, workspace_id)
);
create index snapshots_ws_hash on public.source_snapshots (workspace_id, content_hash);

create table public.claims (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces(id),
  subject_type text not null check (subject_type in ('company','legal_entity','person','company_person_role','funding_event')),
  subject_id uuid not null,
  field_path text not null,
  value jsonb not null,
  status text not null check (status in ('candidate','schema_validated','excerpt_grounded','disputed','rejected','analyst_confirmed')),
  source_role text not null,
  origin_family text,
  valid_from date,
  event_date date,
  extractor_version text not null,
  model_version text,
  prompt_version text,
  grounding_checked_by text not null default 'worker' check (grounding_checked_by in ('worker','server','analyst')),
  job_id uuid,
  commit_id uuid,
  claim_key text,
  reviewed_by uuid references auth.users(id),   -- human-only (enforced in RPCs, workers can't set)
  reviewed_at timestamptz,
  review_reason text,
  created_at timestamptz not null default now(),
  unique (id, workspace_id),
  check (status <> 'analyst_confirmed' or (reviewed_by is not null and reviewed_at is not null and review_reason is not null))
);
create index claims_subject on public.claims (workspace_id, subject_type, subject_id);

create table public.claim_support (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null,
  claim_id uuid not null,
  snapshot_id uuid not null,
  quote text not null check (length(quote) <= 1200),
  start_offset int not null check (start_offset >= 0),
  end_offset int not null check (end_offset > start_offset),
  normalisation text not null default 'collapse_whitespace_v1',
  foreign key (claim_id, workspace_id) references public.claims (id, workspace_id) on delete cascade,
  foreign key (snapshot_id, workspace_id) references public.source_snapshots (id, workspace_id)
);

create table public.qualification_assessments (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null,
  company_id uuid not null,
  mandate_version_id uuid not null,
  research_as_of date not null,
  assessed_at timestamptz not null,
  rules_version text not null,
  dimensions jsonb not null,  -- six dimensions, pass/fail/unknown/review each; no composite verdict
  job_id uuid,
  commit_id uuid,
  created_at timestamptz not null default now(),
  foreign key (company_id, workspace_id) references public.companies (id, workspace_id),
  foreign key (mandate_version_id, workspace_id) references public.mandate_versions (id, workspace_id)
);

-- ---------------------------------------------------------------- research requests, cycles, jobs
create table public.research_requests (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces(id),
  author_id uuid not null references auth.users(id),
  request_type text not null,
  depth text not null check (depth in ('quick_screen','researched_profile')),
  query text not null,
  sector text, subtheme text,
  stages text[] not null default '{}',
  target_results int not null default 25,
  company_id uuid,
  mandate_version_id uuid not null,
  idempotency_key uuid not null,
  created_at timestamptz not null default now(),
  unique (workspace_id, author_id, idempotency_key),
  unique (id, workspace_id),
  foreign key (mandate_version_id, workspace_id) references public.mandate_versions (id, workspace_id)
);

create table public.research_cycles (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null,
  company_id uuid not null,
  depth text not null,
  searches_used int not null default 0,
  pages_used int not null default 0,
  active_seconds_used int not null default 0,
  opened_by uuid references auth.users(id),
  reason text,
  created_at timestamptz not null default now(),
  foreign key (company_id, workspace_id) references public.companies (id, workspace_id),
  unique (id, workspace_id)
);

create table public.worker_nodes (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces(id),
  name text not null,
  status text not null default 'active' check (status in ('active','disabled')),
  last_heartbeat_at timestamptz,
  last_success_at timestamptz,
  created_at timestamptz not null default now()
);

-- Only hashes stored. No RLS policies: unreadable from the browser.
create table public.worker_tokens (
  id uuid primary key default gen_random_uuid(),
  worker_id uuid not null references public.worker_nodes(id),
  workspace_id uuid not null references public.workspaces(id),
  token_hash text not null unique,
  created_at timestamptz not null default now(),
  revoked_at timestamptz
);

create table public.research_jobs (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null,
  request_id uuid not null,
  parent_job_id uuid references public.research_jobs(id),
  kind text not null check (kind in ('discovery','company_research','draft')),
  visibility text not null default 'workspace' check (visibility in ('workspace','private')),
  owner_id uuid references auth.users(id),
  state text not null default 'queued' check (state in ('queued','leased','running','waiting_quota','waiting_review','completed','partial','failed','cancelled')),
  depth text not null,
  company_id uuid,
  research_cycle_id uuid,
  limits jsonb not null,
  lease_id uuid,
  fence int not null default 0,
  lease_expires_at timestamptz,
  leased_by uuid references public.worker_nodes(id),
  attempts int not null default 0,
  cancel_requested boolean not null default false,
  cancel_acknowledged boolean not null default false,
  outcome_summary text,
  missing_work text[],
  error_code text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  finished_at timestamptz,
  foreign key (request_id, workspace_id) references public.research_requests (id, workspace_id),
  unique (id, workspace_id)
);
create index jobs_claimable on public.research_jobs (workspace_id, created_at) where state in ('queued','leased','running');

create table public.job_steps (
  workspace_id uuid not null,
  job_id uuid not null,
  step_key text not null,
  status text not null check (status in ('pending','running','completed','failed','skipped')),
  input_hash text not null,
  policy_version text not null,
  schema_version text not null,
  output_hash text,
  output_refs uuid[] not null default '{}',
  updated_at timestamptz not null default now(),
  primary key (job_id, step_key),
  foreign key (job_id, workspace_id) references public.research_jobs (id, workspace_id) on delete cascade
);

create table public.job_events (
  id bigint generated always as identity primary key,
  workspace_id uuid not null,
  job_id uuid not null,
  event text not null,
  detail jsonb not null default '{}'::jsonb,   -- sanitised; no private notes/recipient data
  created_at timestamptz not null default now(),
  foreign key (job_id, workspace_id) references public.research_jobs (id, workspace_id) on delete cascade
);

-- Idempotent commits. No RLS policies.
create table public.job_batches (
  workspace_id uuid not null,
  idempotency_key uuid not null,
  job_id uuid not null,
  step_key text not null,
  output_hash text not null,
  result jsonb not null,
  created_at timestamptz not null default now(),
  primary key (workspace_id, idempotency_key)
);

-- ---------------------------------------------------------------- usage / quota
create table public.usage_budget_windows (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces(id),
  provider text not null,
  resource text not null,
  window_start timestamptz not null,
  window_end timestamptz not null,
  cap_units bigint not null check (cap_units >= 0),
  reserved_units bigint not null default 0,
  used_units bigint not null default 0,
  unique (workspace_id, provider, resource, window_start)
);

create table public.usage_ledger (
  budget_window_id uuid not null references public.usage_budget_windows(id),
  attempt_id uuid not null,
  job_id uuid,
  units bigint not null,
  outcome text not null check (outcome in ('reserved','charged','not_charged','unknown')),
  created_at timestamptz not null default now(),
  primary key (budget_window_id, attempt_id)
);

-- ---------------------------------------------------------------- analyst workspace objects
create table public.shortlists (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces(id),
  owner_id uuid not null references auth.users(id),
  name text not null,
  visibility text not null default 'private' check (visibility in ('private','team')),
  created_at timestamptz not null default now(),
  unique (id, workspace_id)
);

create table public.shortlist_members (
  workspace_id uuid not null,
  shortlist_id uuid not null,
  company_id uuid not null,
  added_by uuid not null references auth.users(id),
  added_at timestamptz not null default now(),
  primary key (shortlist_id, company_id),
  foreign key (shortlist_id, workspace_id) references public.shortlists (id, workspace_id) on delete cascade,
  foreign key (company_id, workspace_id) references public.companies (id, workspace_id)
);

create table public.analyst_notes (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces(id),
  author_id uuid not null references auth.users(id),
  subject_type text not null,
  subject_id uuid not null,
  body text not null,
  visibility text not null default 'private' check (visibility in ('private','team')),
  created_at timestamptz not null default now()
);

create table public.audit_events (
  id bigint generated always as identity primary key,
  workspace_id uuid not null,
  actor_user_id uuid,
  actor_worker_id uuid,
  action text not null,
  subject_type text,
  subject_id uuid,
  detail jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

-- ---------------------------------------------------------------- RLS
do $$
declare t text;
begin
  foreach t in array array['workspaces','workspace_members','mandate_versions','companies','legal_entities',
    'company_domains','people','company_person_roles','funding_events','sources','source_snapshots','claims',
    'claim_support','qualification_assessments','research_requests','research_cycles','worker_nodes',
    'worker_tokens','research_jobs','job_steps','job_events','job_batches','usage_budget_windows',
    'usage_ledger','shortlists','shortlist_members','analyst_notes','audit_events']
  loop
    execute format('alter table public.%I enable row level security', t);
    execute format('alter table public.%I force row level security', t);
    -- browser roles never write directly
    execute format('revoke insert, update, delete, truncate on public.%I from anon, authenticated', t);
    execute format('revoke all on public.%I from anon', t);
  end loop;
end $$;

-- No policies at all (deny): worker_tokens, job_batches, usage_ledger, audit_events.

create policy own_memberships on public.workspace_members for select to authenticated
  using (user_id = auth.uid() and status = 'active');
create policy member_read on public.workspaces for select to authenticated using (public.is_member(id));

do $$
declare t text;
begin
  foreach t in array array['mandate_versions','companies','legal_entities','company_domains','people',
    'company_person_roles','funding_events','sources','source_snapshots','claims','claim_support',
    'qualification_assessments','research_cycles','worker_nodes','usage_budget_windows']
  loop
    execute format('create policy member_read on public.%I for select to authenticated using (public.is_member(workspace_id))', t);
  end loop;
end $$;

-- Jobs: workspace-visible jobs to members; private jobs (drafts) only to their owner.
create policy member_read on public.research_jobs for select to authenticated
  using (public.is_member(workspace_id) and (visibility = 'workspace' or owner_id = auth.uid()));
create policy member_read on public.job_steps for select to authenticated
  using (exists (select 1 from public.research_jobs j where j.id = job_id
                 and public.is_member(j.workspace_id) and (j.visibility = 'workspace' or j.owner_id = auth.uid())));
create policy member_read on public.job_events for select to authenticated
  using (exists (select 1 from public.research_jobs j where j.id = job_id
                 and public.is_member(j.workspace_id) and (j.visibility = 'workspace' or j.owner_id = auth.uid())));
create policy member_read on public.research_requests for select to authenticated
  using (public.is_member(workspace_id) and (author_id = auth.uid()
         or exists (select 1 from public.research_jobs j where j.request_id = research_requests.id and j.visibility = 'workspace')));

create policy owner_or_team on public.shortlists for select to authenticated
  using (public.is_member(workspace_id) and (owner_id = auth.uid() or visibility = 'team'));
create policy inherit_parent on public.shortlist_members for select to authenticated
  using (exists (select 1 from public.shortlists s where s.id = shortlist_id
                 and public.is_member(s.workspace_id) and (s.owner_id = auth.uid() or s.visibility = 'team')));
create policy owner_or_team on public.analyst_notes for select to authenticated
  using (public.is_member(workspace_id) and (author_id = auth.uid() or visibility = 'team'));
