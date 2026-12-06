-- Author-private, versioned investment memos. Store references and fingerprints,
-- so withdrawn source material is never copied into the historical appendix.
create table scout_internal.company_memos (
  id uuid primary key,
  workspace_id uuid not null,
  company_id uuid not null,
  owner_id uuid not null references auth.users,
  created_at timestamptz not null default statement_timestamp(),
  foreign key(company_id,workspace_id) references public.companies(id,workspace_id),
  unique(id,workspace_id,owner_id)
);
create index company_memos_by_author on scout_internal.company_memos
  (workspace_id,company_id,owner_id,created_at desc,id desc);
create table scout_internal.company_memo_revisions (
  memo_id uuid not null,
  version integer not null check(version>0),
  workspace_id uuid not null,
  owner_id uuid not null,
  idempotency_key uuid not null,
  request_hash bytea not null,
  template_version integer not null default 1 check(template_version=1),
  title text not null check(length(title) between 1 and 160),
  sections jsonb not null,
  claim_refs jsonb not null,
  updated_at timestamptz not null default statement_timestamp(),
  primary key(memo_id,version),
  unique(workspace_id,owner_id,idempotency_key),
  foreign key(memo_id,workspace_id,owner_id) references scout_internal.company_memos(id,workspace_id,owner_id)
);
alter table scout_internal.company_memos enable row level security;
alter table scout_internal.company_memo_revisions enable row level security;
revoke all on scout_internal.company_memos,scout_internal.company_memo_revisions from public,anon,authenticated,service_role;
grant select,insert on scout_internal.company_memos,scout_internal.company_memo_revisions to service_role;

create function scout_internal.memo_fact(ws uuid,co uuid,actor uuid,claim uuid) returns jsonb
language sql stable security invoker set search_path='' set timezone='UTC' as $$
  select jsonb_build_object('claim_id',c.id,'available',true,'field_path',c.field_path,'status',c.status,'value',c.value,
    'quote',first_source.quote,'source_url',first_source.canonical_url,'support_id',first_source.support_id,
    'snapshot_id',first_source.snapshot_id,'published_at',first_source.published_at,
    'retrieved_at',first_source.retrieved_at)
  from public.claims c
  cross join lateral (
    select cs.id support_id,s.id snapshot_id,cs.quote,s.canonical_url,s.published_at,s.retrieved_at from public.claim_support cs
    join public.source_snapshots s on s.id=cs.snapshot_id and s.workspace_id=cs.workspace_id
    where cs.workspace_id=ws and cs.claim_id=c.id order by cs.id limit 1
  ) first_source
  where c.workspace_id=ws and c.id=claim and c.status in ('excerpt_grounded','analyst_confirmed')
    and scout_internal.readable_claim(ws,c.id,actor)
    and exists(select from public.company_evidence_links e where e.workspace_id=ws and e.company_id=co and e.claim_id=c.id)
    and not exists(select from public.claim_support cs
      left join public.source_snapshots s on s.workspace_id=ws and s.id=cs.snapshot_id
      left join public.sources src on src.workspace_id=ws and src.id=s.source_id
      where cs.workspace_id=ws and cs.claim_id=c.id
        and coalesce(src.config->>'permitted_retention','') not in ('body_allowed','listing_fields_only'))
$$;

create function public.company_memos(p_user_id uuid,p_workspace_id uuid,p_input jsonb) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare
  actor uuid:=p_user_id; ws uuid:=p_workspace_id; co uuid:=(p_input->>'company_id')::uuid;
  op text:=p_input->>'op'; mid uuid:=(p_input->>'memo_id')::uuid; key uuid:=(p_input->>'idempotency_key')::uuid;
  role_name text:=public._member_role(actor,ws); latest integer; target integer; expected integer;
  m scout_internal.company_memos; r scout_internal.company_memo_revisions;
  section_names text[]:=array['company_product','mandate_fit','team','technology','market_competition','traction',
    'funding','risks','diligence_questions','recommendation'];
  sections jsonb; title text; ids uuid[]; refs jsonb; facts jsonb; history jsonb; next_version integer;
  signature bytea; result jsonb; cur jsonb:=p_input->'cursor'; history_before integer:=(p_input->>'history_before_version')::integer;
begin
  if role_name is null or (op='save' and role_name not in ('admin','analyst')) then perform public._err('forbidden'); end if;
  if not exists(select from public.companies c where c.id=co and c.workspace_id=ws) then perform public._err('not_found'); end if;
  if op='evidence' then
    -- Read through the same projection used at save/open. Each field, value
    -- and source shown in the picker is authorized for this actor right now.
    with candidates as materialized (
      select c.id,c.created_at from public.company_evidence_links e join public.claims c
        on c.workspace_id=e.workspace_id and c.id=e.claim_id
      where e.workspace_id=ws and e.company_id=co and c.status in ('excerpt_grounded','analyst_confirmed')
        and strpos(lower(c.field_path),lower(coalesce(p_input->>'query','')))>0
        and (cur is null or (c.created_at,c.id)<((cur->>'created_at')::timestamptz,(cur->>'id')::uuid))
      order by c.created_at desc,c.id desc
    ), page as materialized (
      select c.id,c.created_at,f.fact from candidates c cross join lateral
        (select scout_internal.memo_fact(ws,co,actor,c.id) fact offset 0) f where f.fact is not null
      order by c.created_at desc,c.id desc limit 21
    ), shown as (select * from page order by created_at desc,id desc limit 20)
    select jsonb_build_object('facts',coalesce(jsonb_agg(fact order by created_at desc,id desc),'[]'::jsonb),
      'next_cursor',case when (select count(*) from page)>20 then
        (select jsonb_build_object('created_at',s.created_at,'id',s.id) from shown s order by s.created_at,s.id limit 1) end)
      into result from shown;
    return result;
  end if;
  if op='list' then
    with page as materialized (
      select m1.id,m1.created_at,last.title,last.version,last.updated_at from scout_internal.company_memos m1
      cross join lateral(select rev.title,rev.version,rev.updated_at from scout_internal.company_memo_revisions rev
        where rev.memo_id=m1.id order by rev.version desc limit 1) last
      where m1.workspace_id=ws and m1.company_id=co and m1.owner_id=actor
        and (cur is null or (m1.created_at,m1.id)<((cur->>'created_at')::timestamptz,(cur->>'id')::uuid))
      order by m1.created_at desc,m1.id desc limit 21
    ), shown as (select * from page order by created_at desc,id desc limit 20)
    select jsonb_build_object('memos',coalesce(jsonb_agg(to_jsonb(shown) order by created_at desc,id desc),'[]'::jsonb),
      'next_cursor',case when (select count(*) from page)>20 then
        (select jsonb_build_object('created_at',s.created_at,'id',s.id) from shown s order by s.created_at,s.id limit 1) end)
      into result from shown;
    return result;
  end if;
  if op='save' then
    -- Coordinate both an absent memo (two simultaneous creates) and a reused
    -- request key across different memo IDs. Acquire lock classes in fixed order.
    if key is null or mid is null then perform public._err('invalid_contract'); end if;
    perform pg_advisory_xact_lock(16100,hashtext(actor::text||ws::text||key::text));
    perform pg_advisory_xact_lock(16101,hashtext(mid::text));
  elsif op is distinct from 'open' then perform public._err('invalid_contract'); end if;

  select * into m from scout_internal.company_memos m1 where m1.id=mid;
  if (m.id is null and op='open') or (m.id is not null and (m.workspace_id,m.company_id,m.owner_id)<>(ws,co,actor)) then
    perform public._err('not_found');
  end if;
  select coalesce(max(rev.version),0) into latest from scout_internal.company_memo_revisions rev where rev.memo_id=mid;
  if op='save' then
    expected:=(p_input->>'expected_version')::integer;
    title:=btrim(p_input->>'title');
    if expected is null or expected<0 or title is null or length(title) not between 1 and 160
      or jsonb_typeof(p_input->'sections') is distinct from 'object'
      or jsonb_typeof(p_input->'claim_ids') is distinct from 'array' then perform public._err('invalid_contract'); end if;
    if exists(select from jsonb_each(p_input->'sections') x where x.key<>all(section_names)
      or jsonb_typeof(x.value)<>'string' or length(x.value#>>'{}')>2000) then perform public._err('invalid_contract'); end if;
    select jsonb_object_agg(n,coalesce(p_input->'sections'->>n,'')) into sections from unnest(section_names) n;
    ids:=array(select jsonb_array_elements_text(p_input->'claim_ids')::uuid);
    if cardinality(ids)>40 or cardinality(ids)<>(select count(distinct id) from unnest(ids) id) then perform public._err('invalid_contract'); end if;
    if exists(select from jsonb_each_text(sections) s cross join lateral
      regexp_matches(s.value,'\[\[([[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12})\]\]','g') as matched(parts)
      where not (matched.parts[1]::uuid=any(ids))) then
      perform public._err('invalid_contract','A citation in the memo is missing from its evidence appendix');
    end if;
    signature:=sha256(convert_to(jsonb_build_array(co,mid,expected,title,sections,ids)::text,'UTF8'));
    select * into r from scout_internal.company_memo_revisions rev
      where rev.workspace_id=ws and rev.owner_id=actor and rev.idempotency_key=key;
    if found then
      if r.request_hash<>signature then perform public._err('idempotency_conflict','This save key was used for different content'); end if;
      target:=r.version;
    else
      if expected<>latest then perform public._err('idempotency_conflict','Open the latest memo version before saving'); end if;
      with selected as materialized (
        select x.id,x.ord,scout_internal.memo_fact(ws,co,actor,x.id) fact from unnest(ids) with ordinality x(id,ord)
      )
      select coalesce(jsonb_agg(jsonb_build_object('claim_id',id,'hash',encode(sha256(convert_to(fact::text,'UTF8')),'hex'))
        order by ord) filter(where fact is not null),'[]'::jsonb) into refs from selected;
      if jsonb_array_length(refs)<>cardinality(ids) then perform public._err('invalid_contract',
        'Select currently visible, sourced, retained evidence from this company'); end if;
      if m.id is null then
        insert into scout_internal.company_memos(id,workspace_id,company_id,owner_id) values(mid,ws,co,actor);
      end if;
      target:=latest+1;
      insert into scout_internal.company_memo_revisions(memo_id,version,workspace_id,owner_id,idempotency_key,
        request_hash,title,sections,claim_refs) values(mid,target,ws,actor,key,signature,title,sections,refs);
      latest:=target;
    end if;
  else
    target:=coalesce((p_input->>'version')::integer,latest);
  end if;

  select * into r from scout_internal.company_memo_revisions rev where rev.memo_id=mid and rev.version=target;
  if not found then perform public._err('not_found'); end if;
  with current_facts as materialized (
    select x.ref,x.ord,scout_internal.memo_fact(ws,co,actor,(x.ref->>'claim_id')::uuid) fact
    from jsonb_array_elements(r.claim_refs) with ordinality x(ref,ord)
  )
  select coalesce(jsonb_agg(case when ref->>'hash'=encode(sha256(convert_to(fact::text,'UTF8')),'hex') then fact
    else jsonb_build_object('claim_id',ref->'claim_id','available',false,'status',null,'field_path',null,'value',null,
      'quote',null,'source_url',null,'support_id',null,'snapshot_id',null,'published_at',null,'retrieved_at',null) end order by ord),'[]'::jsonb)
    into facts from current_facts;
  select coalesce(jsonb_agg(to_jsonb(h) order by h.version desc),'[]'::jsonb),case when min(h.version)>1 then min(h.version) end
    into history,next_version from (select rev.version,rev.updated_at from scout_internal.company_memo_revisions rev
      where rev.memo_id=mid and (history_before is null or rev.version<history_before) order by rev.version desc limit 20) h;
  return jsonb_build_object('memo',jsonb_build_object('id',mid,'company_id',co,'title',r.title,'version',target,'latest_version',latest,
    'updated_at',r.updated_at,'visibility','private','template_version',r.template_version,'sections',r.sections,'facts',facts),
    'history',history,'next_history_before_version',next_version);
end $$;
revoke all on function scout_internal.memo_fact(uuid,uuid,uuid,uuid),public.company_memos(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function scout_internal.memo_fact(uuid,uuid,uuid,uuid),public.company_memos(uuid,uuid,jsonb) to service_role;
