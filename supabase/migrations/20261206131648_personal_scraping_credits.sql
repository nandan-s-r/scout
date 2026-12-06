-- Personal keys never enter workspace worker configuration or a client-readable relation.
create table public.personal_scraping_connections (
  workspace_id uuid not null references public.workspaces(id),
  user_id uuid not null references auth.users(id) on delete cascade,
  provider text not null check(provider in ('firecrawl','tavily')),
  secret_id uuid not null unique references vault.secrets(id),
  daily_limit integer not null check(daily_limit between 1 and 100),
  updated_at timestamptz not null default now(),
  primary key(workspace_id,user_id,provider)
);
create table public.personal_scraping_requests (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces(id),
  user_id uuid not null references auth.users(id) on delete cascade,
  provider text not null check(provider in ('firecrawl','tavily')),
  idempotency_key uuid not null,
  company_id uuid,
  source_url text not null check(length(source_url) between 10 and 2048),
  state text not null default 'running' check(state in ('running','completed','failed','interrupted')),
  result jsonb,
  safe_error text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique(workspace_id,user_id,idempotency_key),
  foreign key(company_id,workspace_id) references public.companies(id,workspace_id)
);
create index personal_scraping_recent on public.personal_scraping_requests(workspace_id,user_id,created_at desc);
alter table public.personal_scraping_connections enable row level security;
alter table public.personal_scraping_connections force row level security;
alter table public.personal_scraping_requests enable row level security;
alter table public.personal_scraping_requests force row level security;
revoke all on public.personal_scraping_connections,public.personal_scraping_requests from public,anon,authenticated,service_role;
-- No browser access to the key metadata table. History is owner-only even for firm admins.
grant select on public.personal_scraping_requests to authenticated;
create policy personal_capture_read on public.personal_scraping_requests for select to authenticated
  using(user_id=(select auth.uid()) and public.is_member(workspace_id));

create function public.cleanup_personal_scraping_secret() returns trigger
language plpgsql security definer set search_path='' as $$
begin delete from vault.secrets where id=old.secret_id; return old; end $$;
revoke all on function public.cleanup_personal_scraping_secret() from public,anon,authenticated,service_role;
create trigger cleanup_personal_scraping_secret after delete on public.personal_scraping_connections
  for each row execute function public.cleanup_personal_scraping_secret();

-- Only Edge's service identity can dispatch. User identity must come from getUser(), never JSON.
create function public.personal_scraping_control(p_workspace_id uuid,p_user_id uuid,p_op text,p_input jsonb)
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
      'used_today',(select count(*) from public.personal_scraping_requests q where q.workspace_id=p_workspace_id and q.user_id=p_user_id
        and q.provider=x.provider and q.created_at>=date_trunc('day',now() at time zone 'UTC') at time zone 'UTC')))
      from public.personal_scraping_connections x where x.workspace_id=p_workspace_id and x.user_id=p_user_id),'[]'),
      'requests',coalesce((select jsonb_agg(to_jsonb(x)-'user_id'-'idempotency_key') from
        (select * from public.personal_scraping_requests where workspace_id=p_workspace_id and user_id=p_user_id
          and (co is null or company_id=co) order by created_at desc,id limit 10) x),'[]'));
  end if;
  prov:=p_input->>'provider';
  if p_op in ('connect','disconnect','start') and (prov is null or prov not in ('firecrawl','tavily')) then raise exception 'SCOUT:Choose a supported provider.'; end if;
  if p_op='disconnect' then
    delete from public.personal_scraping_connections where workspace_id=p_workspace_id and user_id=p_user_id and provider=prov;
    return '{"disconnected":true}'::jsonb;
  end if;
  if member_role not in ('analyst','admin') then raise exception 'SCOUT:Analyst access is required.'; end if;
  if p_op='connect' then
    secret:=p_input->>'api_key'; limit_today:=(p_input->>'daily_limit')::integer;
    if secret is null or secret !~ '^(fc-|tvly-)[A-Za-z0-9_-]{12,250}$' or
      not starts_with(secret,case when prov='firecrawl' then 'fc-' else 'tvly-' end) or
      limit_today is null or limit_today not between 1 and 100 then raise exception 'SCOUT:Check the provider key and daily limit.'; end if;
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
    if p_input->>'url' is null or p_input->>'url' !~ '^https://[A-Za-z0-9.-]+(/|$)' or length(p_input->>'url')>2048 or p_input->>'idempotency_key' is null then
      raise exception 'SCOUT:A public page and request ID are required.'; end if;
    select * into r from public.personal_scraping_requests where workspace_id=p_workspace_id and user_id=p_user_id and idempotency_key=(p_input->>'idempotency_key')::uuid;
    if found then
      if r.provider<>prov or r.source_url<>p_input->>'url' or r.company_id is distinct from co then raise exception 'SCOUT:Request ID was already used for different inputs.'; end if;
      return jsonb_build_object('execute',false,'request',to_jsonb(r)-'user_id'-'idempotency_key');
    end if;
    select * into c from public.personal_scraping_connections where workspace_id=p_workspace_id and user_id=p_user_id and provider=prov;
    if not found then raise exception 'SCOUT:Connect your personal provider key first.'; end if;
    select count(*) into used from public.personal_scraping_requests where workspace_id=p_workspace_id and user_id=p_user_id and provider=prov
      and created_at>=date_trunc('day',now() at time zone 'UTC') at time zone 'UTC';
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
