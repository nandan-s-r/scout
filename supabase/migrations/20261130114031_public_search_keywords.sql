-- Only manually supplied public search terms may leave the workspace for web search.
create or replace function public._job_payload(j public.research_jobs) returns jsonb
language sql stable security invoker set search_path = '' as $$
  select public._base_job_payload(j) || jsonb_build_object('target_results',r.target_results)
    || case when j.company_context is null then '{}' else jsonb_build_object('company_context', j.company_context) end
    || case when j.kind='discovery' and r.submitted_input ? 'public_search_query'
       then jsonb_build_object('public_search_query',r.submitted_input->'public_search_query') else '{}' end
    from public.research_requests r where r.id=j.request_id and r.workspace_id=j.workspace_id;
$$;

-- A provider's Retry-After window follows its workspace account across worker machines.
alter table public.usage_attempts add column provider_retry_until timestamptz,
  add column provider_request_id text;
create index usage_provider_backoff on public.usage_attempts(workspace_id,provider,provider_retry_until)
  where provider_retry_until is not null;

create or replace function public.worker_reserve_usage(p_worker_id uuid,p_body jsonb) returns jsonb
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
  select max(provider_retry_until) into retry_at from public.usage_attempts
    where workspace_id=j.workspace_id and provider=p_body->>'provider' and provider_retry_until>now();
  if retry_at is not null then
    update public.research_jobs set state='waiting_quota',quota_retry_at=retry_at,
      lease_id=null,lease_expires_at=null,leased_by=null,updated_at=now(),
      outcome_summary='Waiting for the provider retry window' where id=j.id returning * into j;
    insert into public.job_events(workspace_id,job_id,event,detail) values(j.workspace_id,j.id,
      'waiting_quota',jsonb_build_object('provider',p_body->>'provider','retry_at',retry_at));
    return public._envelope(j,jsonb_build_object('kind','reserve_usage','decision','waiting_quota'));
  end if;
  if j.research_cycle_id is not null then perform 1 from public.research_cycles where id=j.research_cycle_id for update; end if;
  budgets := public._budgets(j);
  for item in select value from jsonb_array_elements(items) order by value->>'resource' loop
    res:=item->>'resource'; n:=(item->>'units')::bigint;
    if res not in ('page_fetch','search_call','model_call','input_tokens','output_tokens','total_tokens','browser_seconds')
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

alter function public.worker_commit_batch(uuid,jsonb) rename to _commit_metered_batch;
revoke execute on function public._commit_metered_batch(uuid,jsonb) from service_role;
create function public.worker_commit_batch(p_worker_id uuid,p_body jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare response jsonb := public._commit_metered_batch(p_worker_id,p_body); receipt jsonb;
begin
  if (response->'result'->>'replayed')::boolean then return response; end if;
  for receipt in select value from jsonb_array_elements(p_body->'usage_receipts')
    where value ? 'retry_after_seconds' or value ? 'provider_request_id' loop
    update public.usage_attempts set provider_request_id=left(receipt->>'provider_request_id',128),
      provider_retry_until=case when receipt ? 'retry_after_seconds'
        then now()+make_interval(secs=>greatest(1,(receipt->>'retry_after_seconds')::integer)) end
      where job_id=(p_body->>'job_id')::uuid and attempt_id=(receipt->>'attempt_id')::uuid
        and provider=receipt->>'provider' and resource=receipt->>'resource';
  end loop;
  return response;
end $$;
revoke all on function public.worker_commit_batch(uuid,jsonb) from public,anon,authenticated;
grant execute on function public.worker_commit_batch(uuid,jsonb) to service_role;
