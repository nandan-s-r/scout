-- A human-reviewed star of company records. Historical facts, notes and decisions stay
-- attached to their original IDs. Removing a link never changes its review history.
create table public.company_identity_links (
  workspace_id uuid not null,
  id uuid not null,
  alias_id uuid not null,
  canonical_id uuid not null,
  alias_claim_id uuid not null,
  canonical_claim_id uuid not null,
  basis text not null check (basis in ('shared_homepage','documented_alias','registration_identifier')),
  rationale text not null check (length(btrim(rationale)) between 3 and 1000),
  reviewer_id uuid not null references auth.users,
  created_at timestamptz not null default now(),
  removed_by uuid references auth.users, removed_at timestamptz, removal_reason text,
  primary key(workspace_id,id),
  check(alias_id<>canonical_id and alias_claim_id<>canonical_claim_id),
  foreign key(alias_id,workspace_id) references public.companies(id,workspace_id),
  foreign key(canonical_id,workspace_id) references public.companies(id,workspace_id),
  foreign key(alias_claim_id,workspace_id) references public.claims(id,workspace_id),
  foreign key(canonical_claim_id,workspace_id) references public.claims(id,workspace_id)
);
create unique index active_company_alias on public.company_identity_links(workspace_id,alias_id) where removed_at is null;
create index identity_by_canonical on public.company_identity_links(workspace_id,canonical_id);
alter table public.company_identity_links enable row level security;
alter table public.company_identity_links force row level security;
revoke all on public.company_identity_links from public,anon,authenticated;
grant select on public.company_identity_links to authenticated;
grant select,insert,update on public.company_identity_links to service_role;
create policy visible_identity_reviews on public.company_identity_links for select to authenticated using(public.is_member(workspace_id));

create view public.company_identity_members with (security_invoker=true) as
  select c.workspace_id,c.id as company_id,c.display_name,coalesce(r.canonical_id,c.id) as canonical_id
  from public.companies c left join public.company_identity_links r on r.workspace_id=c.workspace_id
    and r.alias_id=c.id and r.removed_at is null;
create view public.related_company_decisions with (security_invoker=true) as
  select profile.company_id as profile_id,origin.display_name as origin_name,d.*
  from public.current_investment_decisions d join public.company_identity_members origin
    on origin.company_id=d.company_id and origin.workspace_id=d.workspace_id
  join public.company_identity_members profile on profile.workspace_id=origin.workspace_id and profile.canonical_id=origin.canonical_id;
revoke all on public.company_identity_members,public.related_company_decisions from public,anon,authenticated;
grant select on public.company_identity_members,public.related_company_decisions to authenticated,service_role;

create function public.review_company_identity(p_user_id uuid,p_workspace_id uuid,p_input jsonb) returns jsonb
language plpgsql security invoker set search_path='' as $$
<<review_company_identity>>
declare rid uuid:=(p_input->>'link_id')::uuid; prior public.company_identity_links;
  alias_id uuid:=(p_input->>'alias_id')::uuid; canon uuid:=(p_input->>'canonical_id')::uuid;
  aid uuid:=(p_input->>'alias_claim_id')::uuid; cid uuid:=(p_input->>'canonical_claim_id')::uuid;
  why text:=btrim(p_input->>'reason'); basis text:=p_input->>'basis'; a_name text; c_name text; verified boolean;
begin
  if coalesce(public._member_role(p_user_id,p_workspace_id),'') not in ('admin','analyst') then perform public._err('forbidden'); end if;
  if coalesce(length(why),0) not between 3 and 1000 or rid is null then perform public._err('invalid_contract','Give the basis for this review'); end if;
  perform pg_advisory_xact_lock(hashtextextended('company-identity/'||p_workspace_id,0));
  perform pg_advisory_xact_lock(hashtextextended('quota/'||p_workspace_id,0));
  select * into prior from public.company_identity_links where workspace_id=p_workspace_id and id=rid;
  if p_input->>'op'='undo_identity_link' then
    if prior.id is null then perform public._err('not_found'); end if;
    if prior.removed_at is not null then
      if prior.removed_by<>p_user_id or prior.removal_reason<>why then perform public._err('idempotency_conflict'); end if;
      return jsonb_build_object('id',rid);
    else
      update public.company_identity_links set removed_at=now(),removed_by=p_user_id,removal_reason=why
        where workspace_id=p_workspace_id and id=rid;
    end if;
  elsif p_input->>'op'='link_company_identity' then
    if prior.id is not null then
      if prior.reviewer_id=p_user_id and prior.alias_id=alias_id and prior.canonical_id=canon and prior.basis=basis
        and prior.rationale=why and prior.alias_claim_id=aid and prior.canonical_claim_id=cid and prior.removed_at is null then
        return jsonb_build_object('id',rid); end if;
      perform public._err('idempotency_conflict');
    end if;
    select display_name into a_name from public.companies where workspace_id=p_workspace_id and id=alias_id;
    select display_name into c_name from public.companies where workspace_id=p_workspace_id and id=canon;
    if c_name is null or a_name is null then perform public._err('not_found'); end if;
    if alias_id=canon then perform public._err('invalid_contract','Choose two distinct records'); end if;
    if exists(select from public.company_identity_links r where r.workspace_id=p_workspace_id and r.removed_at is null
      and (r.alias_id in (review_company_identity.alias_id,canon) or r.canonical_id=review_company_identity.alias_id)) then
      perform public._err('idempotency_conflict','Resolve existing identity links before changing the canonical record'); end if;
    -- Both cited facts must be public company/registered-entity evidence, with a
    -- supported status. A shared person, name or financial amount cannot prove identity.
    with ev as (
      select links.company_id,c.id,c.field_path,c.source_role,s.quote,
        case when c.field_path='website' and c.value->>'kind'='url'
          then substring(lower(c.value->>'url') from '^https?://([a-z0-9-]+(?:[.][a-z0-9-]+)+)/?$')
          when c.field_path='name' and strpos(lower(s.quote),lower(c.value->>'text'))>0
          then substring(lower(s.quote) from 'https?://([a-z0-9-]+(?:[.][a-z0-9-]+)+)/?(?:[[:space:]]|[.,;)](?:[[:space:]]|$)|$)')
        end as homepage
      from public.company_evidence_links links join public.claims c on c.id=links.claim_id and c.workspace_id=links.workspace_id
        join public.claim_support s on s.claim_id=c.id and s.workspace_id=c.workspace_id
      where c.workspace_id=p_workspace_id and c.id in (aid,cid) and c.subject_type in ('company','legal_entity')
        and c.status in ('analyst_confirmed','excerpt_grounded')
    )
    select exists(select from ev a cross join ev b where a.id=aid and a.company_id=review_company_identity.alias_id and b.id=cid and b.company_id=canon and (
      (basis='shared_homepage' and a.homepage=b.homepage
        and a.source_role in ('official_record','first_party') and b.source_role in ('official_record','first_party')
        and a.homepage !~ '^(www[.])?(linkedin[.]com|facebook[.]com|instagram[.]com|x[.]com|github[.]com|twitter[.]com|youtube[.]com|bit[.]ly)$')
      or (basis='registration_identifier' and a.source_role='official_record' and b.source_role='official_record'
        and upper(substring(a.quote from '\m[LUlu][0-9]{5}[a-zA-Z]{2}[0-9]{4}[a-zA-Z]{3}[0-9]{6}\M'))=
            upper(substring(b.quote from '\m[LUlu][0-9]{5}[a-zA-Z]{2}[0-9]{4}[a-zA-Z]{3}[0-9]{6}\M'))
        and strpos(lower(a.quote),lower(a_name))>0 and strpos(lower(b.quote),lower(c_name))>0)
      or (basis='documented_alias' and lower(a_name)<>lower(c_name)
        and a.field_path in ('name','website','legal.incorporation_date') and b.field_path in ('name','website','legal.incorporation_date')
        and exists(select from (values (a.source_role,a.quote),(b.source_role,b.quote)) source(role,quote)
          where source.role in ('official_record','first_party')
            and source.quote ~* '(formerly|renamed|previously (known|named)|known as|trading as|operat(ing|es) as|name chang)'
            and strpos(lower(source.quote),lower(a_name))>0 and strpos(lower(source.quote),lower(c_name))>0
            and case when length(a_name)>=length(c_name)
              then strpos(replace(lower(source.quote),lower(a_name),''),lower(c_name))>0
              else strpos(replace(lower(source.quote),lower(c_name),''),lower(a_name))>0 end))
    )) into verified;
    if not verified then perform public._err('invalid_contract','Cite an identity record from each company matching the selected basis'); end if;
    insert into public.company_identity_links(workspace_id,id,alias_id,canonical_id,alias_claim_id,canonical_claim_id,basis,rationale,reviewer_id)
      values(p_workspace_id,rid,alias_id,canon,aid,cid,basis,why,p_user_id);
  else perform public._err('invalid_contract'); end if;
  insert into public.audit_events(workspace_id,actor_user_id,action,subject_type,subject_id)
    values(p_workspace_id,p_user_id,p_input->>'op','company_identity_link',rid);
  return jsonb_build_object('id',rid);
end $$;
revoke all on function public.review_company_identity(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.review_company_identity(uuid,uuid,jsonb) to service_role;

-- Preserve the originating cycle for accounting, including if this link is later
-- undone. New work targets the canonical profile; old jobs and receipts keep their IDs.
create function public._assign_reviewed_identity() returns trigger language plpgsql set search_path='' as $$
declare candidate uuid;
begin
  if new.kind<>'company_research' or new.company_id is null then return new; end if;
  perform pg_advisory_xact_lock(hashtextextended('company-identity/'||new.workspace_id,0));
  select canonical_id into candidate from public.company_identity_members where company_id=new.company_id and workspace_id=new.workspace_id;
  if candidate is null then perform public._err('not_found'); end if;
  if new.parent_job_id is null and exists(select from public.research_jobs j join public.company_identity_members m
    on m.company_id=j.company_id and m.workspace_id=j.workspace_id where j.workspace_id=new.workspace_id and m.canonical_id=candidate
    and j.kind='company_research' and j.state in ('queued','leased','running','waiting_quota')) then
    perform public._err('idempotency_conflict','Research already active for this identity'); end if;
  new.company_id:=candidate;
  return new;
end $$;
revoke all on function public._assign_reviewed_identity() from public,anon,authenticated;
create trigger assign_reviewed_identity before insert on public.research_jobs for each row execute function public._assign_reviewed_identity();

create or replace function public._budgets(j public.research_jobs) returns jsonb
language sql stable security definer set search_path='' as $$
  with members as (
    select peer.company_id from public.research_cycles original
    join public.company_identity_members root on root.company_id=original.company_id and root.workspace_id=original.workspace_id
    join public.company_identity_members peer on peer.canonical_id=root.canonical_id and peer.workspace_id=root.workspace_id
    where original.id=j.research_cycle_id and original.workspace_id=j.workspace_id
  ), cycles as (
    select c.* from public.research_cycles c join members m on m.company_id=c.company_id where c.workspace_id=j.workspace_id
  ), spent as (
    select coalesce(sum(pages_used),0) pages,coalesce(sum(searches_used),0) searches,coalesce(sum(active_ms),0) ms from cycles
  ), pending as (
    select coalesce(sum(greatest(0,extract(epoch from (least(statement_timestamp(),q.lease_expires_at)-q.active_since))*1000)),0) ms
    from public.research_jobs q where q.active_since is not null and q.workspace_id=j.workspace_id
      and (q.research_cycle_id in (select id from cycles) or q.id=j.id)
  )
  select jsonb_build_object(
    'run_pages_remaining',greatest(0,(j.limits->>'max_pages')::int-greatest(j.usage_pages,spent.pages)),
    'run_searches_remaining',greatest(0,(j.limits->>'max_searches')::int-greatest(j.usage_searches,spent.searches)),
    'run_seconds_remaining',greatest(0,(j.limits->>'max_active_seconds')::int-((greatest(j.active_ms,spent.ms)+pending.ms)/1000)::int),
    'month_searches_remaining',coalesce((select min(cap_units-reserved_units-used_units) from public.usage_budget_windows
      where workspace_id=j.workspace_id and resource='search_call' and now()>=window_start and now()<window_end),0))
    from spent,pending;
$$;

create or replace function public._enqueue_company_screens() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  candidate uuid;
  cycle_id uuid;
  requested_max integer;
  child_count integer := 0;
begin
  perform pg_advisory_xact_lock(hashtextextended('company-identity/'||new.workspace_id,0));
  select target_results into requested_max from public.research_requests where id = new.request_id;
  for candidate in
    select (array_agg(c.subject_id order by (c.subject_id=m.canonical_id) desc,c.created_at,c.id))[1] from public.claims c
    join public.company_identity_members m on m.company_id=c.subject_id and m.workspace_id=c.workspace_id
    join public.companies co on co.id = c.subject_id and co.workspace_id = c.workspace_id
    where c.job_id = new.id and c.workspace_id = new.workspace_id and c.subject_type = 'company'
      and c.field_path = 'name' and c.status in ('excerpt_grounded','analyst_confirmed')
      and exists (select 1 from public.claim_support s where s.claim_id = c.id and s.workspace_id = c.workspace_id)
    group by m.canonical_id order by min(c.created_at), m.canonical_id
    limit requested_max
  loop
    perform 1 from public.companies where id = candidate for update;
    select id into cycle_id from public.research_cycles where workspace_id = new.workspace_id
      and company_id = candidate order by created_at desc, id limit 1;
    if cycle_id is null then
      insert into public.research_cycles (workspace_id, company_id, depth, opened_by, reason)
        values (new.workspace_id, candidate, new.depth, new.owner_id, 'discovery screen')
        returning id into cycle_id;
    elsif new.depth = 'researched_profile' then
      update public.research_cycles set depth = new.depth where id = cycle_id;
    end if;
    insert into public.research_jobs (workspace_id, request_id, parent_job_id, kind, visibility,
        owner_id, depth, company_id, research_cycle_id, limits)
      values (new.workspace_id, new.request_id, new.id, 'company_research', new.visibility,
        new.owner_id, new.depth, candidate, cycle_id, public._limits_for('company_research', new.depth));
    child_count := child_count + 1;
  end loop;
  insert into public.job_events(workspace_id,job_id,event,detail)
    values(new.workspace_id,new.id,'company_screens_queued',jsonb_build_object('count',child_count));
  return new;
end $$;

create or replace function public._freeze_company_context() returns trigger
language plpgsql set search_path = '' as $$
begin
  if new.kind <> 'company_research' or new.state <> 'leased' or new.company_context is not null then
    return new;
  end if;
  select jsonb_build_object(
      'display_name', c.display_name, 'primary_domain', c.primary_domain, 'inputs_as_of', now(),
      'evidence_truncated', count(e.id) > 50,
      'evidence', coalesce(jsonb_agg(e.payload order by e.rank) filter (where e.rank <= 50), '[]'::jsonb))
    into new.company_context
    from public.companies c left join lateral (
      select claim.id, row_number() over (order by claim.created_at desc, claim.id) as rank,
        jsonb_build_object('claim_id', claim.id, 'field_path', claim.field_path, 'value', claim.value,
          'subject_type', claim.subject_type, 'subject_id', claim.subject_id, 'valid_from', claim.valid_from,
          'status', claim.status, 'snapshot_id', s.snapshot_id) as payload
      from public.claims claim
      join lateral (select support.snapshot_id from public.claim_support support
        where support.claim_id = claim.id and support.workspace_id = c.workspace_id
        order by support.id limit 1) s on true
      where claim.workspace_id = c.workspace_id and claim.status <> 'rejected' and claim.subject_type in ('company','legal_entity')
        and exists(select from public.company_evidence_links evidence
          join public.company_identity_members origin on origin.workspace_id=evidence.workspace_id and origin.company_id=evidence.company_id
          join public.company_identity_members profile on profile.workspace_id=origin.workspace_id and profile.canonical_id=origin.canonical_id
          where evidence.claim_id=claim.id and evidence.workspace_id=c.workspace_id and profile.company_id=c.id)
      order by claim.created_at desc, claim.id limit 51
    ) e on true
    where c.id = new.company_id and c.workspace_id = new.workspace_id
    group by c.id;
  return new;
end $$;

-- Acquire the identity lock before submit_research takes a company row lock, in
-- the same order used by discovery fan-out. Idempotency comparisons still use
-- the analyst's original request and original company ID.
alter function public.submit_research(uuid,uuid,jsonb) rename to _submit_research_with_cycle;
create function public.submit_research(p_user_id uuid,p_workspace_id uuid,p_request jsonb) returns jsonb
language plpgsql security invoker set search_path='' as $$
begin
  if coalesce(public._member_role(p_user_id,p_workspace_id),'') not in ('analyst','admin') then perform public._err('forbidden'); end if;
  if p_request->>'request_type'='company_research' then
    perform pg_advisory_xact_lock(hashtextextended('company-identity/'||p_workspace_id,0));
  end if;
  return public._submit_research_with_cycle(p_user_id,p_workspace_id,p_request);
end $$;
revoke all on function public.submit_research(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.submit_research(uuid,uuid,jsonb) to service_role;

create view public.company_identity_reviews with(security_invoker=true) as
  select r.*,a.display_name as alias_name,c.display_name as canonical_name,
    (ac.status in ('disputed','rejected') or cc.status in ('disputed','rejected')) as needs_review
  from public.company_identity_links r join public.companies a on a.id=r.alias_id and a.workspace_id=r.workspace_id
    join public.companies c on c.id=r.canonical_id and c.workspace_id=r.workspace_id
    join public.claims ac on ac.id=r.alias_claim_id and ac.workspace_id=r.workspace_id
    join public.claims cc on cc.id=r.canonical_claim_id and cc.workspace_id=r.workspace_id;
revoke all on public.company_identity_reviews from public,anon,authenticated;
grant select on public.company_identity_reviews to authenticated,service_role;

create view public.related_company_evidence with(security_invoker=true) as
  select profile.company_id as profile_id,origin.display_name as origin_name,e.*
  from public.profile_evidence_options e join public.company_identity_members origin
    on origin.company_id=e.company_id and origin.workspace_id=e.workspace_id
  join public.company_identity_members profile on profile.workspace_id=origin.workspace_id and profile.canonical_id=origin.canonical_id
  where profile.company_id<>origin.company_id;
revoke all on public.related_company_evidence from public,anon,authenticated;
grant select on public.related_company_evidence to authenticated,service_role;
