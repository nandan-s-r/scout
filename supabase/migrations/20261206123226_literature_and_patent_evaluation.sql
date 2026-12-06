-- Additive integration: generated literature reviews never alter verified claims or assessments.
create table public.patent_records (
  id uuid primary key,
  workspace_id uuid not null references public.workspaces(id),
  company_id uuid not null,
  application_number text not null check(length(application_number) between 3 and 80),
  title text not null check(length(title) between 3 and 500),
  applicants text not null check(length(applicants) between 2 and 1500),
  patent_status text not null check(patent_status in ('published_application','granted','refused','withdrawn','expired','unknown')),
  source_url text not null check(length(source_url)<=2048),
  excerpt text not null check(length(excerpt) between 40 and 8000),
  observed_on date not null,
  captured_by uuid not null references auth.users(id),
  created_at timestamptz not null default now(),
  foreign key(company_id,workspace_id) references public.companies(id,workspace_id)
);
create index patent_records_company on public.patent_records(workspace_id,company_id,created_at desc);
create table public.literature_reviews (
  id uuid primary key,
  workspace_id uuid not null references public.workspaces(id),
  company_id uuid not null,
  created_by uuid not null references auth.users(id),
  question text not null check(length(question) between 8 and 2000),
  documents jsonb not null check(jsonb_typeof(documents)='array' and jsonb_array_length(documents) between 1 and 6),
  state text not null default 'queued' check(state in ('queued','running','completed','failed','cancelled')),
  model text,
  result jsonb,
  safe_error text,
  leased_by uuid references public.worker_nodes(id),
  lease_id uuid,
  lease_expires_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  foreign key(company_id,workspace_id) references public.companies(id,workspace_id)
);
create index literature_reviews_company on public.literature_reviews(workspace_id,company_id,created_at desc);
create index literature_reviews_queue on public.literature_reviews(workspace_id,created_at) where state='queued';
create table public.literature_worker_status (
  worker_id uuid primary key references public.worker_nodes(id),
  workspace_id uuid not null references public.workspaces(id),
  ready boolean not null,
  model text not null,
  last_seen_at timestamptz not null default now()
);
do $$ declare t text; begin
  foreach t in array array['patent_records','literature_reviews','literature_worker_status'] loop
    execute format('alter table public.%I enable row level security',t);
    execute format('alter table public.%I force row level security',t);
    execute format('revoke all on public.%I from public,anon,authenticated,service_role',t);
    execute format('grant select on public.%I to authenticated',t);
    execute format('create policy workspace_read on public.%I for select to authenticated using(public.is_member(workspace_id))',t);
  end loop;
end $$;

-- The Edge Function resolves user/worker identity itself. Only service_role can call this RPC.
create function public.literature_control(p_workspace_id uuid,p_user_id uuid,p_worker_id uuid,p_op text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  member_role text; co uuid; r public.literature_reviews; patent public.patent_records;
  doc jsonb; docs jsonb:='[]'; ready_status jsonb; output jsonb;
begin
  if p_worker_id is not null then
    if p_user_id is not null or p_op not in ('worker_claim','worker_complete') or not exists(
      select from public.worker_nodes where id=p_worker_id and workspace_id=p_workspace_id and status='active') then
      raise exception 'SCOUT:Worker access is unavailable.';
    end if;
    if p_op='worker_claim' then
      if jsonb_typeof(p_input->'ready')<>'boolean' or length(p_input->>'model')>120 then raise exception 'SCOUT:Invalid worker readiness.'; end if;
      insert into public.literature_worker_status(worker_id,workspace_id,ready,model)
        values(p_worker_id,p_workspace_id,(p_input->>'ready')::boolean,p_input->>'model')
        on conflict(worker_id) do update set ready=excluded.ready,model=excluded.model,last_seen_at=now();
      -- An interrupted paid model call is not automatically billed a second time.
      update public.literature_reviews set state='failed',safe_error='Worker interrupted. Review provider usage before submitting again.',updated_at=now()
        where workspace_id=p_workspace_id and state='running' and lease_expires_at<now();
      if not (p_input->>'ready')::boolean then return jsonb_build_object('review',null); end if;
      select * into r from public.literature_reviews where workspace_id=p_workspace_id and state='queued'
        order by created_at,id for update skip locked limit 1;
      if not found then return jsonb_build_object('review',null); end if;
      update public.literature_reviews set state='running',leased_by=p_worker_id,lease_id=gen_random_uuid(),
        lease_expires_at=now()+interval '12 minutes',model=p_input->>'model',updated_at=now() where id=r.id returning * into r;
      return jsonb_build_object('review',to_jsonb(r));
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
    select jsonb_build_object('ready',s.ready and s.last_seen_at>now()-interval '3 minutes','model',s.model,'last_seen_at',s.last_seen_at)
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
  if not exists(select from public.literature_worker_status s join public.worker_nodes w on w.id=s.worker_id and w.status='active'
    where s.workspace_id=p_workspace_id and s.ready and s.last_seen_at>now()-interval '3 minutes') then
    raise exception 'SCOUT:Configure the Gemini model on the Scout worker before running PaperQA.'; end if;
  if (select count(*) from public.literature_reviews where workspace_id=p_workspace_id and created_at>=date_trunc('day',now()))>=10 or
    (select count(*) from public.literature_reviews where workspace_id=p_workspace_id and state in ('queued','running'))>=3 then
    raise exception 'SCOUT:Review limit reached: up to 10 per UTC day and 3 pending at once.'; end if;
  insert into public.literature_reviews(id,workspace_id,company_id,created_by,question,documents)
    values((p_input->>'idempotency_key')::uuid,p_workspace_id,co,p_user_id,trim(p_input->>'question'),docs) returning * into r;
  return jsonb_build_object('review_id',r.id,'state',r.state);
end $$;
revoke all on function public.literature_control(uuid,uuid,uuid,text,jsonb) from public,anon,authenticated;
grant execute on function public.literature_control(uuid,uuid,uuid,text,jsonb) to service_role;
