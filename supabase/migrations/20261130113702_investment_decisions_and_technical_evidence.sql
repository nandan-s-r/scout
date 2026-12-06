create table public.investment_decisions (
  id uuid primary key,
  workspace_id uuid not null,
  company_id uuid not null,
  owner_user_id uuid not null references auth.users(id),
  visibility text not null default 'private' check (visibility in ('private','team')),
  current_revision integer not null default 1 check (current_revision>0),
  updated_at timestamptz not null default now(),
  unique (id,workspace_id),
  foreign key (company_id,workspace_id) references public.companies(id,workspace_id)
);
create index decisions_company on public.investment_decisions(workspace_id,company_id,updated_at desc);
create table public.investment_decision_revisions (
  decision_id uuid not null,
  workspace_id uuid not null,
  revision integer not null,
  label text not null check (label in ('pursue','watch','pass','revisit','archived')),
  rationale text not null check (length(trim(rationale)) between 1 and 3000),
  visibility text not null check (visibility in ('private','team')),
  reason_tags text[] not null default '{}',
  evidence_claim_ids uuid[] not null default '{}',
  considered_job_id uuid references public.research_jobs(id),
  profile_as_of timestamptz not null,
  research_as_of date not null,
  revisit_on date,
  revisit_trigger text,
  author_user_id uuid not null references auth.users(id),
  created_at timestamptz not null default now(),
  primary key (decision_id,revision),
  foreign key (decision_id,workspace_id) references public.investment_decisions(id,workspace_id),
  check (label <> 'revisit' or revisit_on is not null or nullif(trim(revisit_trigger),'') is not null)
);

create table public.technical_evidence (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null,
  company_id uuid not null,
  dimension text not null check(dimension in ('prototype','performance','independent_evaluation','integration','manufacturability','ip_ownership','customer_validation','engineering_dependency')),
  status text not null check(status in ('unknown','self_reported','demonstrated','independently_supported','disputed','not_applicable')),
  basis text not null check(basis in ('undetermined','measured','simulated','prototype_demo','patent_application','granted_patent','university_owned_ip','pilot','paid_customer','independent_test','other')),
  explanation text not null check(length(trim(explanation)) between 1 and 3000),
  test_conditions text,
  next_question text,
  supporting_claim_ids uuid[] not null default '{}',
  counter_claim_ids uuid[] not null default '{}',
  supersedes_id uuid unique references public.technical_evidence(id),
  assessor_id uuid not null references auth.users(id),
  assessed_at timestamptz not null default now(),
  review_by date,
  invalidated_at timestamptz,
  foreign key(company_id,workspace_id) references public.companies(id,workspace_id)
);
create unique index technical_root on public.technical_evidence(company_id,dimension) where supersedes_id is null;
create index technical_company on public.technical_evidence(workspace_id,company_id,assessed_at desc);
create index technical_support on public.technical_evidence using gin(supporting_claim_ids);
create index technical_counter on public.technical_evidence using gin(counter_claim_ids);

do $$ declare t text; begin
  foreach t in array array['investment_decisions','investment_decision_revisions','technical_evidence'] loop
    execute format('alter table public.%I enable row level security',t);
    execute format('alter table public.%I force row level security',t);
    execute format('revoke all on public.%I from public,anon,authenticated,service_role',t);
    execute format('grant select on public.%I to authenticated',t);
    execute format('grant select,insert on public.%I to service_role',t);
  end loop;
end $$;
grant update on public.investment_decisions to service_role;
create policy visible_decisions on public.investment_decisions for select to authenticated
  using(public.is_member(workspace_id) and (visibility='team' or owner_user_id=(select auth.uid())));
create policy visible_revisions on public.investment_decision_revisions for select to authenticated
  using(exists(select from public.investment_decisions d where d.id=decision_id and d.workspace_id=investment_decision_revisions.workspace_id));
create policy visible_proof on public.technical_evidence for select to authenticated using(public.is_member(workspace_id));

-- This projection reuses the existing evidence and its RLS, including claims about linked people, entities and rounds.
create view public.company_evidence_links with(security_invoker=true) as
  select c.workspace_id,c.id as claim_id,c.subject_id as company_id from public.claims c where c.subject_type='company'
  union all select c.workspace_id,c.id,l.company_id from public.claims c join public.legal_entities l
    on c.subject_type='legal_entity' and l.id=c.subject_id and l.workspace_id=c.workspace_id
  union all select c.workspace_id,c.id,f.company_id from public.claims c join public.funding_events f
    on c.subject_type='funding_event' and f.id=c.subject_id and f.workspace_id=c.workspace_id
  union all select c.workspace_id,c.id,r.company_id from public.claims c join public.company_person_roles r
    on c.subject_type='company_person_role' and r.id=c.subject_id and r.workspace_id=c.workspace_id;
revoke all on public.company_evidence_links from public,anon,authenticated;
grant select on public.company_evidence_links to authenticated,service_role;

create function public._validate_profile_evidence(ws uuid, co uuid, ids uuid[]) returns void
language plpgsql security invoker set search_path='' as $$
begin
  if cardinality(ids)>40 or exists(select from unnest(ids) x where not exists(
    select from public.company_evidence_links l join public.claim_support s on s.claim_id=l.claim_id and s.workspace_id=l.workspace_id
    where l.workspace_id=ws and l.company_id=co and l.claim_id=x)) then
    perform public._err('invalid_contract','Select linked evidence from this company');
  end if;
end $$;

create function public.decision_mutate(p_user_id uuid,p_workspace_id uuid,p_input jsonb)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare op text:=p_input->>'op'; co uuid:=(p_input->>'company_id')::uuid; did uuid:=(p_input->>'decision_id')::uuid;
  d public.investment_decisions; r public.investment_decision_revisions;
begin
  if coalesce(public._member_role(p_user_id,p_workspace_id),'') not in ('admin','analyst') then perform public._err('forbidden'); end if;
  if op='decision_create' then
    if not exists(select from public.companies where id=co and workspace_id=p_workspace_id) then perform public._err('not_found'); end if;
    insert into public.investment_decisions(id,workspace_id,company_id,owner_user_id,visibility)
    values(did,p_workspace_id,co,p_user_id,coalesce(p_input->>'visibility','private')) on conflict do nothing returning * into d;
    if not found then perform public._err('idempotency_conflict','Decision already exists'); end if;
  else
    select * into d from public.investment_decisions where id=did and workspace_id=p_workspace_id and owner_user_id=p_user_id for update;
    if not found then perform public._err('not_found'); end if;
    if d.current_revision is distinct from (p_input->>'expected_version')::int then perform public._err('idempotency_conflict','Decision changed. Refresh before editing.'); end if;
    select * into strict r from public.investment_decision_revisions where decision_id=d.id and revision=d.current_revision;
    update public.investment_decisions set current_revision=current_revision+1,updated_at=now(),
      visibility=case when op='decision_set_visibility' then p_input->>'visibility' else visibility end where id=d.id returning * into d;
  end if;
  if op in ('decision_create','decision_revise') then
    r.label:=p_input->>'label';
    r.rationale:=trim(p_input->>'rationale');
    r.reason_tags:=array(select distinct trim(v) from jsonb_array_elements_text(p_input->'reason_tags') v where trim(v)<>'');
    r.evidence_claim_ids:=array(select distinct v::uuid from jsonb_array_elements_text(p_input->'evidence_claim_ids') v);
    r.research_as_of:=(p_input->>'research_as_of')::date;
    r.revisit_on:=(p_input->>'revisit_on')::date;
    r.revisit_trigger:=nullif(trim(p_input->>'revisit_trigger'),'');
    r.considered_job_id:=(p_input->>'considered_job_id')::uuid;
    r.profile_as_of:=now();
    if r.label='revisit' and r.revisit_on is null and r.revisit_trigger is null then perform public._err('invalid_contract','A revisit date or trigger is required'); end if;
    if r.considered_job_id is not null and not exists(select from public.research_jobs j where j.id=r.considered_job_id
      and j.workspace_id=d.workspace_id and j.company_id=d.company_id and (j.visibility='workspace' or j.owner_id=p_user_id)) then
      perform public._err('not_found','Research job unavailable'); end if;
    perform public._validate_profile_evidence(d.workspace_id,d.company_id,r.evidence_claim_ids);
  elsif op='decision_archive' then r.label:='archived'; r.rationale:=trim(p_input->>'rationale');
  elsif op <> 'decision_set_visibility' then perform public._err('invalid_contract'); end if;
  insert into public.investment_decision_revisions(decision_id,workspace_id,revision,label,rationale,visibility,reason_tags,evidence_claim_ids,
    considered_job_id,profile_as_of,research_as_of,revisit_on,revisit_trigger,author_user_id)
  values(d.id,d.workspace_id,d.current_revision,r.label,r.rationale,d.visibility,r.reason_tags,r.evidence_claim_ids,r.considered_job_id,
    r.profile_as_of,r.research_as_of,r.revisit_on,r.revisit_trigger,p_user_id);
  insert into public.audit_events(workspace_id,actor_user_id,action,subject_type,subject_id) values(d.workspace_id,p_user_id,op,'decision',d.id);
  return jsonb_build_object('id',d.id,'version',d.current_revision);
end $$;

create function public.assess_technical_evidence(p_user_id uuid,p_workspace_id uuid,p_input jsonb)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare co uuid:=(p_input->>'company_id')::uuid; dim text:=p_input->>'dimension'; st text:=p_input->>'status';
  basis text:=p_input->>'basis'; prev public.technical_evidence; result uuid;
  support uuid[]:=array(select distinct x::uuid from jsonb_array_elements_text(p_input->'supporting_claim_ids') x);
  counter uuid[]:=array(select distinct x::uuid from jsonb_array_elements_text(p_input->'counter_claim_ids') x);
begin
  if coalesce(public._member_role(p_user_id,p_workspace_id),'') not in ('admin','analyst') then perform public._err('forbidden'); end if;
  perform 1 from public.companies where workspace_id=p_workspace_id and id=co for update;
  if not found then perform public._err('not_found'); end if;
  select * into prev from public.technical_evidence e where workspace_id=p_workspace_id and company_id=co and dimension=dim
    and not exists(select from public.technical_evidence later where later.supersedes_id=e.id);
  if prev.id is distinct from (p_input->>'supersedes_id')::uuid then perform public._err('idempotency_conflict','Technical assessment changed. Refresh before editing.'); end if;
  perform public._validate_profile_evidence(p_workspace_id,co,support||array(select x from unnest(counter) x except select unnest(prev.counter_claim_ids)));
  -- A retired counterclaim remains part of the historical basis even when its source is unavailable.
  counter:=array(select distinct v from unnest(counter||coalesce(prev.counter_claim_ids,'{}')) v);
  if support && counter then perform public._err('invalid_contract','Use different supporting and counter evidence'); end if;
  if st not in ('unknown','not_applicable') and cardinality(support)=0 then perform public._err('invalid_contract','Supporting evidence is required'); end if;
  if st='disputed' and cardinality(counter)=0 then perform public._err('invalid_contract','A dispute requires counter evidence'); end if;
  if st in ('self_reported','demonstrated','independently_supported') and exists(select from public.claims where id=any(support)
      and status not in ('analyst_confirmed','excerpt_grounded')) then perform public._err('invalid_contract','Check disputed or ungrounded support'); end if;
  if st='self_reported' and not exists(select from public.claims where id=any(support) and source_role='first_party') then
    perform public._err('invalid_contract','A self-reported assessment requires first-party evidence'); end if;
  if st in ('independently_supported','demonstrated') and not exists(
    select from public.claims where id=any(support) and subject_type <> 'funding_event'
      and field_path not in ('name','website','team.reported_founder','samarth.selection','samarth.programme_sector','samarth.programme')
      and field_path not like 'national_startup_awards.%' and field_path not like 'funding.%'
      and (st <> 'independently_supported' or (source_role='independent' and nullif(trim(origin_family),'') is not null))) then
    perform public._err('invalid_contract','Select technical evidence with a traceable origin appropriate to this assessment'); end if;
  if st='demonstrated' and (basis not in ('measured','prototype_demo','independent_test') or nullif(trim(p_input->>'test_conditions'),'') is null) then
    perform public._err('invalid_contract','A demonstration requires measured or observed evidence and test conditions'); end if;
  insert into public.technical_evidence(workspace_id,company_id,dimension,status,basis,explanation,test_conditions,next_question,supporting_claim_ids,counter_claim_ids,
    supersedes_id,assessor_id,review_by)
  values(p_workspace_id,co,dim,st,basis,trim(p_input->>'explanation'),p_input->>'test_conditions',p_input->>'next_question',support,counter,prev.id,p_user_id,
    (p_input->>'review_by')::date) returning id into result;
  insert into public.audit_events(workspace_id,actor_user_id,action,subject_type,subject_id) values(p_workspace_id,p_user_id,'technical_assess','technical_evidence',result);
  return jsonb_build_object('id',result);
end $$;

create function public._flag_changed_technical_basis() returns trigger language plpgsql security definer set search_path='' as $$
declare refs uuid[];
begin
  if tg_table_name='source_snapshots' then
    refs:=array(select claim_id from public.claim_support where snapshot_id=old.id);
  elsif tg_table_name='claims' then refs:=array[old.id];
  elsif tg_op='INSERT' then refs:=array[new.claim_id];
  elsif tg_op='DELETE' then refs:=array[old.claim_id];
  else refs:=array[old.claim_id,new.claim_id]; end if;
  update public.technical_evidence set invalidated_at=coalesce(invalidated_at,now())
    where supporting_claim_ids && refs or counter_claim_ids && refs;
  return null;
end $$;
create trigger flag_claim_change after update of status,value,field_path,source_role,origin_family,subject_id,reviewed_at on public.claims
  for each row when (old.* is distinct from new.*) execute function public._flag_changed_technical_basis();
create trigger flag_snapshot_change after update of canonical_url,content_hash,excerpt,retrieved_at,fetch_status on public.source_snapshots
  for each row when(old.* is distinct from new.*) execute function public._flag_changed_technical_basis();
create trigger flag_removed_claim after delete on public.claims for each row execute function public._flag_changed_technical_basis();
create trigger flag_support_change after insert or update or delete on public.claim_support for each row execute function public._flag_changed_technical_basis();
revoke all on function public._flag_changed_technical_basis(),public._validate_profile_evidence(uuid,uuid,uuid[]),
 public.decision_mutate(uuid,uuid,jsonb),public.assess_technical_evidence(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function public._validate_profile_evidence(uuid,uuid,uuid[]),public.decision_mutate(uuid,uuid,jsonb),public.assess_technical_evidence(uuid,uuid,jsonb) to service_role;

create view public.profile_evidence_options with(security_invoker=true) as
  select l.workspace_id,l.company_id,c.id,c.field_path,c.value,c.source_role,c.origin_family,c.status,
    s.quote,s.canonical_url,s.retrieved_at
  from public.company_evidence_links l join public.claims c on c.workspace_id=l.workspace_id and c.id=l.claim_id
    join lateral (select cs.quote,sn.canonical_url,sn.retrieved_at from public.claim_support cs
       join public.source_snapshots sn on sn.id=cs.snapshot_id and sn.workspace_id=cs.workspace_id
       where cs.claim_id=c.id order by sn.retrieved_at desc,cs.id limit 1) s on true;
create view public.current_investment_decisions with(security_invoker=true) as
  select d.company_id,d.owner_user_id,r.* from public.investment_decisions d join public.investment_decision_revisions r
    on r.decision_id=d.id and r.revision=d.current_revision;
create view public.current_technical_evidence with(security_invoker=true) as
  select e.*, (e.invalidated_at is not null or coalesce(e.review_by<current_date,false)) as needs_review
  from public.technical_evidence e where not exists(select from public.technical_evidence n where n.supersedes_id=e.id);
revoke all on public.profile_evidence_options,public.current_investment_decisions,public.current_technical_evidence from public,anon,authenticated;
grant select on public.profile_evidence_options,public.current_investment_decisions,public.current_technical_evidence to authenticated,service_role;
