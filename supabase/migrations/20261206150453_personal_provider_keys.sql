-- Extend the existing private Vault-backed connections without moving existing keys.
alter table public.personal_scraping_connections drop constraint personal_scraping_connections_provider_check;
alter table public.personal_scraping_connections add constraint personal_scraping_connections_provider_check
  check(provider in ('firecrawl','tavily','gemini','groq'));
create table public.personal_provider_usage (
  workspace_id uuid not null references public.workspaces(id),
  user_id uuid not null references auth.users(id) on delete cascade,
  provider text not null check(provider in ('tavily','groq')),
  job_id uuid not null references public.research_jobs(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key(workspace_id,user_id,provider,job_id)
);
create index personal_provider_daily on public.personal_provider_usage(workspace_id,user_id,provider,created_at);
alter table public.personal_provider_usage enable row level security;
alter table public.personal_provider_usage force row level security;
revoke all on public.personal_provider_usage from public,anon,authenticated,service_role;
-- Ledger and credentials have no browser grants. Authenticated Edge dispatches metadata only.
alter table public.literature_worker_status add column available boolean not null default false;
alter table public.literature_reviews add column uses_personal_key boolean not null default false;

create function public.personal_provider_used(p_workspace uuid,p_user uuid,p_provider text) returns bigint
language sql stable security definer set search_path='' as $$
  select case when p_provider='gemini' then
    (select count(*) from public.literature_reviews where workspace_id=p_workspace and created_by=p_user
      and uses_personal_key and created_at>=date_trunc('day',now() at time zone 'UTC') at time zone 'UTC')
  else
    (select count(*) from public.personal_scraping_requests where workspace_id=p_workspace and user_id=p_user and provider=p_provider
      and created_at>=date_trunc('day',now() at time zone 'UTC') at time zone 'UTC') +
    (select count(*) from public.personal_provider_usage where workspace_id=p_workspace and user_id=p_user and provider=p_provider
      and created_at>=date_trunc('day',now() at time zone 'UTC') at time zone 'UTC') end
$$;
revoke all on function public.personal_provider_used(uuid,uuid,text) from public,anon,authenticated,service_role;
create or replace function public.personal_scraping_control(p_workspace_id uuid,p_user_id uuid,p_op text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  member_role text; prov text; c public.personal_scraping_connections; r public.personal_scraping_requests;
  secret text; secret_id uuid; co uuid; used integer; output jsonb; limit_today integer;
begin
  select role into member_role from public.workspace_members
    where workspace_id=p_workspace_id and user_id=p_user_id and status='active';
  if not found then raise exception 'SCOUT:Active workspace access is required.'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text||p_user_id::text,674));
  co:=nullif(p_input->>'company_id','')::uuid;
  if co is not null and not exists(select from public.companies where id=co and workspace_id=p_workspace_id) then
    raise exception 'SCOUT:Company is not in this workspace.'; end if;
  update public.personal_scraping_requests set state='interrupted',updated_at=now(),
    safe_error='Request interrupted. Check provider usage before creating another request.'
    where workspace_id=p_workspace_id and user_id=p_user_id and state='running' and created_at<now()-interval '3 minutes';
  if p_op='status' then
    return jsonb_build_object('connections',coalesce((select jsonb_agg(jsonb_build_object(
      'provider',x.provider,'daily_limit',x.daily_limit,'updated_at',x.updated_at,
      'used_today',public.personal_provider_used(p_workspace_id,p_user_id,x.provider)))
      from public.personal_scraping_connections x where x.workspace_id=p_workspace_id and x.user_id=p_user_id),'[]'),
      'requests',coalesce((select jsonb_agg(to_jsonb(x)-'user_id'-'idempotency_key') from
        (select * from public.personal_scraping_requests where workspace_id=p_workspace_id and user_id=p_user_id
          and (co is null or company_id=co) order by created_at desc,id limit 10) x),'[]'));
  end if;
  prov:=p_input->>'provider';
  if p_op in ('connect','disconnect','start') and (prov is null or prov not in ('firecrawl','tavily','gemini','groq')) then raise exception 'SCOUT:Choose a supported provider.'; end if;
  if p_op='disconnect' then
    delete from public.personal_scraping_connections where workspace_id=p_workspace_id and user_id=p_user_id and provider=prov;
    return '{"disconnected":true}'::jsonb;
  end if;
  if member_role not in ('analyst','admin') then raise exception 'SCOUT:Analyst access is required.'; end if;
  if p_op='connect' then
    secret:=p_input->>'api_key'; limit_today:=(p_input->>'daily_limit')::integer;
    if secret is null or secret !~ '^[A-Za-z0-9_-]{20,255}$' or
      not starts_with(secret,case prov when 'firecrawl' then 'fc-' when 'tavily' then 'tvly-' when 'groq' then 'gsk_' else '' end) or
      limit_today is null or limit_today < 1 or limit_today > (case when prov='gemini' then 10 else 100 end) then raise exception 'SCOUT:Check the provider key and daily limit.'; end if;
    select * into c from public.personal_scraping_connections where workspace_id=p_workspace_id and user_id=p_user_id and provider=prov;
    if found then
      perform vault.update_secret(c.secret_id,secret);
      update public.personal_scraping_connections set daily_limit=limit_today,updated_at=now()
        where workspace_id=p_workspace_id and user_id=p_user_id and provider=prov;
    else
      select vault.create_secret(secret) into secret_id;
      insert into public.personal_scraping_connections(workspace_id,user_id,provider,secret_id,daily_limit)
        values(p_workspace_id,p_user_id,prov,secret_id,limit_today);
    end if;
    return '{"saved":true}'::jsonb;
  end if;
  if p_op='start' then
    if prov not in ('firecrawl','tavily') then raise exception 'SCOUT:Choose a scraping provider.'; end if;
    if p_input->>'url' is null or p_input->>'url' !~ '^https://[A-Za-z0-9.-]+(/|$)' or length(p_input->>'url')>2048 or p_input->>'idempotency_key' is null then
      raise exception 'SCOUT:A public page and request ID are required.'; end if;
    select * into r from public.personal_scraping_requests where workspace_id=p_workspace_id and user_id=p_user_id and idempotency_key=(p_input->>'idempotency_key')::uuid;
    if found then
      if r.provider<>prov or r.source_url<>p_input->>'url' or r.company_id is distinct from co then raise exception 'SCOUT:Request ID was already used for different inputs.'; end if;
      return jsonb_build_object('execute',false,'request',to_jsonb(r)-'user_id'-'idempotency_key');
    end if;
    select * into c from public.personal_scraping_connections where workspace_id=p_workspace_id and user_id=p_user_id and provider=prov;
    if not found then raise exception 'SCOUT:Connect your personal provider key first.'; end if;
    used:=public.personal_provider_used(p_workspace_id,p_user_id,prov);
    if used>=c.daily_limit then raise exception 'SCOUT:Your daily request limit is reached. No firm credits were used.'; end if;
    if exists(select from public.personal_scraping_requests where workspace_id=p_workspace_id and user_id=p_user_id and state='running') then raise exception 'SCOUT:A personal scrape is already running. Refresh your captures.'; end if;
    select decrypted_secret into secret from vault.decrypted_secrets where id=c.secret_id;
    if secret is null then raise exception 'SCOUT:Reconnect your personal provider key.'; end if;
    insert into public.personal_scraping_requests(workspace_id,user_id,provider,idempotency_key,company_id,source_url)
      values(p_workspace_id,p_user_id,prov,(p_input->>'idempotency_key')::uuid,co,p_input->>'url') returning * into r;
    return jsonb_build_object('execute',true,'api_key',secret,'request',to_jsonb(r)-'user_id'-'idempotency_key');
  end if;
  if p_op='finish' then
    select * into r from public.personal_scraping_requests where id=(p_input->>'request_id')::uuid and workspace_id=p_workspace_id and user_id=p_user_id for update;
    if not found then raise exception 'SCOUT:Capture is unavailable.'; end if;
    if r.state in ('completed','failed') then return jsonb_build_object('request',to_jsonb(r)-'user_id'-'idempotency_key'); end if;
    output:=p_input->'result';
    if output is not null and (jsonb_typeof(output)<>'object' or length(output::text)>120000 or
      coalesce(length(output->>'text'),0) not between 1 and 16000 or output->>'source_url' is distinct from r.source_url or
      output->>'tool' is distinct from case when r.provider='firecrawl' then 'firecrawl_scrape' else 'tavily_extract' end) then
      raise exception 'SCOUT:Invalid source capture.'; end if;
    update public.personal_scraping_requests set state=case when output is null then 'failed' else 'completed' end,result=output,
      safe_error=case when output is null then left(p_input->>'safe_error',500) end,updated_at=now() where id=r.id returning * into r;
    return jsonb_build_object('request',to_jsonb(r)-'user_id'-'idempotency_key');
  end if;
  raise exception 'SCOUT:Unknown personal scraping operation.';
end $$;
revoke all on function public.personal_scraping_control(uuid,uuid,text,jsonb) from public,anon,authenticated;
grant execute on function public.personal_scraping_control(uuid,uuid,text,jsonb) to service_role;

-- Author comes from the request relation; never from caller JSON or a shared job owner.
create function public.worker_provider_credential(p_worker_id uuid,p_workspace_id uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare j public.research_jobs; author uuid; c public.personal_scraping_connections; secret text; prov text;
begin
  prov:=p_input->>'provider';
  if prov is null or prov not in ('groq','tavily') then raise exception 'SCOUT:Unsupported provider.'; end if;
  if not exists(select from public.worker_nodes where id=p_worker_id and workspace_id=p_workspace_id and status='active') then raise exception 'SCOUT:Worker unavailable.'; end if;
  select * into j from public.research_jobs where id=(p_input->>'job_id')::uuid and workspace_id=p_workspace_id;
  if not found or j.leased_by is distinct from p_worker_id or j.lease_id is distinct from (p_input->>'lease_id')::uuid
    or j.fence is distinct from (p_input->>'fence')::integer or j.lease_expires_at is null or j.lease_expires_at<=now() or j.state<>'running' or j.cancel_requested then
    raise exception 'SCOUT:Current job lease required.'; end if;
  select author_id into author from public.research_requests where id=j.request_id and workspace_id=p_workspace_id;
  if author is null then raise exception 'SCOUT:Request author unavailable.'; end if;
  if not exists(select from public.workspace_members where workspace_id=p_workspace_id and user_id=author and status='active' and role in ('analyst','admin')) then
    raise exception 'SCOUT:Request author access unavailable.'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text||author::text,674));
  select * into c from public.personal_scraping_connections where workspace_id=p_workspace_id and user_id=author and provider=prov;
  if not found then return '{"personal":false}'::jsonb; end if;
  if not exists(select from public.personal_provider_usage where workspace_id=p_workspace_id and user_id=author and provider=prov and job_id=j.id) then
    if public.personal_provider_used(p_workspace_id,author,prov)>=c.daily_limit then
      return '{"personal":true,"unavailable":true}'::jsonb; end if;
    insert into public.personal_provider_usage(workspace_id,user_id,provider,job_id) values(p_workspace_id,author,prov,j.id);
  end if;
  select decrypted_secret into secret from vault.decrypted_secrets where id=c.secret_id;
  if secret is null then return '{"personal":true,"unavailable":true}'::jsonb; end if;
  return jsonb_build_object('personal',true,'api_key',secret);
end $$;
revoke all on function public.worker_provider_credential(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.worker_provider_credential(uuid,uuid,jsonb) to service_role;
create or replace function public.literature_control(p_workspace_id uuid,p_user_id uuid,p_worker_id uuid,p_op text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  member_role text; co uuid; r public.literature_reviews; patent public.patent_records;
  doc jsonb; docs jsonb:='[]'; ready_status jsonb; output jsonb; personal_key text; personal_limit integer; personal boolean;
begin
  if p_worker_id is not null then
    if p_user_id is not null or p_op not in ('worker_claim','worker_complete') or not exists(
      select from public.worker_nodes where id=p_worker_id and workspace_id=p_workspace_id and status='active') then
      raise exception 'SCOUT:Worker access is unavailable.';
    end if;
    if p_op='worker_claim' then
      if jsonb_typeof(p_input->'ready')<>'boolean' or length(p_input->>'model')>120 then raise exception 'SCOUT:Invalid worker readiness.'; end if;
      insert into public.literature_worker_status(worker_id,workspace_id,ready,model,available)
        values(p_worker_id,p_workspace_id,(p_input->>'ready')::boolean,p_input->>'model',coalesce((p_input->>'available')::boolean,false))
        on conflict(worker_id) do update set ready=excluded.ready,model=excluded.model,available=excluded.available,last_seen_at=now();
      -- An interrupted paid model call is not automatically billed a second time.
      update public.literature_reviews set state='failed',safe_error='Worker interrupted. Review provider usage before submitting again.',updated_at=now()
        where workspace_id=p_workspace_id and state='running' and lease_expires_at<now();
      update public.literature_reviews q set state='failed',safe_error='Personal Gemini key disconnected or access removed before the review started.',updated_at=now()
        where q.workspace_id=p_workspace_id and q.state='queued' and q.uses_personal_key and not exists(
          select from public.personal_scraping_connections c join public.workspace_members m on m.workspace_id=c.workspace_id and m.user_id=c.user_id
          where c.workspace_id=q.workspace_id and c.user_id=q.created_by and c.provider='gemini' and m.status='active' and m.role in ('admin','analyst'));
      if not (p_input->>'ready')::boolean and not coalesce((p_input->>'available')::boolean,false) then return jsonb_build_object('review',null); end if;
      select * into r from public.literature_reviews where workspace_id=p_workspace_id and state='queued'
        and ((not uses_personal_key and (p_input->>'ready')::boolean) or
             (uses_personal_key and coalesce((p_input->>'available')::boolean,false)))
        order by created_at,id for update skip locked limit 1;
      if not found then return jsonb_build_object('review',null); end if;
      update public.literature_reviews set state='running',leased_by=p_worker_id,lease_id=gen_random_uuid(),
        lease_expires_at=now()+interval '12 minutes',model=p_input->>'model',updated_at=now() where id=r.id returning * into r;
      if r.uses_personal_key then
        select v.decrypted_secret into personal_key from public.personal_scraping_connections c join vault.decrypted_secrets v on v.id=c.secret_id
          where c.workspace_id=p_workspace_id and c.user_id=r.created_by and c.provider='gemini';
      end if;
      return jsonb_build_object('review',to_jsonb(r),'api_key',personal_key);
    end if;
    select * into r from public.literature_reviews where id=(p_input->>'review_id')::uuid and workspace_id=p_workspace_id for update;
    if not found or r.leased_by is distinct from p_worker_id or r.lease_id is distinct from (p_input->>'lease_id')::uuid then
      raise exception 'SCOUT:Review lease is no longer valid.'; end if;
    if r.state='cancelled' then return jsonb_build_object('state','cancelled'); end if;
    if r.state in ('completed','failed') then return jsonb_build_object('state',r.state); end if;
    if r.lease_expires_at<now() then raise exception 'SCOUT:Review lease expired.'; end if;
    if p_input->>'state' not in ('completed','failed') then raise exception 'SCOUT:Invalid completion state.'; end if;
    output:=p_input->'result';
    if p_input->>'state'='completed' then
      if output is null or length(output::text)>150000 or length(output->>'answer') not between 1 and 24000
        or jsonb_typeof(output->'citations')<>'array' or jsonb_array_length(output->'citations')>12 then
        raise exception 'SCOUT:Invalid literature review result.'; end if;
      for doc in select value from jsonb_array_elements(output->'citations') loop
        if length(doc->>'quote')>6000 or not exists(select from jsonb_array_elements(r.documents) d where d->>'url'=doc->>'url') then
          raise exception 'SCOUT:Review citations must use the submitted sources.'; end if;
      end loop;
    end if;
    update public.literature_reviews set state=p_input->>'state',result=case when p_input->>'state'='completed' then output end,
      safe_error=left(p_input->>'safe_error',1200),updated_at=now() where id=r.id;
    return jsonb_build_object('state',p_input->>'state');
  end if;

  select role into member_role from public.workspace_members where workspace_id=p_workspace_id and user_id=p_user_id and status='active';
  if not found then raise exception 'SCOUT:Workspace access is required.'; end if;
  co:=nullif(p_input->>'company_id','')::uuid;
  if co is not null and not exists(select from public.companies where id=co and workspace_id=p_workspace_id) then
    raise exception 'SCOUT:Company is not in this workspace.'; end if;
  if p_op='status' then
    select jsonb_build_object('ready',(s.ready or (s.available and exists(select from public.personal_scraping_connections c
        where c.workspace_id=p_workspace_id and c.user_id=p_user_id and c.provider='gemini'))) and s.last_seen_at>now()-interval '3 minutes','model',s.model,'last_seen_at',s.last_seen_at)
      into ready_status from public.literature_worker_status s join public.worker_nodes w on w.id=s.worker_id and w.status='active'
      where s.workspace_id=p_workspace_id order by s.last_seen_at desc limit 1;
    return jsonb_build_object('integration',coalesce(ready_status,'{"ready":false}'::jsonb),
      'reviews',coalesce((select jsonb_agg(to_jsonb(x)-'documents'-'leased_by'-'lease_id'-'lease_expires_at') from
        (select * from public.literature_reviews where workspace_id=p_workspace_id and company_id=co order by created_at desc,id limit 20) x),'[]'),
      'patents',coalesce((select jsonb_agg(to_jsonb(x)) from
        (select * from public.patent_records where workspace_id=p_workspace_id and company_id=co order by created_at desc,id limit 50) x),'[]'));
  end if;
  if member_role not in ('admin','analyst') then raise exception 'SCOUT:Analyst access is required.'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text,417));
  if p_op='cancel' then
    update public.literature_reviews set state='cancelled',updated_at=now() where id=(p_input->>'review_id')::uuid
      and workspace_id=p_workspace_id and state='queued' returning * into r;
    return jsonb_build_object('state',coalesce(r.state,'unchanged'));
  end if;
  if co is null then raise exception 'SCOUT:A company is required.'; end if;
  if p_op='patent_capture' then
    if p_input->>'source_url' !~ '^https://(iprsearch\.ipindia\.gov\.in|ipindiaservices\.gov\.in|www\.ipindia\.gov\.in|ipindia\.gov\.in)/' or
      (p_input->>'observed_on')::date>(now() at time zone 'Asia/Kolkata')::date then raise exception 'SCOUT:Check the official source and observation date.'; end if;
    insert into public.patent_records(id,workspace_id,company_id,application_number,title,applicants,patent_status,source_url,excerpt,observed_on,captured_by)
      values((p_input->>'idempotency_key')::uuid,p_workspace_id,co,trim(p_input->>'application_number'),trim(p_input->>'title'),
        trim(p_input->>'applicants'),p_input->>'patent_status',p_input->>'source_url',trim(p_input->>'excerpt'),(p_input->>'observed_on')::date,p_user_id)
      on conflict(id) do nothing;
    if not exists(select from public.patent_records where id=(p_input->>'idempotency_key')::uuid and workspace_id=p_workspace_id and company_id=co and captured_by=p_user_id) then
      raise exception 'SCOUT:That request ID is already in use.'; end if;
    return jsonb_build_object('patent_id',p_input->>'idempotency_key');
  end if;
  if p_op<>'enqueue' then raise exception 'SCOUT:Unknown operation.'; end if;
  if length(trim(p_input->>'question')) not between 8 and 2000 or jsonb_typeof(p_input->'documents')<>'array' or
    jsonb_array_length(p_input->'documents') not between 1 and 6 then raise exception 'SCOUT:Provide a question and one to six sources.'; end if;
  for doc in select value from jsonb_array_elements(p_input->'documents') loop
    if doc ? 'patent_id' then
      select * into patent from public.patent_records where id=(doc->>'patent_id')::uuid and company_id=co and workspace_id=p_workspace_id;
      if not found then raise exception 'SCOUT:Patent record is not linked to this company.'; end if;
      docs:=docs||jsonb_build_array(jsonb_build_object('url',patent.source_url,'title',patent.title,'patent_id',patent.id,
        'text',format('Indian patent application %s. Applicants as listed: %s. Status recorded on %s: %s. Source excerpt: %s',
          patent.application_number,patent.applicants,patent.observed_on,patent.patent_status,patent.excerpt)));
    else
      if doc->>'url' !~ '^https://[a-zA-Z0-9.-]+/' or length(doc->>'url')>2048 then raise exception 'SCOUT:Use public HTTPS source URLs.'; end if;
      docs:=docs||jsonb_build_array(jsonb_build_object('url',doc->>'url'));
    end if;
  end loop;
  select * into r from public.literature_reviews where id=(p_input->>'idempotency_key')::uuid;
  if found then
    if r.workspace_id<>p_workspace_id or r.created_by<>p_user_id or r.company_id<>co or r.question<>trim(p_input->>'question') or r.documents<>docs then
      raise exception 'SCOUT:Request ID conflicts with another review.'; end if;
    return jsonb_build_object('review_id',r.id,'state',r.state);
  end if;
  select daily_limit into personal_limit from public.personal_scraping_connections where workspace_id=p_workspace_id and user_id=p_user_id and provider='gemini';
  personal:=found;
  if personal and public.personal_provider_used(p_workspace_id,p_user_id,'gemini')>=personal_limit then raise exception 'SCOUT:Your daily Gemini review limit is reached.'; end if;
  if not exists(select from public.literature_worker_status s join public.worker_nodes w on w.id=s.worker_id and w.status='active'
    where s.workspace_id=p_workspace_id and (case when personal then s.available else s.ready end) and s.last_seen_at>now()-interval '3 minutes') then
    raise exception 'SCOUT:Connect Gemini in API keys and wait for an available PaperQA worker.'; end if;
  if (select count(*) from public.literature_reviews where workspace_id=p_workspace_id and created_at>=date_trunc('day',now()))>=10 or
    (select count(*) from public.literature_reviews where workspace_id=p_workspace_id and state in ('queued','running'))>=3 then
    raise exception 'SCOUT:Review limit reached: up to 10 per UTC day and 3 pending at once.'; end if;
  insert into public.literature_reviews(id,workspace_id,company_id,created_by,question,documents,uses_personal_key)
    values((p_input->>'idempotency_key')::uuid,p_workspace_id,co,p_user_id,trim(p_input->>'question'),docs,personal) returning * into r;
  return jsonb_build_object('review_id',r.id,'state',r.state);
end $$;
revoke all on function public.literature_control(uuid,uuid,uuid,text,jsonb) from public,anon,authenticated;
grant execute on function public.literature_control(uuid,uuid,uuid,text,jsonb) to service_role;
