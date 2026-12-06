-- User-facing RPCs (plan sections 7, 13). Service-role only: Edge Functions verify the user's JWT,
-- pass the user id, and these functions re-check ACTIVE membership + role from the table.

create or replace function public._member_role(p_user_id uuid, p_ws uuid) returns text
language sql stable security definer set search_path = '' as $$
  select role from public.workspace_members where user_id = p_user_id and workspace_id = p_ws and status = 'active'
$$;

-- R1 starting limits (plan sec 7/9). Tunable, not measured optima.
create or replace function public._limits_for(p_kind text, p_depth text) returns jsonb language sql immutable as $$
  select jsonb_build_object('max_fetch_bytes', 3145728, 'max_extracted_chars', 120000,
                            'fetch_timeout_seconds', 20, 'max_redirects', 3)
      || case
           when p_kind = 'discovery' then jsonb_build_object('max_searches', 6, 'max_pages', 30, 'max_active_seconds', 1200)
           when p_depth = 'quick_screen' then jsonb_build_object('max_searches', 2, 'max_pages', 6, 'max_active_seconds', 360)
           else jsonb_build_object('max_searches', 5, 'max_pages', 20, 'max_active_seconds', 1200)
         end
$$;

create or replace function public.submit_research(p_user_id uuid, p_workspace_id uuid, p_request jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  role text := public._member_role(p_user_id, p_workspace_id);
  mv uuid; req public.research_requests; existing uuid; cyc uuid; jid uuid;
  rtype text := p_request->>'request_type'; dep text := p_request->>'depth'; co uuid := (p_request->>'company_id')::uuid;
  kind text;
begin
  if role is null or role not in ('admin','analyst') then perform public._err('forbidden', 'viewers cannot submit research'); end if;
  if rtype not in ('live_discovery','company_research') then
    perform public._err('invalid_contract', 'stored_filter is a read, not a research job');
  end if;
  if dep not in ('quick_screen','researched_profile') then perform public._err('invalid_contract', 'depth not available in R1'); end if;

  select id into mv from public.mandate_versions where workspace_id = p_workspace_id and is_current;
  if mv is null then perform public._err('unavailable', 'no current mandate configured'); end if;

  -- Idempotent submit
  select r.id into existing from public.research_requests r
   where r.workspace_id = p_workspace_id and r.author_id = p_user_id and r.idempotency_key = (p_request->>'idempotency_key')::uuid;
  if existing is not null then
    select id into jid from public.research_jobs where request_id = existing and parent_job_id is null order by created_at limit 1;
    return jsonb_build_object('request_id', existing, 'job_id', jid, 'replayed', true);
  end if;

  if rtype = 'company_research' then
    if co is null or not exists (select 1 from public.companies where id = co and workspace_id = p_workspace_id) then
      perform public._err('not_found', 'company not in workspace');
    end if;
    -- Reuse the company's cycle so repeated submissions cannot reset caps (plan sec 7).
    select id into cyc from public.research_cycles where company_id = co and workspace_id = p_workspace_id
     order by created_at desc limit 1;
    if cyc is null then
      insert into public.research_cycles (workspace_id, company_id, depth, opened_by, reason)
      values (p_workspace_id, co, dep, p_user_id, 'first research') returning id into cyc;
    elsif dep = 'researched_profile' then
      update public.research_cycles set depth = 'researched_profile' where id = cyc;
    end if;
    if exists (select 1 from public.research_jobs where research_cycle_id = cyc and state in ('queued','leased','running')) then
      perform public._err('idempotency_conflict', 'research already active for this company');
    end if;
  end if;

  insert into public.research_requests (workspace_id, author_id, request_type, depth, query, sector, subtheme, stages,
      target_results, company_id, mandate_version_id, idempotency_key)
  values (p_workspace_id, p_user_id, rtype, dep, p_request->>'query', p_request->>'sector', p_request->>'subtheme',
      coalesce((select array_agg(x) from jsonb_array_elements_text(p_request->'stages') x), '{}'),
      coalesce((p_request->>'target_results')::int, 25), co, mv, (p_request->>'idempotency_key')::uuid)
  returning * into req;

  kind := case when rtype = 'live_discovery' then 'discovery' else 'company_research' end;
  insert into public.research_jobs (workspace_id, request_id, kind, depth, company_id, research_cycle_id, limits, owner_id)
  values (p_workspace_id, req.id, kind, dep, co, cyc, public._limits_for(kind, dep), p_user_id)
  returning id into jid;

  insert into public.audit_events (workspace_id, actor_user_id, action, subject_type, subject_id)
  values (p_workspace_id, p_user_id, 'research_submitted', 'research_job', jid);
  return jsonb_build_object('request_id', req.id, 'job_id', jid, 'replayed', false);
end $$;

create or replace function public.cancel_research(p_user_id uuid, p_job_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare j public.research_jobs; role text; author uuid;
begin
  select * into j from public.research_jobs where id = p_job_id for update;
  if not found then perform public._err('not_found'); end if;
  role := public._member_role(p_user_id, j.workspace_id);
  select author_id into author from public.research_requests where id = j.request_id;
  if role is null or not (role = 'admin' or (role = 'analyst' and author = p_user_id)) then
    perform public._err('forbidden');
  end if;
  if j.state in ('completed','partial','failed','cancelled') then
    return jsonb_build_object('job_id', j.id, 'state', j.state);
  end if;
  -- Cascade to descendants. Queued jobs cancel immediately; leased ones are flagged and the worker stops.
  with recursive tree as (
    select id from public.research_jobs where id = p_job_id
    union all select c.id from public.research_jobs c join tree t on c.parent_job_id = t.id)
  update public.research_jobs x
     set cancel_requested = true,
         state = case when x.state = 'queued' then 'cancelled' else x.state end,
         finished_at = case when x.state = 'queued' then now() else x.finished_at end,
         updated_at = now()
   where x.id in (select id from tree) and x.state not in ('completed','partial','failed','cancelled');
  insert into public.audit_events (workspace_id, actor_user_id, action, subject_type, subject_id)
  values (j.workspace_id, p_user_id, 'research_cancel_requested', 'research_job', j.id);
  select * into j from public.research_jobs where id = p_job_id;
  return jsonb_build_object('job_id', j.id, 'state', j.state, 'cancel_requested', true);
end $$;

-- Admin: register a worker and store ONLY the token hash (token itself is shown once by the Edge Function).
create or replace function public.admin_register_worker(p_user_id uuid, p_workspace_id uuid, p_name text, p_token_hash text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare wid uuid;
begin
  if public._member_role(p_user_id, p_workspace_id) is distinct from 'admin' then perform public._err('forbidden'); end if;
  insert into public.worker_nodes (workspace_id, name) values (p_workspace_id, p_name) returning id into wid;
  insert into public.worker_tokens (worker_id, workspace_id, token_hash) values (wid, p_workspace_id, p_token_hash);
  insert into public.audit_events (workspace_id, actor_user_id, action, subject_type, subject_id)
  values (p_workspace_id, p_user_id, 'worker_registered', 'worker', wid);
  return jsonb_build_object('worker_id', wid);
end $$;

create or replace function public.admin_rotate_worker_token(p_user_id uuid, p_worker_id uuid, p_token_hash text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare ws uuid;
begin
  select workspace_id into ws from public.worker_nodes where id = p_worker_id;
  if ws is null or public._member_role(p_user_id, ws) is distinct from 'admin' then perform public._err('forbidden'); end if;
  update public.worker_tokens set revoked_at = now() where worker_id = p_worker_id and revoked_at is null;
  insert into public.worker_tokens (worker_id, workspace_id, token_hash) values (p_worker_id, ws, p_token_hash);
  insert into public.audit_events (workspace_id, actor_user_id, action, subject_type, subject_id)
  values (ws, p_user_id, 'worker_token_rotated', 'worker', p_worker_id);
  return jsonb_build_object('worker_id', p_worker_id);
end $$;

create or replace function public.admin_set_member(p_user_id uuid, p_workspace_id uuid, p_member_id uuid, p_role text, p_status text)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if public._member_role(p_user_id, p_workspace_id) is distinct from 'admin' then perform public._err('forbidden'); end if;
  if p_role not in ('admin','analyst','viewer') or p_status not in ('active','revoked') then perform public._err('invalid_contract'); end if;
  if p_member_id = p_user_id and p_status = 'revoked' then perform public._err('invalid_contract', 'cannot revoke yourself'); end if;
  insert into public.workspace_members (workspace_id, user_id, role, status)
  values (p_workspace_id, p_member_id, p_role, p_status)
  on conflict (workspace_id, user_id) do update set role = excluded.role, status = excluded.status,
     revoked_at = case when excluded.status = 'revoked' then now() else null end;
  insert into public.audit_events (workspace_id, actor_user_id, action, subject_type, subject_id, detail)
  values (p_workspace_id, p_user_id, 'member_set', 'user', p_member_id, jsonb_build_object('role', p_role, 'status', p_status));
  return jsonb_build_object('user_id', p_member_id, 'role', p_role, 'status', p_status);
end $$;

do $$
declare f text;
begin
  foreach f in array array['public._member_role(uuid,uuid)', 'public._limits_for(text,text)',
    'public.submit_research(uuid,uuid,jsonb)', 'public.cancel_research(uuid,uuid)',
    'public.admin_register_worker(uuid,uuid,text,text)', 'public.admin_rotate_worker_token(uuid,uuid,text)',
    'public.admin_set_member(uuid,uuid,uuid,text,text)']
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
end $$;
