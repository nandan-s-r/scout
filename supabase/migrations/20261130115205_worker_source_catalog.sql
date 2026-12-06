-- Scoped workers report effective policy on startup and changes. Source observations
-- retain their own timestamps independently of the catalog publication time.
alter table public.worker_nodes add column source_catalog jsonb;
alter table public.sources add column readiness text generated always as
  (coalesce(config->>'readiness','unreported')) stored;
alter table public.sources add column permitted_retention text generated always as
  (coalesce(config->>'permitted_retention','unresolved')) stored;

create function public._refresh_workspace_catalog() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if new.source_catalog is not distinct from old.source_catalog and new.status=old.status then return new; end if;
  perform 1 from public.workspaces where id=new.workspace_id for update;
  with entries as (
    select w.id as worker_id,e.value as item from public.worker_nodes w
      cross join lateral jsonb_array_elements(w.source_catalog) e
      where w.workspace_id=new.workspace_id and w.status='active'
  ), reports as (
    select item->>'id' as source_id,(jsonb_agg(item order by worker_id)->0) as first_report,
      count(distinct item)>1 as conflict,count(*) as reporters from entries group by item->>'id'
  )
  insert into public.sources(workspace_id,id,url,source_family,access_method,enabled,robots_decision,terms_notes,config)
    select new.workspace_id,source_id,
      case when conflict then '' else first_report->>'origin' end,
      case when conflict then 'other' else first_report->>'family' end,'http_text',
      not conflict and first_report->>'readiness'='ready' and first_report->>'terms'='allowed' and first_report->>'robots'='allowed',
      case when conflict then 'unresolved' else first_report->>'robots' end,
      case when not conflict and first_report->>'origin'<>'' then 'Publisher: '||(first_report->>'origin') end,
      jsonb_build_object('reported_workers',reporters,
        'terms_decision',case when conflict then 'unresolved' else first_report->>'terms' end,
        'permitted_retention',case when conflict or first_report->>'terms'<>'allowed' then 'unresolved' else first_report->>'retention' end,
        'readiness',case when conflict then 'policy_conflict' else first_report->>'readiness' end,
        'interval_seconds',case when not conflict then first_report->'interval_seconds' end)
      from reports
    on conflict(workspace_id,id) do update set url=excluded.url,source_family=excluded.source_family,
      access_method=excluded.access_method,enabled=excluded.enabled,robots_decision=excluded.robots_decision,
      terms_notes=excluded.terms_notes,config=excluded.config;

  update public.sources s set enabled=false,robots_decision='unresolved',
    config=jsonb_build_object('reported_workers',0,'readiness','removed','terms_decision','unresolved','permitted_retention','unresolved')
    where s.workspace_id=new.workspace_id and (s.config->>'reported_workers')::bigint>0 and not exists (
      select from public.worker_nodes w cross join lateral jsonb_array_elements(w.source_catalog) item
        where w.workspace_id=s.workspace_id and w.status='active' and item->>'id'=s.id);
  return new;
end $$;
revoke all on function public._refresh_workspace_catalog() from public,anon,authenticated;
create trigger refresh_worker_source_catalog after update of source_catalog,status on public.worker_nodes
for each row execute function public._refresh_workspace_catalog();

create function public.worker_claim_with_sources(p_worker_id uuid,p_sources jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare ws uuid:=public._worker_ws(p_worker_id);
begin
  if jsonb_typeof(p_sources) is distinct from 'array' or jsonb_array_length(p_sources)>256 then
    perform public._err('invalid_contract','Invalid source catalog length'); end if;
  if (select count(distinct s->>'id') from jsonb_array_elements(p_sources) s)<>jsonb_array_length(p_sources) then
    perform public._err('invalid_contract','Duplicate or missing source ID'); end if;
  if exists(select from jsonb_array_elements(p_sources) item where
      (item - array['id','origin','family','terms','robots','retention','readiness','interval_seconds'])<>'{}'::jsonb
      or item->>'id' !~ '^[a-z][a-z0-9_]{0,99}$' or item->>'family'='founder_provided'
      or item->>'origin' !~ '^(https?://[a-z0-9.-]+)?$' or length(item->>'origin')>260) then
    perform public._err('invalid_contract','Source catalog contains private or unsupported metadata'); end if;
  perform 1 from public.workspaces where id=ws for update;
  update public.worker_nodes set source_catalog=p_sources where id=p_worker_id and workspace_id=ws
    and source_catalog is distinct from p_sources;
  return public.worker_claim(p_worker_id);
end $$;
revoke all on function public.worker_claim_with_sources(uuid,jsonb) from public,anon,authenticated;
grant execute on function public.worker_claim_with_sources(uuid,jsonb) to service_role;

create function public._note_source_observation() returns trigger
language plpgsql security definer set search_path='' as $$
declare error_code text;
begin
  if new.from_cache or new.source_family='founder_provided' then return new; end if;
  error_code:=case when new.fetch_status<>'ok' then new.fetch_status
    when new.extraction_status<>'extracted' then new.extraction_status end;
  insert into public.sources(workspace_id,id,url,source_family,access_method,last_attempt_at,last_success_at,error_state)
    values(new.workspace_id,new.source_id,'',new.source_family,'http_text',new.retrieved_at,
      case when error_code is null then new.retrieved_at end,error_code)
    on conflict(workspace_id,id) do update set
      error_state=case when excluded.last_attempt_at>=coalesce(public.sources.last_attempt_at,'-infinity') then excluded.error_state else public.sources.error_state end,
      last_attempt_at=greatest(public.sources.last_attempt_at,excluded.last_attempt_at),
      last_success_at=greatest(public.sources.last_success_at,excluded.last_success_at);
  return new;
end $$;
revoke all on function public._note_source_observation() from public,anon,authenticated;
create trigger note_source_observation after insert on public.source_snapshots
for each row execute function public._note_source_observation();

-- Recover source freshness for successful historical runs before the first worker sync.
with historical as (
 select distinct on(workspace_id,source_id) workspace_id,source_id,source_family,retrieved_at,
   max(retrieved_at) filter(where fetch_status='ok' and extraction_status='extracted')
     over(partition by workspace_id,source_id) as last_success,
   case when fetch_status<>'ok' then fetch_status when extraction_status<>'extracted' then extraction_status end as error_code
   from public.source_snapshots where not from_cache and source_family<>'founder_provided' order by workspace_id,source_id,retrieved_at desc,id
)
insert into public.sources(workspace_id,id,url,source_family,access_method,last_attempt_at,last_success_at,error_state)
 select workspace_id,source_id,'',source_family,'http_text',retrieved_at,last_success,error_code from historical
 on conflict(workspace_id,id) do update set
   error_state=case when excluded.last_attempt_at>=coalesce(public.sources.last_attempt_at,'-infinity') then excluded.error_state else public.sources.error_state end,
   last_attempt_at=greatest(public.sources.last_attempt_at,excluded.last_attempt_at),
   last_success_at=greatest(public.sources.last_success_at,excluded.last_success_at);
