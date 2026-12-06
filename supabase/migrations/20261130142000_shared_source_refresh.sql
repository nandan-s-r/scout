-- Page and source reservations share one transaction and the quota workspace lock.
-- Attempt records outlive leases and are already private to the control plane.
alter table public.usage_attempts add column http_source_id text,
  add column http_targets text[],
  add column http_reserved_at timestamptz,
  add column http_not_before timestamptz;
-- An outstanding pre-upgrade attempt may already have reached a publisher.
-- With no recorded destination it overlaps any newly named source until expiry + its interval.
update public.usage_attempts set http_targets=array['*'],http_not_before=expires_at
  where provider='http' and resource='page_fetch' and outcome in ('reserved','unknown');
create index usage_attempts_http_targets on public.usage_attempts using gin(http_targets)
  where http_targets is not null;
create index usage_attempts_http_workspace on public.usage_attempts(workspace_id,http_reserved_at)
  where http_targets is not null;

alter function public.worker_reserve_usage(uuid,jsonb) rename to _reserve_provider_resources;
revoke execute on function public._reserve_provider_resources(uuid,jsonb) from service_role;

create function public.worker_reserve_usage(p_worker_id uuid,p_body jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare
  j public.research_jobs; requested text:=p_body->>'source_id'; targets text[]; prior public.usage_attempts;
  aid uuid:=(p_body->>'attempt_id')::uuid; src record; wait_until timestamptz; due timestamptz;
  longest integer:=0; envelope jsonb; decision text; now_at timestamptz;
begin
  if p_body->>'provider' <> 'http' or not(p_body->'resources' @> '[{"resource":"page_fetch"}]'::jsonb) then
    if p_body ? 'source_id' then perform public._err('invalid_contract','Source ID requires an HTTP page request'); end if;
    return public._reserve_provider_resources(p_worker_id,p_body);
  end if;
  if requested is not null and (requested !~ '^[a-z][a-z0-9_]{0,99}$'
    or p_body->'resources' <> '[{"resource":"page_fetch","units":1}]'::jsonb) then
    perform public._err('invalid_contract','Expected one registered source page'); end if;
  j:=public._check_lease(p_worker_id,(p_body->>'job_id')::uuid,(p_body->>'lease_id')::uuid,(p_body->>'fence')::int);
  perform pg_advisory_xact_lock(hashtextextended('quota/'||j.workspace_id,0));
  now_at:=clock_timestamp();
  select * into prior from public.usage_attempts where workspace_id=j.workspace_id and attempt_id=aid and resource='page_fetch';
  if found then
    -- Pre-migration reservations can settle/replay without acquiring a second slot.
    if prior.http_reserved_at is not null and prior.http_source_id is distinct from requested then
      perform public._err('idempotency_conflict','Attempt already bound to another source'); end if;
    return public._reserve_provider_resources(p_worker_id,p_body);
  end if;
  if j.cancel_requested or exists(select from public.usage_attempts where workspace_id=j.workspace_id and attempt_id=aid) then
    return public._reserve_provider_resources(p_worker_id,p_body);
  end if;

  if requested is not null then
    targets:=array[requested];
  elsif j.kind='discovery' then
    -- Earlier clients checkpoint the running listing immediately before every source call.
    select array_agg(split_part(step_key,':',2)) into targets from public.job_steps
      where job_id=j.id and status='running' and step_key ~ '^listing:[a-z][a-z0-9_]*:v1$';
  end if;
  if targets is null then
    -- An old company/site client may not say which of several sources it is
    -- using. Protect every possible target; never infer one from the company name.
    select array_agg(t->>'source_id') into targets from public.discovery_plans d,
      lateral jsonb_array_elements(d.plan->'source_targets') t where d.job_id=j.id;
  end if;
  if targets is null then
    select array_agg(id) into targets from public.sources where workspace_id=j.workspace_id and enabled
      and (j.kind<>'company_research' or source_family='company_site');
  end if;
  -- The oldest installations have no published registry at all. Their unbound
  -- HTTP attempt overlaps every named source until its effective interval passes.
  if requested is null and not exists(select from public.worker_nodes where workspace_id=j.workspace_id
    and status='active' and source_catalog is not null) then
    targets:=null;
  end if;
  if targets is null and (
     exists(select from public.worker_nodes where workspace_id=j.workspace_id and status='active' and source_catalog is not null)
     or (select count(*) from public.worker_nodes where workspace_id=j.workspace_id and status='active')>1) then
    -- With multiple workers and no usable target/interval, an untagged GET cannot be coordinated.
    return public._envelope(j,jsonb_build_object('kind','reserve_usage','decision','run_limit'));
  end if;
  targets:=coalesce(targets,array['*']);
  for src in select t.id,s.enabled,(s.config->>'interval_seconds')::integer as seconds,s.last_attempt_at
    from unnest(targets) t(id) left join public.sources s on s.workspace_id=j.workspace_id and s.id=t.id loop
    if src.id<>'*' and (not coalesce(src.enabled,false) or coalesce(src.seconds,0)<1) then
      decision:=case when requested is null then 'run_limit' else 'source_unavailable' end;
      return public._envelope(j,jsonb_build_object('kind','reserve_usage','decision',decision));
    end if;
    longest:=greatest(longest, coalesce(src.seconds,0));
    due:=src.last_attempt_at+make_interval(secs=>src.seconds);
    select greatest(due,max(greatest(a.http_not_before,
      coalesce(a.http_reserved_at,least(a.expires_at,now_at))+make_interval(secs=>src.seconds),
      case when a.outcome='reserved' then a.expires_at end))) into due
      from public.usage_attempts a where a.workspace_id=j.workspace_id and a.http_targets is not null
        and ((src.id<>'*' and a.http_targets && array[src.id,'*'])
          -- A single registry-less legacy worker still respects all known publisher holds.
          or (src.id='*' and (a.http_targets<>array['*'] or a.http_reserved_at is null)));
    wait_until:=greatest(wait_until,due);
  end loop;
  if wait_until>now_at then
    return public._envelope(j,case when requested is null then jsonb_build_object('kind','reserve_usage','decision','run_limit')
      else jsonb_build_object('kind','reserve_usage','decision','source_cooldown','retry_at',wait_until) end);
  end if;
  envelope:=public._reserve_provider_resources(p_worker_id,p_body);
  if envelope->'result'->>'decision'='granted' then
    update public.usage_attempts set http_source_id=requested,http_targets=targets,http_reserved_at=now_at,
      http_not_before=now_at+make_interval(secs=>longest)
      where workspace_id=j.workspace_id and attempt_id=aid and resource='page_fetch';
  end if;
  return envelope;
end $$;

alter function public.worker_commit_batch(uuid,jsonb) rename to _commit_before_shared_refresh;
revoke execute on function public._commit_before_shared_refresh(uuid,jsonb) from service_role;
create function public.worker_commit_batch(p_worker_id uuid,p_body jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare envelope jsonb:=public._commit_before_shared_refresh(p_worker_id,p_body); r jsonb;
begin
  if (envelope->'result'->>'replayed')::boolean then return envelope; end if;
  for r in select value from jsonb_array_elements(p_body->'usage_receipts') where value ? 'source_not_before' loop
    if r->>'resource'<>'page_fetch' or r->>'provider'<>'http' then perform public._err('invalid_contract'); end if;
    update public.usage_attempts set http_not_before=greatest(http_not_before,(r->>'source_not_before')::timestamptz)
      where job_id=(p_body->>'job_id')::uuid and attempt_id=(r->>'attempt_id')::uuid and resource='page_fetch'
        and http_targets is not null;
  end loop;
  return envelope;
end $$;
revoke all on function public.worker_commit_batch(uuid,jsonb),public.worker_reserve_usage(uuid,jsonb) from public,anon,authenticated;
grant execute on function public.worker_commit_batch(uuid,jsonb),public.worker_reserve_usage(uuid,jsonb) to service_role;
