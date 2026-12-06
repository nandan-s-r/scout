-- Keep the submitted input as the idempotency contract and the resolved request
-- fields as the immutable instructions delivered to this job.
alter function public.submit_research(uuid,uuid,jsonb) rename to _submit_company_research;
create function public.submit_research(p_user_id uuid,p_workspace_id uuid,p_request jsonb)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare origin record; effective jsonb := p_request; result jsonb;
begin
  if not p_request ? 'continuation_assessment_id' then
    return public._submit_company_research(p_user_id,p_workspace_id,p_request);
  end if;
  if coalesce(public._member_role(p_user_id,p_workspace_id),'') not in ('analyst','admin') then perform public._err('forbidden'); end if;
  if p_request->>'request_type' is distinct from 'company_research' or p_request->>'depth' is distinct from 'researched_profile'
    then perform public._err('invalid_contract','Choose a company profile for continuation'); end if;
  perform pg_advisory_xact_lock(hashtextextended('company-identity/'||p_workspace_id,0));
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text||p_user_id::text||(p_request->>'idempotency_key'),0));
  if exists(select from public.research_requests where workspace_id=p_workspace_id and author_id=p_user_id
      and idempotency_key=(p_request->>'idempotency_key')::uuid) then
    return public._submit_company_research(p_user_id,p_workspace_id,p_request);
  end if;
  select r.query,r.sector,r.subtheme,r.stages,j.visibility into origin from public.qualification_assessments a
    join public.research_jobs j on j.id=a.job_id and j.workspace_id=a.workspace_id
    join public.research_requests r on r.id=j.request_id and r.workspace_id=j.workspace_id
    where a.id=(p_request->>'continuation_assessment_id')::uuid and a.company_id=(p_request->>'company_id')::uuid
      and a.workspace_id=p_workspace_id and (j.visibility='workspace' or j.owner_id=p_user_id);
  if not found then perform public._err('not_found','Source assessment unavailable'); end if;
  if coalesce(nullif(btrim(p_request->>'query'),''),nullif(btrim(p_request->>'subtheme'),''),nullif(btrim(p_request->>'sector'),'')) is null then
    effective := effective||jsonb_build_object('query',origin.query,'sector',origin.sector,'subtheme',origin.subtheme);
  elsif not effective ? 'query' then
    effective := effective||jsonb_build_object('query',coalesce(nullif(btrim(effective->>'subtheme'),''),effective->>'sector'));
  end if;
  if not effective ? 'stages' then effective := effective||jsonb_build_object('stages',origin.stages); end if;
  result := public._submit_company_research(p_user_id,p_workspace_id,effective);
  update public.research_requests set submitted_input=p_request where workspace_id=p_workspace_id and id=(result->>'request_id')::uuid;
  if origin.visibility='private' then
    update public.research_jobs set visibility='private' where workspace_id=p_workspace_id and id=(result->>'job_id')::uuid;
  end if;
  return result;
end $$;
revoke all on function public.submit_research(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.submit_research(uuid,uuid,jsonb) to service_role;

alter table public.claims add column topic_sector text check(topic_sector is null or
  (field_path='subtheme.relevance' and length(btrim(topic_sector)) between 1 and 100));
create function public._record_topic_sector() returns trigger language plpgsql security invoker set search_path='' as $$
begin
  if new.input->>'field' is distinct from 'subtheme.relevance'
    or coalesce(length(btrim(new.input->>'topic_sector')),0) not between 1 and 100 then perform public._err('invalid_contract','Specify a sector for a subtheme claim'); end if;
  if new.claim_id is not null then
    update public.claims set topic_sector=btrim(new.input->>'topic_sector') where workspace_id=new.workspace_id and id=new.claim_id;
  end if;
  return new;
end $$;
revoke all on function public._record_topic_sector() from public,anon,authenticated;
create trigger record_topic_sector after insert on public.analyst_evidence_entries for each row
  when (new.input ? 'topic_sector') execute function public._record_topic_sector();

-- Match literal topic labels (including order and qualifiers) independently of
-- provider/discovery vocabulary. Scope compound requests by their sector too.
create schema if not exists scout_internal;
revoke all on schema scout_internal from public,anon;
grant usage on schema scout_internal to authenticated,service_role;
create function scout_internal.topic_label(v text) returns text language sql immutable parallel safe set search_path='' as $$
  select nullif(btrim(regexp_replace(lower(v),'[[:space:]]+',' ','g')),'')
$$;
revoke all on function scout_internal.topic_label(text) from public,anon,authenticated;
grant execute on function scout_internal.topic_label(text) to authenticated,service_role;

create view public.assessment_research_topics with(security_invoker=true) as
  select a.workspace_id,a.id as assessment_id,r.query,r.sector,r.subtheme from public.qualification_assessments a
  join public.research_jobs j on j.id=a.job_id and j.workspace_id=a.workspace_id
  join public.research_requests r on r.id=j.request_id and r.workspace_id=j.workspace_id;
revoke all on public.assessment_research_topics from public,anon,authenticated;
grant select on public.assessment_research_topics to authenticated,service_role;

create view public.assessment_topic_evidence with(security_invoker=true) as
select e.*,a.id as assessment_id,
  (e.field_path='subtheme.relevance' or (a.dimensions->'subtheme_relevance'->'evidence_claim_keys') ? e.id::text) as supports_positive
from public.qualification_assessments a
join public.research_jobs j on j.id=a.job_id and j.workspace_id=a.workspace_id
join public.research_requests r on r.id=j.request_id and r.workspace_id=j.workspace_id
join public.qualification_evidence_options e on e.workspace_id=a.workspace_id and e.company_id=a.company_id and e.dimension='subtheme_relevance'
join public.claims c on c.id=e.id and c.workspace_id=e.workspace_id
where case when e.field_path='subtheme.relevance' then
  e.status='analyst_confirmed' and c.value->>'kind'='text'
  and scout_internal.topic_label(c.value->>'text')=coalesce(scout_internal.topic_label(r.subtheme),scout_internal.topic_label(r.sector),scout_internal.topic_label(r.query))
  and scout_internal.topic_label(c.topic_sector) is not distinct from case when scout_internal.topic_label(r.subtheme) is not null then scout_internal.topic_label(r.sector) end
else true end;
revoke all on public.assessment_topic_evidence from public,anon,authenticated;
grant select on public.assessment_topic_evidence to authenticated,service_role;

-- A review belongs to an assessment. Validate positive topical evidence before
-- writing its decision, including fresh matching manual citations created later.
alter function public.review_qualification(uuid,uuid,jsonb) rename to _review_identity_qualification;
create function public.review_qualification(p_user_id uuid,p_workspace_id uuid,p_input jsonb)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare result jsonb; source_assessment uuid:=(p_input->>'assessment_id')::uuid;
begin
  result := public._review_identity_qualification(p_user_id,p_workspace_id,p_input);
  if p_input->>'dimension'='subtheme_relevance' and p_input->>'state' in ('pass','fail') and exists(
    select from jsonb_array_elements_text(p_input->'evidence_claim_ids') selected(id)
    where not exists(select from public.assessment_topic_evidence e join public.qualification_assessments a on a.id=e.assessment_id
      join public.research_jobs j on j.id=a.job_id and j.workspace_id=a.workspace_id
      where e.workspace_id=p_workspace_id and e.assessment_id=source_assessment and e.id=selected.id::uuid
        and (j.visibility='workspace' or j.owner_id=p_user_id) and (p_input->>'state'='fail' or e.supports_positive))) then
    perform public._err('invalid_contract','Select evidence for the topic on this assessment'); end if;
  return result;
end $$;
revoke all on function public.review_qualification(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.review_qualification(uuid,uuid,jsonb) to service_role;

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
          'status', claim.status, 'snapshot_id', s.snapshot_id) || jsonb_strip_nulls(jsonb_build_object('topic_sector',claim.topic_sector)) as payload
      from public.claims claim
      join lateral (select support.snapshot_id from public.claim_support support
        where support.claim_id = claim.id and support.workspace_id = c.workspace_id
        order by support.id limit 1) s on true
      where claim.workspace_id = c.workspace_id and claim.status <> 'rejected' and claim.subject_type in ('company','legal_entity')
        and exists(select from public.company_evidence_links evidence
          join public.qualification_identity_members origin on origin.workspace_id=evidence.workspace_id and origin.company_id=evidence.company_id
          join public.qualification_identity_members profile on profile.workspace_id=origin.workspace_id and profile.canonical_id=origin.canonical_id
          where evidence.claim_id=claim.id and evidence.workspace_id=c.workspace_id and profile.company_id=c.id)
      order by claim.created_at desc, claim.id limit 51
    ) e on true
    where c.id = new.company_id and c.workspace_id = new.workspace_id
    group by c.id;
  return new;
end $$;

create or replace view public.company_screening_results with (security_invoker=true) as
select c.workspace_id,c.id,c.display_name,c.primary_domain,c.updated_at,a.id as assessment_id,a.assessed_at,a.research_as_of,
  a.job_id,j.depth,coalesce(d.dimensions,'{}'::jsonb) as dimensions,coalesce(d.reviewed_passes,0) as reviewed_passes,
  case when a.id is null then 'Discovered'
    when d.failed then 'Outside mandate'
    when not coalesce(d.identity_pass,false) then 'Unresolved identity'
    when d.reviewed_passes=6 and j.kind='company_research' and j.depth='researched_profile'
      and j.state in ('partial','completed') and m.is_current then 'Reviewed qualified'
    when d.all_pass then 'Mandate dimensions pass'
    else 'Possible fit' end as bucket
from public.companies c
left join lateral (select a.* from public.qualification_assessments a where a.workspace_id=c.workspace_id
  and a.company_id=c.id order by a.created_at desc,a.id desc limit 1) a on true
left join public.research_jobs j on j.id=a.job_id and j.workspace_id=c.workspace_id
left join public.mandate_versions m on m.id=a.mandate_version_id and m.workspace_id=c.workspace_id
left join lateral (
  select jsonb_object_agg(k.dimension, coalesce(a.dimensions->k.dimension,'{}'::jsonb) ||
      jsonb_build_object('state',s.state,'reasons',case when r.id is null and lost_basis.value then jsonb_build_array('A cited claim no longer supports this assessment')
        when r.id is null then coalesce(a.dimensions->k.dimension->'reasons','[]'::jsonb)
        when s.state='review' and r.state in ('pass','fail') then jsonb_build_array('Review the current evidence and research checks',r.reason)
        else jsonb_build_array(r.reason) end)) as dimensions,
    count(*) filter(where r.state='pass' and s.state='pass' and valid.ready) as reviewed_passes,
    bool_or(s.state='fail') as failed, bool_and(s.state='pass') as all_pass,
    bool_or(k.dimension='company_identity' and s.state='pass') as identity_pass
  from (values ('company_identity'),('india_base'),('incorporation_age'),('current_stage'),('subtheme_relevance'),('product_startup')) k(dimension)
  left join lateral (select r.* from public.qualification_reviews r where r.assessment_id=a.id and r.workspace_id=c.workspace_id
    and r.dimension=k.dimension order by r.created_at desc,r.id desc limit 1) r on true
  cross join lateral (select r.invalidated_at is null and cardinality(r.evidence_claim_ids)>0
    and not exists(select 1 from unnest(r.evidence_claim_ids) x where not exists(
      select 1 from public.qualification_evidence_options e where e.workspace_id=c.workspace_id and e.company_id=c.id and e.dimension=k.dimension and e.id=x
    )) and (k.dimension<>'subtheme_relevance' or r.state not in ('pass','fail') or not exists(
      select from unnest(r.evidence_claim_ids) selected(id) where not exists(select from public.assessment_topic_evidence e
        where e.workspace_id=c.workspace_id and e.assessment_id=a.id and e.id=selected.id and (r.state='fail' or e.supports_positive)))) as ready) valid
  cross join lateral (select exists(
    select from jsonb_array_elements_text(a.dimensions->k.dimension->'evidence_claim_keys') basis(id)
    join public.company_evidence_links original on original.workspace_id=c.workspace_id and original.claim_id=case when pg_input_is_valid(basis.id,'uuid') then basis.id::uuid end
    where original.company_id<>c.id and not exists(select from public.qualification_evidence_links eligible
      where eligible.workspace_id=c.workspace_id and eligible.company_id=c.id and eligible.claim_id=original.claim_id)
  ) or (k.dimension='subtheme_relevance' and a.dimensions->k.dimension->>'state'='pass' and exists(
    select from jsonb_array_elements_text(a.dimensions->k.dimension->'evidence_claim_keys') selected(id)
    join public.claims basis on basis.workspace_id=c.workspace_id and basis.id=case when pg_input_is_valid(selected.id,'uuid') then selected.id::uuid end
    where basis.field_path='subtheme.relevance' and not exists(select from public.assessment_topic_evidence e
      where e.workspace_id=c.workspace_id and e.assessment_id=a.id and e.id=basis.id)
  )) as value) lost_basis
  cross join lateral (select case
    when r.id is null and lost_basis.value then 'review'
    when r.id is null then coalesce(a.dimensions->k.dimension->>'state','unknown')
    when r.invalidated_at is not null then 'review'
    when r.state in ('pass','fail') and not valid.ready then 'review'
    when r.state='pass' and k.dimension in ('company_identity','india_base','incorporation_age','current_stage') and (
      a.dimensions->k.dimension->>'state' is distinct from 'pass'
      or not exists(select 1 from unnest(r.evidence_claim_ids) x
        where (a.dimensions->k.dimension->'evidence_claim_keys') ? x::text)
      or exists(select 1 from jsonb_array_elements_text(a.dimensions->k.dimension->'evidence_claim_keys') basis(id)
        where not exists(select 1 from public.qualification_evidence_links link join public.claims c2
          on c2.id=link.claim_id and c2.workspace_id=link.workspace_id
          where link.workspace_id=c.workspace_id and link.company_id=c.id and c2.id::text=basis.id
            and c2.status in ('analyst_confirmed','excerpt_grounded')))) then 'review'
    else r.state end as state) s
  where a.id is not null
) d on true;
