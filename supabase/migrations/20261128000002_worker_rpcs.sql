-- Worker queue RPCs (plan sections 12, 13). Service-role only: the worker-control Edge Function
-- authenticates the worker token, then calls these with the resolved worker id.
-- Errors are raised with MESSAGE = contract error code (stale_lease, cancelled, idempotency_conflict,
-- invalid_contract, forbidden, not_found); the Edge Function maps them to HTTP status codes.

create or replace function public._err(code text, detail text default null)
returns void language plpgsql as $$
begin
  raise exception using errcode = 'P0001', message = code, detail = coalesce(detail, code);
end $$;

create or replace function public._lease_ttl() returns interval language sql immutable as $$ select interval '5 minutes' $$;

-- ------------------------------------------------------------ auth
create or replace function public.worker_authenticate(p_token_hash text)
returns table (worker_id uuid, workspace_id uuid)
language sql stable security definer set search_path = '' as $$
  select w.id, w.workspace_id
  from public.worker_tokens t join public.worker_nodes w on w.id = t.worker_id
  where t.token_hash = p_token_hash and t.revoked_at is null and w.status = 'active'
    and t.workspace_id = w.workspace_id;
$$;

-- ------------------------------------------------------------ helpers
create or replace function public._worker_ws(p_worker_id uuid) returns uuid
language plpgsql stable security definer set search_path = '' as $$
declare ws uuid;
begin
  select workspace_id into ws from public.worker_nodes where id = p_worker_id and status = 'active';
  if ws is null then perform public._err('invalid_credential'); end if;
  return ws;
end $$;

-- Locks the job row and verifies the caller holds the CURRENT lease (server time decides expiry).
create or replace function public._check_lease(p_worker_id uuid, p_job_id uuid, p_lease_id uuid, p_fence int,
                                               p_allow_cancelled boolean default false)
returns public.research_jobs
language plpgsql security definer set search_path = '' as $$
declare j public.research_jobs; ws uuid := public._worker_ws(p_worker_id);
begin
  select * into j from public.research_jobs where id = p_job_id for update;
  if not found or j.workspace_id <> ws then perform public._err('not_found'); end if;
  if j.leased_by is distinct from p_worker_id or j.lease_id is distinct from p_lease_id or j.fence <> p_fence
     or j.lease_expires_at is null or j.lease_expires_at <= now()
     or j.state not in ('leased','running') then
    perform public._err('stale_lease');
  end if;
  if j.cancel_acknowledged and not p_allow_cancelled then perform public._err('cancelled'); end if;
  return j;
end $$;

create or replace function public._budgets(j public.research_jobs) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare c public.research_cycles; month_left bigint;
begin
  select * into c from public.research_cycles where id = j.research_cycle_id;
  select coalesce(sum(cap_units - reserved_units - used_units), 0) into month_left
    from public.usage_budget_windows
    where workspace_id = j.workspace_id and resource = 'search_call' and now() >= window_start and now() < window_end;
  return jsonb_build_object(
    'run_searches_remaining', (j.limits->>'max_searches')::int - coalesce(c.searches_used, 0),
    'run_pages_remaining', (j.limits->>'max_pages')::int - coalesce(c.pages_used, 0),
    'run_seconds_remaining', (j.limits->>'max_active_seconds')::int - coalesce(c.active_seconds_used, 0),
    'month_searches_remaining', month_left);
end $$;

create or replace function public._job_payload(j public.research_jobs) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'job_id', j.id, 'parent_job_id', j.parent_job_id, 'kind', j.kind, 'state', j.state,
    'workspace_id', j.workspace_id, 'request_id', j.request_id, 'company_id', j.company_id,
    'research_cycle_id', j.research_cycle_id, 'depth', j.depth,
    'query', r.query, 'sector', r.sector, 'subtheme', r.subtheme, 'stages', to_jsonb(r.stages),
    'mandate', jsonb_build_object('mandate_version_id', m.id, 'geography', m.geography,
                                  'max_incorporation_age_years', m.max_incorporation_age_years,
                                  'research_as_of', to_char(r.created_at at time zone 'Asia/Kolkata', 'YYYY-MM-DD')),
    'limits', j.limits,
    'completed_steps', coalesce((select jsonb_agg(jsonb_build_object(
        'step_key', s.step_key, 'status', s.status, 'input_hash', s.input_hash, 'policy_version', s.policy_version,
        'schema_version', s.schema_version, 'output_hash', s.output_hash, 'output_refs', to_jsonb(s.output_refs))
        order by s.updated_at)
      from public.job_steps s where s.job_id = j.id and s.status = 'completed'), '[]'::jsonb))
  from public.research_requests r join public.mandate_versions m on m.id = r.mandate_version_id
  where r.id = j.request_id;
$$;

create or replace function public._envelope(j public.research_jobs, result jsonb) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('lease_expires_at', j.lease_expires_at, 'cancel_requested', j.cancel_requested,
                            'budgets', public._budgets(j), 'result', result);
$$;

-- ------------------------------------------------------------ claim
create or replace function public.worker_claim(p_worker_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare ws uuid := public._worker_ws(p_worker_id); j public.research_jobs;
begin
  update public.worker_nodes set last_heartbeat_at = now() where id = p_worker_id;

  -- One active company job per worker (plan sec 9).
  if exists (select 1 from public.research_jobs where leased_by = p_worker_id
             and state in ('leased','running') and lease_expires_at > now()) then
    return jsonb_build_object('lease_expires_at', null, 'cancel_requested', false, 'budgets', null,
      'result', jsonb_build_object('kind','claim','job', null, 'poll_after_seconds', 60));
  end if;

  select * into j from public.research_jobs
   where workspace_id = ws and not cancel_requested and kind <> 'draft'
     and (state = 'queued' or (state in ('leased','running') and lease_expires_at <= now()))
   order by created_at
   for update skip locked
   limit 1;

  if not found then
    return jsonb_build_object('lease_expires_at', null, 'cancel_requested', false, 'budgets', null,
      'result', jsonb_build_object('kind','claim','job', null, 'poll_after_seconds', 30));
  end if;

  update public.research_jobs
     set lease_id = gen_random_uuid(), fence = fence + 1, lease_expires_at = now() + public._lease_ttl(),
         leased_by = p_worker_id, state = 'leased', attempts = attempts + 1, updated_at = now()
   where id = j.id returning * into j;

  insert into public.job_events (workspace_id, job_id, event, detail)
  values (j.workspace_id, j.id, 'claimed', jsonb_build_object('fence', j.fence, 'attempt', j.attempts));

  return public._envelope(j, jsonb_build_object('kind','claim','job',
           jsonb_build_object('lease_id', j.lease_id, 'fence', j.fence, 'job', public._job_payload(j))));
end $$;

-- ------------------------------------------------------------ heartbeat
create or replace function public.worker_heartbeat(p_worker_id uuid, p_job_id uuid, p_lease_id uuid, p_fence int,
                                                   p_progress jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare j public.research_jobs := public._check_lease(p_worker_id, p_job_id, p_lease_id, p_fence, true);
begin
  update public.research_jobs
     set lease_expires_at = now() + public._lease_ttl(), state = 'running', updated_at = now(),
         cancel_acknowledged = cancel_acknowledged or cancel_requested
   where id = j.id returning * into j;
  update public.worker_nodes set last_heartbeat_at = now() where id = p_worker_id;
  return public._envelope(j, jsonb_build_object('kind','heartbeat'));
end $$;

-- ------------------------------------------------------------ checkpoint
create or replace function public.worker_checkpoint(p_worker_id uuid, p_job_id uuid, p_lease_id uuid, p_fence int,
                                                    p_step jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare j public.research_jobs := public._check_lease(p_worker_id, p_job_id, p_lease_id, p_fence);
begin
  insert into public.job_steps (workspace_id, job_id, step_key, status, input_hash, policy_version, schema_version,
                                output_hash, output_refs, updated_at)
  values (j.workspace_id, j.id, p_step->>'step_key', p_step->>'status', p_step->>'input_hash',
          p_step->>'policy_version', p_step->>'schema_version', p_step->>'output_hash',
          coalesce((select array_agg(x::uuid) from jsonb_array_elements_text(p_step->'output_refs') x), '{}'), now())
  on conflict (job_id, step_key) do update
     set status = excluded.status, input_hash = excluded.input_hash, policy_version = excluded.policy_version,
         schema_version = excluded.schema_version, output_hash = excluded.output_hash,
         output_refs = excluded.output_refs, updated_at = now();
  update public.research_jobs set lease_expires_at = now() + public._lease_ttl(), state = 'running', updated_at = now()
   where id = j.id returning * into j;
  return public._envelope(j, jsonb_build_object('kind','checkpoint'));
end $$;

-- ------------------------------------------------------------ commit_batch
create or replace function public._norm_ws(t text) returns text language sql immutable as $$
  select btrim(regexp_replace(coalesce(t, ''), '\s+', ' ', 'g'))
$$;

create or replace function public.worker_commit_batch(p_worker_id uuid, p_body jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  j public.research_jobs := public._check_lease(p_worker_id, (p_body->>'job_id')::uuid,
                                               (p_body->>'lease_id')::uuid, (p_body->>'fence')::int);
  ikey uuid := (p_body->>'idempotency_key')::uuid;
  prior public.job_batches;
  commit_id uuid := gen_random_uuid();
  s jsonb; c jsonb; sup jsonb; q jsonb; u jsonb;
  tmp jsonb := '{}'::jsonb;         -- tmp ref -> uuid
  subj uuid; ref text; ttype text; nm text;
  claim_id uuid; ok boolean; why text; why_code text; grounded_by text; snap_excerpt text;
  accepted jsonb := '[]'::jsonb; rejected jsonb := '[]'::jsonb; snap_ids jsonb := '[]'::jsonb;
  allowed_snaps uuid[] := '{}';
  win uuid; result jsonb; inserted int;
begin
  -- Idempotency: same key + same hash -> replay; different hash -> conflict.
  select * into prior from public.job_batches where workspace_id = j.workspace_id and idempotency_key = ikey;
  if found then
    if prior.output_hash = p_body->>'output_hash' then
      return public._envelope(j, prior.result || jsonb_build_object('replayed', true));
    end if;
    perform public._err('idempotency_conflict');
  end if;

  if jsonb_array_length(coalesce(p_body->'candidate_claims', '[]')) > 50 then perform public._err('invalid_contract', 'max 50 claims'); end if;

  -- Snapshots: each real fetch is its own row; ids are worker-generated.
  for s in select * from jsonb_array_elements(coalesce(p_body->'snapshots', '[]')) loop
    if exists (select 1 from public.source_snapshots x where x.id = (s->>'snapshot_id')::uuid and x.workspace_id <> j.workspace_id) then
      perform public._err('forbidden', 'snapshot id belongs to another workspace');
    end if;
    insert into public.source_snapshots (id, workspace_id, source_id, canonical_url, final_url, fetch_status, http_status,
        content_type, content_hash, byte_length, extracted_chars, retrieved_at, published_at, source_family,
        parser_version, from_cache, excerpt, extraction_status, job_id, commit_id)
    values ((s->>'snapshot_id')::uuid, j.workspace_id, s->>'source_id', s->>'canonical_url', s->>'final_url',
        s->>'fetch_status', (s->>'http_status')::int, s->>'content_type', s->>'content_hash', (s->>'byte_length')::int,
        (s->>'extracted_chars')::int, (s->>'retrieved_at')::timestamptz, (s->>'published_at')::timestamptz,
        s->>'source_family', s->>'parser_version', coalesce((s->>'from_cache')::boolean, false), s->>'excerpt',
        coalesce(s->>'extraction_status', 'not_extracted'), j.id, commit_id)
    on conflict (id) do nothing;
    allowed_snaps := allowed_snaps || (s->>'snapshot_id')::uuid;
    snap_ids := snap_ids || to_jsonb(s->>'snapshot_id');
  end loop;
  for s in select * from jsonb_array_elements(coalesce(p_body->'snapshot_refs', '[]')) loop
    if exists (select 1 from public.source_snapshots x where x.id = (s#>>'{}')::uuid and x.workspace_id = j.workspace_id) then
      allowed_snaps := allowed_snaps || (s#>>'{}')::uuid;
    end if;
  end loop;

  -- Claims
  for c in select * from jsonb_array_elements(coalesce(p_body->'candidate_claims', '[]')) loop
    ok := true; why := null; why_code := null; grounded_by := 'worker';
    ttype := c->>'subject_type'; ref := c->>'subject_ref';

    if (c->>'status') not in ('candidate','schema_validated','excerpt_grounded') then
      ok := false; why_code := 'forbidden_status'; why := 'workers cannot set ' || (c->>'status');
    end if;

    -- Resolve subject: tmp ref -> new row; uuid -> must exist in this workspace (allowlisted type lookup).
    if ok then
      if ref like 'tmp:%' then
        subj := (tmp->>ref)::uuid;
        if subj is null then
          if ttype = 'company' then
            select x.value->'value'->>'text' into nm from jsonb_array_elements(p_body->'candidate_claims') x
             where x.value->>'subject_ref' = ref and x.value->>'field_path' = 'name' and x.value->'value'->>'kind' = 'text' limit 1;
            insert into public.companies (workspace_id, display_name) values (j.workspace_id, coalesce(nm, 'Unnamed candidate')) returning id into subj;
          elsif ttype = 'person' then
            select x.value->'value'->>'text' into nm from jsonb_array_elements(p_body->'candidate_claims') x
             where x.value->>'subject_ref' = ref and x.value->>'field_path' = 'name' and x.value->'value'->>'kind' = 'text' limit 1;
            insert into public.people (workspace_id, display_name) values (j.workspace_id, coalesce(nm, 'Unnamed person')) returning id into subj;
          elsif ttype = 'funding_event' then
            insert into public.funding_events (workspace_id, company_id) values (j.workspace_id, j.company_id) returning id into subj;
          else
            ok := false; why_code := 'unknown_subject'; why := 'tmp refs not supported for ' || ttype;
          end if;
          if subj is not null then tmp := tmp || jsonb_build_object(ref, subj); end if;
        end if;
      else
        begin subj := ref::uuid; exception when others then subj := null; end;
        if subj is null or not (
             (ttype = 'company' and exists (select 1 from public.companies where id = subj and workspace_id = j.workspace_id))
          or (ttype = 'person' and exists (select 1 from public.people where id = subj and workspace_id = j.workspace_id))
          or (ttype = 'legal_entity' and exists (select 1 from public.legal_entities where id = subj and workspace_id = j.workspace_id))
          or (ttype = 'company_person_role' and exists (select 1 from public.company_person_roles where id = subj and workspace_id = j.workspace_id))
          or (ttype = 'funding_event' and exists (select 1 from public.funding_events where id = subj and workspace_id = j.workspace_id))) then
          ok := false; why_code := 'unknown_subject'; why := 'subject not found in workspace';
        end if;
      end if;
    end if;

    -- Support must cite a snapshot in this batch or an existing one in this workspace.
    if ok then
      for sup in select * from jsonb_array_elements(c->'support') loop
        if not ((sup->>'snapshot_id')::uuid = any(allowed_snaps)) then
          ok := false; why_code := 'quote_not_in_snapshot'; why := 'support cites unknown snapshot'; exit;
        end if;
        select excerpt into snap_excerpt from public.source_snapshots where id = (sup->>'snapshot_id')::uuid;
        if snap_excerpt is not null and position(public._norm_ws(sup->>'quote') in public._norm_ws(snap_excerpt)) > 0 then
          grounded_by := 'server';
        end if;
      end loop;
    end if;

    if ok then
      insert into public.claims (workspace_id, subject_type, subject_id, field_path, value, status, source_role,
          origin_family, valid_from, event_date, extractor_version, model_version, prompt_version,
          grounding_checked_by, job_id, commit_id, claim_key)
      values (j.workspace_id, ttype, subj, c->>'field_path', c->'value', c->>'status', c->>'source_role',
          c->>'origin_family', (c->>'valid_from')::date, (c->>'event_date')::date, c->>'extractor_version',
          c->>'model_version', c->>'prompt_version', grounded_by, j.id, commit_id, c->>'claim_key')
      returning id into claim_id;
      for sup in select * from jsonb_array_elements(c->'support') loop
        insert into public.claim_support (workspace_id, claim_id, snapshot_id, quote, start_offset, end_offset, normalisation)
        values (j.workspace_id, claim_id, (sup->>'snapshot_id')::uuid, sup->>'quote', (sup->>'start_offset')::int,
                (sup->>'end_offset')::int, coalesce(sup->>'normalisation', 'collapse_whitespace_v1'));
      end loop;
      accepted := accepted || jsonb_build_object('claim_key', c->>'claim_key', 'claim_id', claim_id);
    else
      rejected := rejected || jsonb_build_object('claim_key', c->>'claim_key', 'code', why_code, 'message', why);
    end if;
  end loop;

  -- Qualification assessments (company subjects only)
  for q in select * from jsonb_array_elements(coalesce(p_body->'qualification_assessments', '[]')) loop
    ref := q->>'subject_ref';
    subj := coalesce((tmp->>ref)::uuid, case when ref ~ '^[0-9a-fA-F-]{36}$' then ref::uuid end);
    if subj is not null and exists (select 1 from public.companies where id = subj and workspace_id = j.workspace_id) then
      insert into public.qualification_assessments (workspace_id, company_id, mandate_version_id, research_as_of,
          assessed_at, rules_version, dimensions, job_id, commit_id)
      -- Mandate version comes from the job's request, never from the worker payload.
      values (j.workspace_id, subj, (select r.mandate_version_id from public.research_requests r where r.id = j.request_id),
          (q->>'research_as_of')::date,
          (q->>'assessed_at')::timestamptz, q->>'rules_version', q->'dimensions', j.id, commit_id);
    end if;
  end loop;

  -- Usage receipts: idempotent per (window, attempt). Post-hoc accounting in R1 (see build-status).
  for u in select * from jsonb_array_elements(coalesce(p_body->'usage_receipts', '[]')) loop
    select id into win from public.usage_budget_windows
     where workspace_id = j.workspace_id and provider = u->>'provider' and resource = u->>'resource'
       and now() >= window_start and now() < window_end
     order by window_start for update;
    if win is not null then
      insert into public.usage_ledger (budget_window_id, attempt_id, job_id, units, outcome)
      values (win, (u->>'attempt_id')::uuid, j.id, (u->>'units')::bigint, u->>'outcome')
      on conflict do nothing;
      get diagnostics inserted = row_count;
      if inserted > 0 and u->>'outcome' in ('charged','unknown') then
        update public.usage_budget_windows set used_units = used_units + (u->>'units')::bigint where id = win;
      end if;
    end if;
    if j.research_cycle_id is not null then
      update public.research_cycles
         set searches_used = searches_used + case when u->>'resource' = 'search_call' then (u->>'units')::int else 0 end,
             pages_used = pages_used + case when u->>'resource' = 'page_fetch' then (u->>'units')::int else 0 end
       where id = j.research_cycle_id;
    end if;
  end loop;

  result := jsonb_build_object('kind','commit_batch','commit_id', commit_id, 'replayed', false,
            'accepted_claims', accepted, 'rejected_claims', rejected, 'snapshot_ids', snap_ids);
  insert into public.job_batches (workspace_id, idempotency_key, job_id, step_key, output_hash, result)
  values (j.workspace_id, ikey, j.id, p_body->>'step_key', p_body->>'output_hash', result);

  update public.research_jobs set lease_expires_at = now() + public._lease_ttl(), state = 'running', updated_at = now()
   where id = j.id returning * into j;
  insert into public.job_events (workspace_id, job_id, event, detail)
  values (j.workspace_id, j.id, 'batch_committed', jsonb_build_object('accepted', jsonb_array_length(accepted),
          'rejected', jsonb_array_length(rejected), 'snapshots', jsonb_array_length(snap_ids)));
  return public._envelope(j, result);
end $$;

-- ------------------------------------------------------------ complete / fail
create or replace function public.worker_complete(p_worker_id uuid, p_job_id uuid, p_lease_id uuid, p_fence int,
                                                  p_outcome text, p_summary text, p_missing text[]) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare j public.research_jobs := public._check_lease(p_worker_id, p_job_id, p_lease_id, p_fence, true);
begin
  if p_outcome not in ('completed','partial') then perform public._err('invalid_contract'); end if;
  if p_outcome = 'partial' and coalesce(array_length(p_missing, 1), 0) = 0 then
    perform public._err('invalid_contract', 'partial requires missing_work');
  end if;
  update public.research_jobs
     set state = case when cancel_requested then 'cancelled' else p_outcome end,
         outcome_summary = p_summary, missing_work = p_missing, lease_id = null, lease_expires_at = null,
         finished_at = now(), updated_at = now()
   where id = j.id returning * into j;
  update public.worker_nodes set last_success_at = now() where id = p_worker_id;
  insert into public.job_events (workspace_id, job_id, event, detail) values (j.workspace_id, j.id, 'finished', jsonb_build_object('state', j.state));
  return public._envelope(j, jsonb_build_object('kind','complete'));
end $$;

create or replace function public.worker_fail(p_worker_id uuid, p_job_id uuid, p_lease_id uuid, p_fence int,
                                              p_error_code text, p_safe_message text, p_retryable boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare j public.research_jobs := public._check_lease(p_worker_id, p_job_id, p_lease_id, p_fence, true);
begin
  update public.research_jobs
     set state = case when cancel_requested then 'cancelled'
                      when p_retryable and attempts < 3 then 'queued' else 'failed' end,
         error_code = p_error_code, outcome_summary = left(p_safe_message, 500),
         lease_id = null, lease_expires_at = null, leased_by = null, updated_at = now(),
         finished_at = case when p_retryable and attempts < 3 and not cancel_requested then null else now() end
   where id = j.id returning * into j;
  insert into public.job_events (workspace_id, job_id, event, detail)
  values (j.workspace_id, j.id, 'failed', jsonb_build_object('code', p_error_code, 'retryable', p_retryable, 'state', j.state));
  return public._envelope(j, jsonb_build_object('kind','fail'));
end $$;

-- ------------------------------------------------------------ grants: service role only
do $$
declare f text;
begin
  foreach f in array array[
    'public._err(text,text)', 'public._lease_ttl()', 'public.worker_authenticate(text)', 'public._worker_ws(uuid)',
    'public._check_lease(uuid,uuid,uuid,int,boolean)', 'public._budgets(public.research_jobs)',
    'public._job_payload(public.research_jobs)', 'public._envelope(public.research_jobs,jsonb)',
    'public.worker_claim(uuid)', 'public.worker_heartbeat(uuid,uuid,uuid,int,jsonb)',
    'public.worker_checkpoint(uuid,uuid,uuid,int,jsonb)', 'public._norm_ws(text)',
    'public.worker_commit_batch(uuid,jsonb)', 'public.worker_complete(uuid,uuid,uuid,int,text,text,text[])',
    'public.worker_fail(uuid,uuid,uuid,int,text,text,boolean)']
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
end $$;
