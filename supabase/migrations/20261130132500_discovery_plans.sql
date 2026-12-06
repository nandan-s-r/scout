-- Keep the first accepted plan across lease expiry, laptop changes and cache loss.
create table public.discovery_plans (
  job_id uuid primary key,
  workspace_id uuid not null,
  plan jsonb not null check (jsonb_typeof(plan)='object'),
  created_at timestamptz not null default now(),
  foreign key (job_id,workspace_id) references public.research_jobs(id,workspace_id) on delete cascade
);
alter table public.discovery_plans enable row level security;
alter table public.discovery_plans force row level security;
revoke all on public.discovery_plans from public, anon, authenticated;
grant select on public.discovery_plans to authenticated;
create policy read_job_plan on public.discovery_plans for select to authenticated
using (exists (select 1 from public.research_jobs j where j.id=discovery_plans.job_id
    and j.workspace_id=discovery_plans.workspace_id));

create function public.worker_discovery_plan(p_worker_id uuid, p_job_id uuid, p_lease_id uuid,
                                            p_fence int, p_plan jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare j public.research_jobs := public._check_lease(p_worker_id,p_job_id,p_lease_id,p_fence);
        saved jsonb;
begin
  if j.kind not in ('discovery','company_research') then perform public._err('invalid_contract'); end if;
  select d.plan into saved from public.discovery_plans d where d.job_id=j.id;
  if saved is null and p_plan is not null and not j.cancel_requested then
    if jsonb_typeof(p_plan)<>'object' or octet_length(p_plan::text)>98304
       or not (p_plan ?& array['version','topic','phrases','source_targets','evidence_questions','vocabulary_version','page_limit','search_limit'])
       or (p_plan->>'version') is distinct from '1'
       or jsonb_typeof(p_plan->'source_targets')<>'array' or jsonb_typeof(p_plan->'evidence_questions')<>'array'
       or jsonb_typeof(p_plan->'phrases')<>'array'
    then perform public._err('invalid_contract'); end if;
    if jsonb_array_length(p_plan->'source_targets')>100 or jsonb_array_length(p_plan->'phrases')>32
       or jsonb_array_length(p_plan->'evidence_questions')>8
       or (p_plan->>'page_limit')::int not between 0 and (j.limits->>'max_pages')::int
       or (p_plan->>'search_limit')::int not between 0 and (j.limits->>'max_searches')::int
       or exists(select 1 from jsonb_array_elements(p_plan->'source_targets') t
                 group by t->>'source_id' having count(*)>1)
    then perform public._err('invalid_contract'); end if;
    insert into public.discovery_plans(job_id,workspace_id,plan) values(j.id,j.workspace_id,p_plan)
      returning plan into saved;
  end if;
  return public._envelope(j,jsonb_build_object('kind','discovery_plan','plan',saved));
end $$;
revoke all on function public.worker_discovery_plan(uuid,uuid,uuid,int,jsonb) from public,anon,authenticated;
grant execute on function public.worker_discovery_plan(uuid,uuid,uuid,int,jsonb) to service_role;
