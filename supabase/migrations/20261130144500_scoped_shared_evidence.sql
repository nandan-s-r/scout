-- Evaluate visibility for the audience of the stored result, including when a
-- service-role RPC is performing the write on behalf of a workspace member.
create function scout_internal.readable_citations(ws uuid,ids uuid[],actor uuid) returns boolean
language sql stable security invoker set search_path='' as $$
  select not exists(select from unnest(ids) ref where not scout_internal.readable_claim(ws,ref,actor))
$$;
revoke all on function scout_internal.readable_citations(uuid,uuid[],uuid) from public,anon,authenticated;
grant execute on function scout_internal.readable_citations(uuid,uuid[],uuid) to authenticated,service_role;

-- Founder confirmation creates a workspace person/role. A historic person with
-- only private-confirmation roles is omitted, while independently recorded people
-- and people who have another public role retain their existing identity.
create index company_person_roles_by_person on public.company_person_roles(workspace_id,person_id);
create function scout_internal.workspace_person(ws uuid,pid uuid) returns boolean
language sql stable security invoker set search_path='' as $$
  select exists(select from public.people p where p.workspace_id=ws and p.id=pid) and
    (not exists(select from public.company_person_roles r where r.workspace_id=ws and r.person_id=pid)
     or exists(select from public.company_person_roles r where r.workspace_id=ws and r.person_id=pid
       and (r.founder_claim_id is null or scout_internal.readable_claim(ws,r.founder_claim_id,null))))
$$;
-- A row policy cannot discover the person's hidden roles under the caller's RLS.
create function scout_internal.member_can_read_person(ws uuid,pid uuid) returns boolean
language sql stable security definer set search_path='' as $$
  select public.is_member(ws) and scout_internal.workspace_person(ws,pid)
$$;
revoke all on function scout_internal.workspace_person(uuid,uuid),scout_internal.member_can_read_person(uuid,uuid)
  from public,anon,authenticated;
grant execute on function scout_internal.workspace_person(uuid,uuid) to service_role;
grant execute on function scout_internal.member_can_read_person(uuid,uuid) to authenticated;

alter policy member_read on public.people using(scout_internal.member_can_read_person(workspace_id,id));
alter policy member_read on public.company_person_roles using(public.is_member(workspace_id)
  and (founder_claim_id is null or scout_internal.readable_claim(workspace_id,founder_claim_id,null)));
alter policy member_read on public.professional_records using(public.is_member(workspace_id)
  and exists(select from public.company_person_roles r where r.workspace_id=professional_records.workspace_id and r.id=role_id)
  and scout_internal.readable_claim(workspace_id,claim_id,null));
alter policy visible_identity_reviews on public.company_identity_links using(public.is_member(workspace_id)
  and scout_internal.readable_claim(workspace_id,alias_claim_id,null)
  and scout_internal.readable_claim(workspace_id,canonical_claim_id,null));

create or replace view public.company_evidence_links with(security_invoker=true) as
  select c.workspace_id,c.id as claim_id,c.subject_id as company_id from public.claims c where c.subject_type='company'
  union all select c.workspace_id,c.id,l.company_id from public.claims c join public.legal_entities l
    on c.subject_type='legal_entity' and l.id=c.subject_id and l.workspace_id=c.workspace_id
  union all select c.workspace_id,c.id,f.company_id from public.claims c join public.funding_events f
    on c.subject_type='funding_event' and f.id=c.subject_id and f.workspace_id=c.workspace_id
  union all select c.workspace_id,c.id,r.company_id from public.claims c join public.company_person_roles r
    on c.subject_type='company_person_role' and r.id=c.subject_id and r.workspace_id=c.workspace_id
    and (r.founder_claim_id is null or scout_internal.readable_claim(r.workspace_id,r.founder_claim_id,null));

create or replace view public.qualification_identity_members with(security_invoker=true) as
  select c.workspace_id,c.id as company_id,coalesce(r.canonical_id,c.id) as canonical_id
  from public.companies c left join (
    select l.workspace_id,l.alias_id,l.canonical_id from public.company_identity_links l
    join public.claims ac on ac.id=l.alias_claim_id and ac.workspace_id=l.workspace_id
    join public.claims cc on cc.id=l.canonical_claim_id and cc.workspace_id=l.workspace_id
    where l.removed_at is null and ac.status in ('excerpt_grounded','analyst_confirmed')
      and cc.status in ('excerpt_grounded','analyst_confirmed')
      and scout_internal.readable_claim(l.workspace_id,l.alias_claim_id,null)
      and scout_internal.readable_claim(l.workspace_id,l.canonical_claim_id,null)
  ) r on r.workspace_id=c.workspace_id and r.alias_id=c.id;

create or replace function public.analyst_mutate(p_user_id uuid,p_workspace_id uuid,p_input jsonb)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare op text := p_input->>'op'; co uuid := (p_input->>'company_id')::uuid;
  subject uuid; subject_type text; founder public.claims; person uuid; assessment public.qualification_assessments; d public.drafts;
  evidence uuid[]; next_state text; sender uuid;
begin
  if coalesce(public._member_role(p_user_id,p_workspace_id),'') not in ('admin','analyst') then perform public._err('forbidden'); end if;
  if co is not null and not exists (select from public.companies where id=co and workspace_id=p_workspace_id) then perform public._err('not_found'); end if;
  case op
    when 'add_note' then
      insert into public.analyst_notes(workspace_id,author_id,subject_type,subject_id,body,visibility)
        values (p_workspace_id,p_user_id,'company',co,p_input->>'body',p_input->>'visibility') returning id into subject;
      subject_type := 'note';
    when 'create_shortlist' then
      insert into public.shortlists(workspace_id,owner_id,name,visibility)
        values (p_workspace_id,p_user_id,p_input->>'name',p_input->>'visibility') returning id into subject;
      subject_type := 'shortlist';
    when 'set_shortlist_member' then
      subject_type := 'shortlist';
      select id into subject from public.shortlists where id=(p_input->>'shortlist_id')::uuid and workspace_id=p_workspace_id and owner_id=p_user_id;
      if subject is null then perform public._err('not_found'); end if;
      if (p_input->>'included')::boolean then
        insert into public.shortlist_members(workspace_id,shortlist_id,company_id,added_by) values (p_workspace_id,subject,co,p_user_id)
          on conflict (shortlist_id,company_id) do nothing;
      else
        delete from public.shortlist_members where shortlist_id=subject and company_id=co;
      end if;
    when 'add_task' then
      insert into public.analyst_tasks(workspace_id,owner_id,company_id,body) values(p_workspace_id,p_user_id,co,p_input->>'body') returning id into subject;
      subject_type := 'task';
    when 'set_task_done' then
      update public.analyst_tasks set done=(p_input->>'done')::boolean where id=(p_input->>'task_id')::uuid
        and workspace_id=p_workspace_id and owner_id=p_user_id returning id into subject;
      subject_type := 'task';
    when 'review_claim' then
      if p_input->>'status' not in ('analyst_confirmed','rejected','disputed') then perform public._err('invalid_contract'); end if;
      update public.claims set status=p_input->>'status',reviewed_at=now(),reviewed_by=p_user_id,review_reason=p_input->>'reason'
        where id=(p_input->>'claim_id')::uuid and workspace_id=p_workspace_id
          and scout_internal.readable_claim(p_workspace_id,id,p_user_id) returning id into subject;
      subject_type := 'claim';
    when 'confirm_founder' then
      select * into founder from public.claims where id=(p_input->>'claim_id')::uuid and workspace_id=p_workspace_id
        and scout_internal.readable_claim(p_workspace_id,id,null) for update;
      if not found then perform public._err('not_found'); end if;
      if founder.subject_type <> 'company' or founder.field_path <> 'team.reported_founder' or founder.source_role <> 'first_party'
        or founder.value->>'kind' is distinct from 'text' or nullif(trim(founder.value->>'text'),'') is null
        or founder.status not in ('excerpt_grounded','analyst_confirmed') or not exists(select from public.claim_support where claim_id=founder.id) then
        perform public._err('invalid_contract','Choose a supported first-party founder claim');
      end if;
      select id,person_id into subject,person from public.company_person_roles where founder_claim_id=founder.id;
      if subject is not null and p_input ? 'person_id' and person<>(p_input->>'person_id')::uuid then
        perform public._err('idempotency_conflict','A different person is linked to this evidence');
      elsif subject is null then
        if p_input ? 'person_id' then
          select id into person from public.people where id=(p_input->>'person_id')::uuid and workspace_id=p_workspace_id
            and scout_internal.workspace_person(p_workspace_id,id);
          if person is null then perform public._err('not_found'); end if;
        else
          insert into public.people(workspace_id,display_name) values(p_workspace_id,trim(founder.value->>'text')) returning id into person;
        end if;
        insert into public.company_person_roles(workspace_id,company_id,person_id,title,founder_claim_id)
          values(p_workspace_id,founder.subject_id,person,'Founder',founder.id) returning id into subject;
      end if;
      subject_type := 'company_person_role';
    when 'review_qualification' then
      select * into assessment from public.qualification_assessments where id=(p_input->>'assessment_id')::uuid and workspace_id=p_workspace_id;
      if not found then perform public._err('not_found'); end if;
      if not (assessment.dimensions ? (p_input->>'dimension')) then perform public._err('invalid_contract','Unknown dimension'); end if;
      insert into public.qualification_reviews(workspace_id,assessment_id,dimension,state,reason,author_id)
        values(p_workspace_id,assessment.id,p_input->>'dimension',p_input->>'state',p_input->>'reason',p_user_id) returning id into subject;
      subject_type := 'qualification_review';
    when 'save_sender' then
      insert into public.sender_profiles(workspace_id,owner_id,sender_name,title,signature)
        values (p_workspace_id,p_user_id,p_input->>'sender_name',p_input->>'title',p_input->>'signature')
        on conflict(workspace_id,owner_id) do update set sender_name=excluded.sender_name,title=excluded.title,signature=excluded.signature returning id into subject;
      subject_type := 'sender_profile';
    else
      if op not in ('revise_draft','review_draft','archive_draft') then perform public._err('invalid_contract','Unknown action'); end if;
      select * into d from public.drafts where id=(p_input->>'draft_id')::uuid and workspace_id=p_workspace_id and owner_id=p_user_id for update;
      if not found then perform public._err('not_found'); end if;
      if d.current_revision <> (p_input->>'expected_revision')::int or d.current_revision=0 or d.state='archived' then
        perform public._err('idempotency_conflict','Draft changed or is not editable; refresh the draft');
      end if;
      sender := coalesce((p_input->>'sender_profile_id')::uuid,d.sender_profile_id);
      if sender is not null and not exists(select from public.sender_profiles where id=sender and workspace_id=p_workspace_id and (owner_id=p_user_id or visibility='team')) then
        perform public._err('not_found','Sender unavailable');
      end if;
      if op='revise_draft' then
        select array(select ref from unnest(r.evidence_claim_ids) ref
          where scout_internal.readable_claim(p_workspace_id,ref,p_user_id)) into evidence
          from public.draft_revisions r where r.draft_id=d.id and r.revision=d.current_revision;
        insert into public.draft_revisions(draft_id,workspace_id,revision,body,evidence_claim_ids,author_id)
          values(d.id,p_workspace_id,d.current_revision+1,p_input->>'body',evidence,p_user_id);
        next_state := case when sender is null then 'needs_context' else 'edited' end;
        update public.drafts set current_revision=current_revision+1,sender_profile_id=sender,state=next_state where id=d.id;
      elsif op='review_draft' then
        if not scout_internal.workspace_person(p_workspace_id,d.recipient_person_id) then perform public._err('not_found','Recipient unavailable'); end if;
        if sender is null then perform public._err('invalid_contract','Provide sender details before review'); end if;
        if not exists(select from public.draft_revisions where draft_id=d.id and revision=d.current_revision and cardinality(evidence_claim_ids)>0) then
          perform public._err('invalid_contract','Request a new draft with room for supporting evidence');
        end if;
        if exists(select from public.draft_revisions r cross join unnest(r.evidence_claim_ids) e(claim_id)
          left join public.claims c on c.id=e.claim_id where r.draft_id=d.id and r.revision=d.current_revision
          and (not scout_internal.readable_claim(p_workspace_id,e.claim_id,p_user_id)
            or coalesce(c.status,'') not in ('excerpt_grounded','analyst_confirmed'))) then
          perform public._err('invalid_contract','Selected evidence requires review');
        end if;
        update public.drafts set state='reviewed' where id=d.id;
      else
        update public.drafts set state='archived' where id=d.id;
      end if;
      subject := d.id; subject_type := 'draft';
  end case;
  if subject is null then perform public._err('not_found'); end if;
  insert into public.audit_events(workspace_id,actor_user_id,action,subject_type,subject_id,detail)
    values(p_workspace_id,p_user_id,op,subject_type,subject,
      case when op='review_claim' then jsonb_build_object('status',p_input->>'status','reason',p_input->>'reason')
           when op in ('revise_draft','review_draft','archive_draft') then jsonb_build_object('previous_revision',d.current_revision)
           else '{}'::jsonb end);
  return jsonb_build_object('id',subject) || case when op='confirm_founder' then jsonb_build_object('person_id',person) else '{}'::jsonb end;
end $$;

create or replace function public.review_company_identity(p_user_id uuid,p_workspace_id uuid,p_input jsonb) returns jsonb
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
    if prior.id is null or not scout_internal.readable_citations(p_workspace_id,
        array[prior.alias_claim_id,prior.canonical_claim_id],p_user_id) then perform public._err('not_found'); end if;
    if prior.removed_at is not null then
      if prior.removed_by<>p_user_id or prior.removal_reason<>why then perform public._err('idempotency_conflict'); end if;
      return jsonb_build_object('id',rid);
    else
      update public.company_identity_links set removed_at=now(),removed_by=p_user_id,removal_reason=why
        where workspace_id=p_workspace_id and id=rid;
    end if;
  elsif p_input->>'op'='link_company_identity' then
    if not scout_internal.readable_citations(p_workspace_id,array[aid,cid],null) then
      perform public._err('invalid_contract','Select workspace-visible identity evidence from each company'); end if;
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

create or replace function public._validate_profile_evidence(ws uuid, co uuid, ids uuid[], actor uuid) returns void
language plpgsql security invoker set search_path='' as $$
begin
  if cardinality(ids)>40 or not scout_internal.readable_citations(ws,ids,actor) or exists(select from unnest(ids) x where not exists(
    select from public.company_evidence_links l join public.claim_support s on s.claim_id=l.claim_id and s.workspace_id=l.workspace_id
    where l.workspace_id=ws and l.company_id=co and l.claim_id=x)) then
    perform public._err('invalid_contract','Select linked evidence from this company');
  end if;
end $$;

revoke all on function public._validate_profile_evidence(uuid,uuid,uuid[],uuid) from public,anon,authenticated;
grant execute on function public._validate_profile_evidence(uuid,uuid,uuid[],uuid) to service_role;
create or replace function public._validate_profile_evidence(ws uuid,co uuid,ids uuid[]) returns void
language sql security invoker set search_path='' as $$
  select public._validate_profile_evidence(ws,co,ids,null)
$$;

create or replace function public.decision_mutate(p_user_id uuid,p_workspace_id uuid,p_input jsonb)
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
  elsif op='decision_archive' then r.label:='archived'; r.rationale:=trim(p_input->>'rationale');
  elsif op <> 'decision_set_visibility' then perform public._err('invalid_contract'); end if;
  if op in ('decision_create','decision_revise') then
    perform public._validate_profile_evidence(d.workspace_id,d.company_id,r.evidence_claim_ids,
      case when d.visibility='private' then d.owner_user_id end);
  end if;
  -- The owner can always withdraw team access, including from legacy decisions
  -- with retired or now-private evidence. Every widening or new judgment is scoped.
  if op<>'decision_set_visibility' or d.visibility<>'private' then
    if not scout_internal.readable_job(d.workspace_id,r.considered_job_id,case when d.visibility='private' then d.owner_user_id end) then
      perform public._err('not_found','Research job unavailable'); end if;
    if op not in ('decision_create','decision_revise') and not scout_internal.readable_citations(d.workspace_id,
        r.evidence_claim_ids,case when d.visibility='private' then d.owner_user_id end) then
      perform public._err('invalid_contract','Cited evidence is unavailable to this audience'); end if;
  end if;
  -- Sharing publishes the complete revision history. Earlier private citations
  -- and private considered jobs remain private even if a later edit omitted them.
  if op='decision_set_visibility' and d.visibility='team' and exists(select from public.investment_decision_revisions h
    where h.decision_id=d.id and (not scout_internal.readable_job(d.workspace_id,h.considered_job_id,null)
      or not scout_internal.readable_citations(d.workspace_id,h.evidence_claim_ids,null))) then
    perform public._err('invalid_contract','Decision history contains evidence unavailable to the team'); end if;
  insert into public.investment_decision_revisions(decision_id,workspace_id,revision,label,rationale,visibility,reason_tags,evidence_claim_ids,
    considered_job_id,profile_as_of,research_as_of,revisit_on,revisit_trigger,author_user_id)
  values(d.id,d.workspace_id,d.current_revision,r.label,r.rationale,d.visibility,r.reason_tags,r.evidence_claim_ids,r.considered_job_id,
    r.profile_as_of,r.research_as_of,r.revisit_on,r.revisit_trigger,p_user_id);
  insert into public.audit_events(workspace_id,actor_user_id,action,subject_type,subject_id) values(d.workspace_id,p_user_id,op,'decision',d.id);
  return jsonb_build_object('id',d.id,'version',d.current_revision);
end $$;

create or replace function public.assess_technical_evidence(p_user_id uuid,p_workspace_id uuid,p_input jsonb)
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
  if not scout_internal.readable_citations(p_workspace_id,counter,null) then
    perform public._err('invalid_contract','Counter evidence is unavailable to the workspace'); end if;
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

-- Apply the same audience rule to archived data and later changes to a source job.
-- Intentional sharing still includes older revisions that have shareable evidence.
-- Check the current revision under owner privileges so the parent's RLS does
-- not recurse through the revisions policy. Bind browser access to membership.
create function scout_internal.member_can_read_decision(ws uuid,did uuid) returns boolean
language sql stable security definer set search_path='' as $$
  select public.is_member(ws) and exists(select from public.investment_decisions d
    join public.investment_decision_revisions r on r.decision_id=d.id and r.revision=d.current_revision
    where d.workspace_id=ws and d.id=did and (d.owner_user_id=auth.uid() or d.visibility='team')
      and scout_internal.readable_job(ws,r.considered_job_id,case when d.owner_user_id=auth.uid() then d.owner_user_id end)
      and scout_internal.readable_citations(ws,r.evidence_claim_ids,case when d.owner_user_id=auth.uid() then d.owner_user_id end))
$$;
revoke all on function scout_internal.member_can_read_decision(uuid,uuid) from public,anon,authenticated;
grant execute on function scout_internal.member_can_read_decision(uuid,uuid) to authenticated;
alter policy visible_decisions on public.investment_decisions using(scout_internal.member_can_read_decision(workspace_id,id));
alter policy visible_revisions on public.investment_decision_revisions using(
  exists(select from public.investment_decisions d where d.id=decision_id and d.workspace_id=investment_decision_revisions.workspace_id
    and scout_internal.readable_job(d.workspace_id,considered_job_id,case when d.owner_user_id=(select auth.uid()) then d.owner_user_id end)
    and scout_internal.readable_citations(d.workspace_id,evidence_claim_ids,case when d.owner_user_id=(select auth.uid()) then d.owner_user_id end)));
alter policy visible_proof on public.technical_evidence using(public.is_member(workspace_id)
  and scout_internal.readable_citations(workspace_id,supporting_claim_ids||counter_claim_ids,null));

-- Hidden newer assessments must still supersede older visible assessments.
create function scout_internal.member_has_current_technical(ws uuid,eid uuid) returns boolean
language sql stable security definer set search_path='' as $$
  select public.is_member(ws) and exists(select from public.technical_evidence e where e.workspace_id=ws and e.id=eid
    and scout_internal.readable_citations(ws,e.supporting_claim_ids||e.counter_claim_ids,null)
    and not exists(select from public.technical_evidence later where later.supersedes_id=eid))
$$;
revoke all on function scout_internal.member_has_current_technical(uuid,uuid) from public,anon,authenticated;
grant execute on function scout_internal.member_has_current_technical(uuid,uuid) to authenticated,service_role;
create or replace view public.current_technical_evidence with(security_invoker=true) as
  select e.*, (e.invalidated_at is not null or coalesce(e.review_by<current_date,false)) as needs_review
  from public.technical_evidence e where scout_internal.readable_citations(e.workspace_id,e.supporting_claim_ids||e.counter_claim_ids,null)
    and case when (select auth.uid()) is null then
    not exists(select from public.technical_evidence later where later.supersedes_id=e.id)
    else scout_internal.member_has_current_technical(e.workspace_id,e.id) end;

create or replace function public.record_professional_evidence(p_user_id uuid,p_workspace_id uuid,p_input jsonb) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare
  role_id uuid := (p_input->>'role_id')::uuid;
  k uuid := (p_input->>'idempotency_key')::uuid;
  h bytea := sha256(convert_to(p_input::text,'UTF8'));
  cat text := p_input->>'category'; detail text := btrim(p_input->>'detail');
  src text := p_input->>'source_url'; citation text := p_input->>'quote';
  observed timestamptz := (p_input->>'observed_at')::timestamptz;
  pub date := (p_input->>'published_on')::date;
  started date := (p_input->>'started_on')::date; ended date := (p_input->>'ended_on')::date;
  reason text := btrim(p_input->>'reason'); r public.professional_records;
  snap uuid := gen_random_uuid(); cid uuid; fid text;
begin
  if coalesce(public._member_role(p_user_id,p_workspace_id),'') not in ('admin','analyst') then perform public._err('forbidden'); end if;
  if not exists(select from public.company_person_roles cp where cp.id=role_id and cp.workspace_id=p_workspace_id
    and cp.person_id=(p_input->>'person_id')::uuid
    and (cp.founder_claim_id is null or scout_internal.readable_claim(p_workspace_id,cp.founder_claim_id,null))) then perform public._err('not_found'); end if;
  if cat not in ('employment','education','prior_venture','publication','patent','technical_work','professional_page','published_work_email','company_inbox')
    or coalesce(p_input->>'source_role','') not in ('first_party','independent','official_record','syndicated','unknown')
    or coalesce(length(detail),0) not between 1 and 400 or coalesce(length(citation),0) not between 1 and 1200
    or coalesce(length(reason),0) not between 3 and 1000 or strpos(lower(citation),lower(detail))=0
    or observed is null or observed>clock_timestamp()+interval '5 minutes' or pub>(observed at time zone 'UTC')::date
    or ended<started or k is null or coalesce(src,'') !~ '^https?://[[:alnum:].-]+(:[0-9]+)?([/?#][^[:space:]]*)?$'
    then perform public._err('invalid_contract','Enter a dated public source and a detail found in its quote'); end if;
  if cat in ('published_work_email','company_inbox') and detail !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$'
    then perform public._err('invalid_contract','Enter one published business address'); end if;
  if cat='professional_page' and detail !~ '^https?://[[:alnum:].-]+([/?#][^[:space:]]*)?$'
    then perform public._err('invalid_contract','Enter a public professional URL'); end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text || p_user_id::text || k::text,0));
  select * into r from public.professional_records where workspace_id=p_workspace_id and author_id=p_user_id and request_key=k;
  if found then
    if r.input_hash<>h then perform public._err('idempotency_conflict'); end if;
    return jsonb_build_object('id',r.id,'claim_id',r.claim_id,'replayed',true);
  end if;
  insert into public.source_snapshots(id,workspace_id,source_id,canonical_url,final_url,fetch_status,retrieved_at,
      published_at,source_family,parser_version,excerpt,extraction_status)
    values(snap,p_workspace_id,'analyst_citation',src,src,'manual_observation',observed,pub::timestamp at time zone 'UTC',
      'analyst_entered_citation','professional-record-v1',citation,'extracted');
  fid := case when cat in ('professional_page','published_work_email','company_inbox') then 'contact.' else 'career.' end || cat;
  insert into public.claims(workspace_id,subject_type,subject_id,field_path,value,status,source_role,
      extractor_version,grounding_checked_by,reviewed_by,reviewed_at,review_reason,event_date)
    values(p_workspace_id,'company_person_role',role_id,fid,jsonb_build_object('kind','text','text',detail),
      'analyst_confirmed',p_input->>'source_role','professional-record-v1','analyst',p_user_id,now(),reason,started)
    returning id into cid;
  insert into public.claim_support(workspace_id,claim_id,snapshot_id,quote,start_offset,end_offset)
    values(p_workspace_id,cid,snap,citation,0,length(citation));
  insert into public.professional_records(workspace_id,role_id,claim_id,category,started_on,ended_on,author_id,request_key,input_hash)
    values(p_workspace_id,role_id,cid,cat,started,ended,p_user_id,k,h) returning * into r;
  insert into public.audit_events(workspace_id,actor_user_id,action,subject_type,subject_id)
    values(p_workspace_id,p_user_id,'professional_record_added','company_person_role',role_id);
  return jsonb_build_object('id',r.id,'claim_id',cid,'replayed',false);
end $$;

create or replace function public.request_draft(p_user_id uuid,p_workspace_id uuid,p_request jsonb)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare previous public.research_requests; d public.drafts; req_id uuid; jid uuid;
  recipient uuid := (p_request->>'recipient_person_id')::uuid; sender uuid := (p_request->>'sender_profile_id')::uuid;
  ids uuid[] := array(select jsonb_array_elements_text(p_request->'evidence_claim_ids')::uuid);
  mv uuid;
begin
  if coalesce(public._member_role(p_user_id,p_workspace_id),'') not in ('admin','analyst') then perform public._err('forbidden'); end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text || p_user_id::text || (p_request->>'idempotency_key'),0));
  select * into previous from public.research_requests where workspace_id=p_workspace_id
    and author_id=p_user_id and idempotency_key=(p_request->>'idempotency_key')::uuid;
  if found then
    if previous.request_type <> 'draft' or previous.submitted_input is distinct from p_request then
      perform public._err('idempotency_conflict','Request key already used for different input');
    end if;
    select x.* into strict d from public.drafts x join public.research_jobs j on j.id=x.job_id where j.request_id=previous.id;
    return jsonb_build_object('draft_id',d.id,'job_id',d.job_id,'state',d.state,'replayed',true);
  end if;
  if not scout_internal.workspace_person(p_workspace_id,recipient) then perform public._err('not_found','Recipient not found'); end if;
  if sender is not null and not exists(select from public.sender_profiles where id=sender and workspace_id=p_workspace_id and (owner_id=p_user_id or visibility='team')) then
    perform public._err('not_found','Sender profile not available');
  end if;
  if cardinality(ids) not between 1 and 20 or not scout_internal.readable_citations(p_workspace_id,ids,p_user_id) or (select count(*) from public.claims c where c.workspace_id=p_workspace_id and c.id=any(ids)
     and c.status in ('excerpt_grounded','analyst_confirmed') and exists(select from public.claim_support s where s.claim_id=c.id)) <> cardinality(ids) then
    perform public._err('invalid_contract','Select distinct supported evidence from this workspace');
  end if;
  select id into mv from public.mandate_versions where workspace_id=p_workspace_id and is_current;
  if mv is null then perform public._err('unavailable','No current mandate'); end if;
  insert into public.research_requests(workspace_id,author_id,request_type,depth,query,mandate_version_id,idempotency_key,submitted_input)
    values (p_workspace_id,p_user_id,'draft','quick_screen','Prepare private outreach draft',mv,(p_request->>'idempotency_key')::uuid,p_request) returning id into req_id;
  insert into public.research_jobs(workspace_id,request_id,kind,visibility,owner_id,depth,limits)
    values (p_workspace_id,req_id,'draft','private',p_user_id,'quick_screen','{}') returning id into jid;
  insert into public.drafts(workspace_id,owner_id,recipient_person_id,sender_profile_id,goal,format,inputs,job_id)
    values (p_workspace_id,p_user_id,recipient,sender,p_request->>'goal',p_request->>'format',p_request,jid) returning * into d;
  insert into public.audit_events(workspace_id,actor_user_id,action,subject_type,subject_id) values (p_workspace_id,p_user_id,'draft_requested','draft',d.id);
  return jsonb_build_object('draft_id',d.id,'job_id',jid,'state',d.state,'replayed',false);
end $$;

create or replace function public._claim_available(p_worker_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare ws uuid := public._worker_ws(p_worker_id); d public.drafts; recipient text; sig text;
  evidence text; rendered text; ids uuid[]; next_state text; quote_row record;
  used_ids uuid[] := '{}'; excerpt_words text[]; remaining int; clipped text; greeting text; signoff text;
  context_line text; intro text; ready boolean;
begin
  select x.* into d from public.drafts x join public.research_jobs j on x.job_id=j.id
    where x.workspace_id=ws and j.state='queued' and not j.cancel_requested and x.state='requested'
    order by j.created_at,j.id limit 1 for update of j,x skip locked;
  if found then
    ids := array(select jsonb_array_elements_text(d.inputs->'evidence_claim_ids')::uuid);
    select display_name into recipient from public.people where id=d.recipient_person_id and workspace_id=ws
      and scout_internal.workspace_person(ws,id);
    select signature into sig from public.sender_profiles where id=d.sender_profile_id and workspace_id=ws and (owner_id=d.owner_id or visibility='team');
    -- Only include text backed by selected claims. Keep revisions short enough to use in the chosen channel.
    greeting := case when d.format='short_note' then recipient || ','
      when lower(d.inputs->>'tone') in ('formal','professional') then 'Dear ' || recipient || ','
      else 'Hi ' || recipient || ',' end;
    context_line := nullif(trim(d.inputs->>'relationship_context'),'');
    signoff := case when d.format='email' then 'Best,' || E'\n' else '' end || coalesce(sig,'[Your signature]');
    intro := case when d.format='email' then 'I came across this in my research:' else 'From my research:' end;
    remaining := coalesce((d.inputs->>'max_words')::int, case d.format when 'short_note' then 70 when 'linkedin_message' then 100 else 180 end)
      - cardinality(regexp_split_to_array(trim(concat_ws(' ',greeting,context_line,intro,d.goal,signoff)), E'\\s+'));
    for quote_row in select c.id, e.quote from unnest(ids) with ordinality i(id,ord)
      join public.claims c on c.id=i.id and c.workspace_id=ws and c.status in ('excerpt_grounded','analyst_confirmed')
      cross join lateral (select quote from public.claim_support where claim_id=c.id order by id limit 1) e
      order by i.ord loop
      exit when remaining < 1;
      excerpt_words := regexp_split_to_array(trim(quote_row.quote), E'\\s+');
      clipped := array_to_string(excerpt_words[1:least(remaining,36)],' ');
      if cardinality(excerpt_words) > least(remaining,36) then clipped := clipped || '…'; end if;
      evidence := concat_ws(E'\n', evidence, '“' || clipped || '”');
      remaining := remaining - least(cardinality(excerpt_words),36);
      used_ids := array_append(used_ids,quote_row.id);
    end loop;
    ready := evidence is not null and sig is not null;
    if recipient is null or not scout_internal.readable_citations(ws,ids,d.owner_id)
       or coalesce(public._member_role(d.owner_id,ws),'') not in ('analyst','admin') or
       (select count(*) from public.claims where id=any(ids) and status in ('excerpt_grounded','analyst_confirmed')) <> cardinality(ids) then
      update public.drafts set state='needs_context' where id=d.id;
      update public.research_jobs set state='partial',finished_at=now(),updated_at=now(),missing_work=array['Request or evidence requires review'] where id=d.job_id;
    else
      rendered := concat_ws(E'\n\n',greeting,context_line,
        case when evidence is not null then intro || E'\n' || evidence end,d.goal,signoff);
      next_state := case when ready then 'review_required' else 'needs_context' end;
      insert into public.draft_revisions(draft_id,workspace_id,revision,body,evidence_claim_ids,generator_version)
        values(d.id,ws,1,rendered,used_ids,'cited-template-v1');
      update public.drafts set state=next_state,current_revision=1 where id=d.id;
      update public.research_jobs set state='completed',finished_at=now(),updated_at=now(),outcome_summary='Private draft prepared for review' where id=d.job_id;
    end if;
    insert into public.job_events(workspace_id,job_id,event) values(ws,d.job_id,'draft_processed');
  end if;
  return public._claim_research(p_worker_id);
end $$;
