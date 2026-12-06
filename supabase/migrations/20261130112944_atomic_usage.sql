-- One attempt may reserve several resources (e.g. input and output tokens). Each
-- matching window (e.g. daily AND monthly) must have room before the external call.
create table public.usage_attempts (
  workspace_id uuid not null references public.workspaces(id),
  attempt_id uuid not null,
  resource text not null,
  provider text not null,
  job_id uuid not null,
  fence int not null,
  reserved bigint not null check (reserved > 0),
  outcome text not null default 'reserved' check (outcome in ('reserved','unknown','charged','not_charged')),
  settled bigint,
  expires_at timestamptz not null,
  window_ids uuid[] not null,
  primary key(workspace_id, attempt_id, resource),
  foreign key(job_id, workspace_id) references public.research_jobs(id, workspace_id)
);
alter table public.usage_attempts enable row level security;
alter table public.usage_attempts force row level security;
revoke all on public.usage_attempts from public, anon, authenticated;
create index usage_expiry on public.usage_attempts(workspace_id,expires_at) where outcome='reserved';
alter table public.research_jobs add column quota_retry_at timestamptz,
  add column usage_pages int not null default 0, add column usage_searches int not null default 0,
  add column active_ms bigint not null default 0, add column active_since timestamptz;
alter table public.research_cycles add column active_ms bigint not null default 0;
update public.research_cycles set active_ms=active_seconds_used::bigint*1000;
update public.research_jobs set active_since=updated_at where state in ('leased','running');

-- Count only the interval when a worker held a live lease. Accumulate fractions
-- so short heartbeats do not extend a cycle. Expired/offline intervals are free.
create function public._account_active_lease() returns trigger language plpgsql set search_path='' as $$
declare delta bigint := 0;
begin
  if old.state='waiting_quota' and new.cancel_requested and new.state='waiting_quota' then
    new.state:='cancelled'; new.quota_retry_at:=null; new.finished_at:=now();
  end if;
  if old.active_since is not null and old.lease_expires_at is not null then
    delta := greatest(0, floor(extract(epoch from (least(statement_timestamp(),old.lease_expires_at)-old.active_since))*1000))::bigint;
    new.active_ms := old.active_ms+delta;
    if old.research_cycle_id is not null and delta>0 then
      update public.research_cycles set active_ms=active_ms+delta, active_seconds_used=(active_ms+delta)/1000
      where id=old.research_cycle_id;
    end if;
  end if;
  new.active_since := case when new.state in ('leased','running') then statement_timestamp() end;
  return new;
end $$;
create trigger account_active_lease before update on public.research_jobs for each row execute function public._account_active_lease();

create or replace function public._budgets(j public.research_jobs) returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_build_object(
    'run_pages_remaining',greatest(0,(j.limits->>'max_pages')::int-greatest(j.usage_pages,coalesce(c.pages_used,0))),
    'run_searches_remaining',greatest(0,(j.limits->>'max_searches')::int-greatest(j.usage_searches,coalesce(c.searches_used,0))),
    'run_seconds_remaining',greatest(0,(j.limits->>'max_active_seconds')::int-
      ((greatest(j.active_ms,coalesce(c.active_ms,0))+coalesce(greatest(0,extract(epoch from (least(statement_timestamp(),j.lease_expires_at)-j.active_since))*1000),0)) / 1000)::int),
    'month_searches_remaining',coalesce((select min(cap_units-reserved_units-used_units)
      from public.usage_budget_windows where workspace_id=j.workspace_id and resource='search_call'
        and now()>=window_start and now()<window_end),0))
  from (values(1)) anchor(n) left join public.research_cycles c on c.id=j.research_cycle_id;
$$;

create function public.worker_reserve_usage(p_worker_id uuid,p_body jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare
  j public.research_jobs := public._check_lease(p_worker_id,(p_body->>'job_id')::uuid,(p_body->>'lease_id')::uuid,(p_body->>'fence')::int);
  aid uuid := (p_body->>'attempt_id')::uuid; provider_name text := p_body->>'provider';
  items jsonb := p_body->'resources'; item jsonb; res text; n bigint; win public.usage_budget_windows;
  prior public.usage_attempts; wins uuid[]; budgets jsonb; retry_at timestamptz;
  eligible boolean := true; found_window boolean; decision text := 'granted';
begin
  if j.cancel_requested then
    return public._envelope(j,jsonb_build_object('kind','reserve_usage','decision','already_attempted'));
  end if;
  if jsonb_typeof(items) is distinct from 'array' or jsonb_array_length(items) not between 1 and 6
    or (select count(distinct x->>'resource') from jsonb_array_elements(items) x)<>jsonb_array_length(items)
    or nullif(provider_name,'') is null or aid is null then perform public._err('invalid_contract'); end if;
  -- Serialize competing windows/attempts in this small workspace. All operations
  -- lock the job before the advisory lock; expiry does not acquire job locks.
  perform pg_advisory_xact_lock(hashtextextended('quota/'||j.workspace_id,0));
  if exists(select from public.usage_attempts where workspace_id=j.workspace_id and attempt_id=aid) then
    if (select count(*) from public.usage_attempts where workspace_id=j.workspace_id and attempt_id=aid)<>jsonb_array_length(items)
      then perform public._err('idempotency_conflict'); end if;
    for item in select value from jsonb_array_elements(items) loop
      select * into prior from public.usage_attempts where workspace_id=j.workspace_id and attempt_id=aid and resource=item->>'resource';
      if not found or prior.job_id<>j.id or prior.provider<>provider_name or prior.reserved<>(item->>'units')::bigint then
        perform public._err('idempotency_conflict'); end if;
      if prior.fence<>j.fence or prior.outcome<>'reserved' or prior.expires_at<=now() then decision:='already_attempted'; end if;
    end loop;
    return public._envelope(j,jsonb_build_object('kind','reserve_usage','decision',decision));
  end if;
  if j.research_cycle_id is not null then perform 1 from public.research_cycles where id=j.research_cycle_id for update; end if;
  budgets := public._budgets(j);
  for item in select value from jsonb_array_elements(items) order by value->>'resource' loop
    res:=item->>'resource'; n:=(item->>'units')::bigint;
    if res not in ('page_fetch','search_call','input_tokens','output_tokens','total_tokens','browser_seconds')
      or n is null or n not between 1 and 2147483647 then perform public._err('invalid_contract'); end if;
    if (budgets->>'run_seconds_remaining')::int<=0
      or (res='browser_seconds' and n>(budgets->>'run_seconds_remaining')::int)
      or (res='page_fetch' and n>(budgets->>'run_pages_remaining')::int)
      or (res='search_call' and n>(budgets->>'run_searches_remaining')::int) then
      return public._envelope(j,jsonb_build_object('kind','reserve_usage','decision','run_limit'));
    end if;
    found_window:=false;
    for win in select * from public.usage_budget_windows where workspace_id=j.workspace_id and provider=provider_name
      and resource=res and window_start<=now() and window_end>now() order by id for update loop
      found_window:=true;
      if n>win.cap_units-win.used_units-win.reserved_units then
        eligible:=false; retry_at:=greatest(retry_at,win.window_end);
      end if;
    end loop;
    if not found_window and not(provider_name='http' and res='page_fetch') then
      eligible:=false; retry_at:=greatest(retry_at, now()+interval '1 hour');
    end if;
  end loop;
  if not eligible then
    update public.research_jobs set state='waiting_quota', quota_retry_at=retry_at,
      lease_id=null, lease_expires_at=null, leased_by=null,updated_at=now(),
      outcome_summary='Waiting for a free provider budget window' where id=j.id returning * into j;
    insert into public.job_events(workspace_id,job_id,event,detail) values
      (j.workspace_id,j.id,'waiting_quota',jsonb_build_object('provider',provider_name,'retry_at',retry_at));
    return public._envelope(j,jsonb_build_object('kind','reserve_usage','decision','waiting_quota'));
  end if;
  for item in select value from jsonb_array_elements(items) loop
    res:=item->>'resource'; n:=(item->>'units')::bigint;
    select array(select id from public.usage_budget_windows where workspace_id=j.workspace_id and provider=provider_name
      and resource=res and window_start<=now() and window_end>now() order by id) into wins;
    -- Recheck all windows while updating. A new administrative window may have appeared.
    if exists (select from public.usage_budget_windows where id=any(wins) and n>cap_units-used_units-reserved_units) then
      perform public._err('quota_exceeded'); end if;
    insert into public.usage_attempts(workspace_id,attempt_id,resource,provider,job_id,fence,reserved,expires_at,window_ids)
      values(j.workspace_id,aid,res,provider_name,j.id,j.fence,n,j.lease_expires_at,wins);
    insert into public.usage_ledger(budget_window_id,attempt_id,job_id,units,outcome)
      select w,aid,j.id,n,'reserved' from unnest(wins) w;
    update public.usage_budget_windows set reserved_units=reserved_units+n where id=any(wins);
    update public.research_jobs set usage_pages=usage_pages+case when res='page_fetch' then n else 0 end,
      usage_searches=usage_searches+case when res='search_call' then n else 0 end
      where id=j.id returning * into j;
    update public.research_cycles set pages_used=pages_used+case when res='page_fetch' then n else 0 end,
      searches_used=searches_used+case when res='search_call' then n else 0 end where id=j.research_cycle_id;
  end loop;
  return public._envelope(j,jsonb_build_object('kind','reserve_usage','decision','granted'));
end $$;

create function public._settle_usage(a public.usage_attempts, status text, units bigint) returns void
language plpgsql set search_path='' as $$
declare used bigint := case status when 'unknown' then a.reserved when 'charged' then units else 0 end;
begin
  if units not between 0 and a.reserved or status not in ('unknown','charged','not_charged') then
    perform public._err('invalid_contract'); end if;
  if a.outcome not in ('reserved','unknown') then
    if a.outcome<>status or a.settled<>units then perform public._err('idempotency_conflict'); end if;
    return;
  end if;
  update public.usage_budget_windows set reserved_units=reserved_units-case when a.outcome='reserved' then a.reserved else 0 end,
    used_units=used_units-case when a.outcome='unknown' then a.reserved else 0 end+used where id=any(a.window_ids);
  update public.usage_ledger set units=used,outcome=status where budget_window_id=any(a.window_ids) and attempt_id=a.attempt_id;
  update public.usage_attempts set outcome=status,settled=units
    where workspace_id=a.workspace_id and attempt_id=a.attempt_id and resource=a.resource;
end $$;

alter function public.worker_commit_batch(uuid,jsonb) rename to _commit_evidence;
revoke execute on function public._commit_evidence(uuid,jsonb) from service_role;
create function public.worker_commit_batch(p_worker_id uuid,p_body jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare j public.research_jobs := public._check_lease(p_worker_id,(p_body->>'job_id')::uuid,(p_body->>'lease_id')::uuid,(p_body->>'fence')::int);
  u jsonb; a public.usage_attempts; envelope jsonb;
begin
  -- Replay previously committed batches (including ones from before this migration).
  if exists(select from public.job_batches where workspace_id=j.workspace_id and idempotency_key=(p_body->>'idempotency_key')::uuid and job_id<>j.id) then
    perform public._err('idempotency_conflict'); end if;
  envelope:=public._commit_evidence(p_worker_id,p_body-'usage_receipts');
  if (envelope->'result'->>'replayed')::boolean then return envelope; end if;
  for u in select value from jsonb_array_elements(p_body->'usage_receipts') loop
    select * into a from public.usage_attempts where workspace_id=j.workspace_id and job_id=j.id and
      attempt_id=(u->>'attempt_id')::uuid and resource=u->>'resource' and provider=u->>'provider' for update;
    if not found then perform public._err('invalid_contract','Receipt has no matching reservation'); end if;
    perform public._settle_usage(a,u->>'outcome',(u->>'units')::bigint);
  end loop;
  return envelope || jsonb_build_object('budgets',public._budgets(j));
end $$;

alter function public.worker_claim(uuid) rename to _claim_available;
revoke execute on function public._claim_available(uuid) from service_role;
create function public.worker_claim(p_worker_id uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare ws uuid:=public._worker_ws(p_worker_id); a public.usage_attempts; response jsonb;
begin
  update public.research_jobs set state='queued', quota_retry_at=null, updated_at=now()
    where workspace_id=ws and state='waiting_quota' and not cancel_requested and quota_retry_at<=now();
  response:=public._claim_available(p_worker_id);
  -- An expired reservation may have reached its provider. Count the full amount
  -- until the worker can supply a definitive receipt, including after re-lease.
  for a in select * from public.usage_attempts where workspace_id=ws and outcome='reserved' and expires_at<=now()
    order by attempt_id,resource limit 100 for update skip locked loop
    perform public._settle_usage(a,'unknown',a.reserved);
  end loop;
  return response;
end $$;

revoke all on function public._account_active_lease(),public._settle_usage(public.usage_attempts,text,bigint),
 public.worker_reserve_usage(uuid,jsonb),public.worker_claim(uuid),public.worker_commit_batch(uuid,jsonb)
 from public,anon,authenticated;
grant execute on function public.worker_reserve_usage(uuid,jsonb),public.worker_claim(uuid),public.worker_commit_batch(uuid,jsonb) to service_role;
