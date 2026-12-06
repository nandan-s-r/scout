-- Some HTTP calls have no quota window. Record reservation time independently
-- of billing, and recover only times actually recorded before this migration.
alter table public.usage_attempts add column reserved_at timestamptz;
update public.usage_attempts a set reserved_at=coalesce(a.http_reserved_at,(
  select min(l.created_at) from public.usage_ledger l
  where l.attempt_id=a.attempt_id and l.budget_window_id=any(a.window_ids)
));
alter table public.usage_attempts alter column reserved_at set default now();
create index usage_attempts_week on public.usage_attempts(workspace_id,reserved_at);
grant select on public.worker_presence to service_role;

create function scout_internal.weekly_operations(actor uuid,ws uuid,selected date) returns jsonb
language plpgsql stable security invoker set search_path='' as $$
declare
  monday date := date_trunc('week',selected::timestamp)::date;
  starts timestamptz := monday::timestamp at time zone 'Asia/Kolkata';
  ends timestamptz := (monday+7)::timestamp at time zone 'Asia/Kolkata';
  screening jsonb; usage_rows jsonb; undated bigint; queue_head jsonb; workers jsonb;
begin
  if coalesce(public._member_role(actor,ws),'') not in ('analyst','admin') then perform public._err('forbidden'); end if;
  if selected is null or monday>(statement_timestamp() at time zone 'Asia/Kolkata')::date then
    perform public._err('invalid_contract');
  end if;

  -- Same active-company cohort and representative preference as weekly-review.sql.
  -- Service-role reads must explicitly apply the authenticated actor's privacy rules.
  with active as (
    select distinct on (m.canonical_id) a.company_id
    from public.qualification_assessments a
    join public.qualification_identity_members m on m.workspace_id=ws and m.company_id=a.company_id
    join public.research_jobs j on j.workspace_id=ws and j.id=a.job_id
    where a.workspace_id=ws and a.created_at<ends and scout_internal.readable_job(ws,a.job_id,actor)
      and scout_internal.readable_dimensions(ws,a.dimensions,actor)
      and (a.created_at>=starts or exists(
        select from public.qualification_reviews r where r.workspace_id=ws and r.assessment_id=a.id
          and r.created_at>=starts and r.created_at<ends and not exists(
            select from unnest(r.evidence_claim_ids) ref where not scout_internal.readable_claim(ws,ref,actor))))
    order by m.canonical_id,(j.kind='company_research' and j.depth='researched_profile') desc,a.created_at desc,a.id
  ), classified as (
    select s.bucket,(select count(*) from jsonb_each(s.dimensions) d
      where jsonb_array_length(coalesce(d.value->'evidence_claim_keys','[]'::jsonb))>0) as covered
    from active a join public.companies c on c.workspace_id=ws and c.id=a.company_id
    cross join lateral scout_internal.company_screening(c,actor) s
  )
  select jsonb_build_object('active_companies',count(*),'qualified',count(*) filter(where bucket='Reviewed qualified'),
    'rejected',count(*) filter(where bucket='Outside mandate'),
    'review',count(*) filter(where bucket not in ('Reviewed qualified','Outside mandate')),
    'dimensions_with_evidence',coalesce(sum(covered),0),'dimensions_total',6*count(*),
    'evidence_coverage_percent',round(100.0*sum(covered)/nullif(6*count(*),0),2)) into screening from classified;

  -- The attempt table has one row per resource, even with overlapping daily/monthly budgets.
  -- Earlier ledger-only receipts are deduplicated by attempt, provider and resource.
  with legacy as (
    select distinct on(l.job_id,l.attempt_id,w.provider,w.resource) w.provider,w.resource,l.outcome,l.units,l.created_at
    from public.usage_ledger l join public.usage_budget_windows w on w.id=l.budget_window_id and w.workspace_id=ws
    join public.research_jobs j on j.workspace_id=ws and j.id=l.job_id
    where l.created_at<ends and (j.visibility='workspace' or j.owner_id=actor)
      and not exists(select from public.usage_attempts a where a.workspace_id=ws and a.attempt_id=l.attempt_id and a.resource=w.resource)
    order by l.job_id,l.attempt_id,w.provider,w.resource,l.created_at,w.id
  ), attempts as (
    select a.provider,a.resource,a.outcome,case when a.outcome='charged' then a.settled else a.reserved end as units
    from public.usage_attempts a join public.research_jobs j on j.id=a.job_id and j.workspace_id=ws
    where a.workspace_id=ws and a.reserved_at>=starts and a.reserved_at<ends and (j.visibility='workspace' or j.owner_id=actor)
    union all select provider,resource,outcome,units from legacy where created_at>=starts
  ), totals as (
    select case when provider in ('http','tavily','groq') then provider else 'other' end as provider_group,
      case when resource in ('search_call','model_call','page_fetch','input_tokens','output_tokens','total_tokens','browser_seconds')
        then resource else 'other' end as resource_group,
      count(*) as resource_attempts,coalesce(sum(units) filter(where outcome='charged'),0) as charged_units,
      coalesce(sum(units) filter(where outcome='reserved'),0) as pending_units,
      coalesce(sum(units) filter(where outcome='unknown'),0) as uncertain_units,
      count(*) filter(where outcome='not_charged') as uncharged_attempts
    from attempts group by 1,2
  )
  select coalesce(jsonb_agg(to_jsonb(t) order by provider_group,resource_group),'[]'::jsonb) into usage_rows from totals t;
  select count(*) into undated from public.usage_attempts a join public.research_jobs j on j.workspace_id=ws and j.id=a.job_id
    where a.workspace_id=ws and a.reserved_at is null and (j.visibility='workspace' or j.owner_id=actor);

  select jsonb_build_object('job_id',id,'created_at',created_at,
    'age_seconds',greatest(0,floor(extract(epoch from statement_timestamp()-created_at)))) into queue_head from public.research_jobs
    where workspace_id=ws and state='queued' and (visibility='workspace' or owner_id=actor) order by created_at,id limit 1;
  select jsonb_build_object('recent',count(*) filter(where presence='Recent heartbeat'),
    'overdue',count(*) filter(where presence='Heartbeat overdue'),'never_connected',count(*) filter(where presence='Never connected'),
    'disabled',count(*) filter(where presence='Disabled')) into workers from public.worker_presence where workspace_id=ws;

  return jsonb_build_object('week_start',monday,'week_end',monday+6,'timezone','Asia/Kolkata',
    'generated_at',statement_timestamp(),'contains_authored_fixtures',(select contains_authored_fixtures from public.workspaces where id=ws),
    'screening',screening,'usage',usage_rows,'undated_resource_attempts',undated,'oldest_queued_job',queue_head,'workers',workers);
end $$;
revoke all on function scout_internal.weekly_operations(uuid,uuid,date) from public,anon,authenticated;
grant execute on function scout_internal.weekly_operations(uuid,uuid,date) to service_role;

alter function public.research_export(uuid,uuid,jsonb) rename to _research_export_v2;
create function public.research_export(p_user_id uuid,p_workspace_id uuid,p_input jsonb) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare result jsonb;
begin
  if p_input->>'kind' is distinct from 'weekly_operations' then
    return public._research_export_v2(p_user_id,p_workspace_id,p_input);
  end if;
  result:=scout_internal.weekly_operations(p_user_id,p_workspace_id,(p_input->>'week_of')::date);
  insert into public.audit_events(workspace_id,actor_user_id,action,subject_type)
    values(p_workspace_id,p_user_id,'research_export','weekly_operations');
  return result;
end $$;
revoke all on function public.research_export(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.research_export(uuid,uuid,jsonb) to service_role;
