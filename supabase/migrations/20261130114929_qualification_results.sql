-- Retain each human determination and its actual evidence at the time of review.
alter table public.qualification_reviews add column evidence_claim_ids uuid[] not null default '{}',
  add column invalidated_at timestamptz,
  add constraint qualification_review_evidence_limit check (cardinality(evidence_claim_ids) <= 20);
create index qualification_latest_assessment on public.qualification_assessments(workspace_id,company_id,created_at desc,id desc);
create index qualification_latest_review on public.qualification_reviews(assessment_id,dimension,created_at desc,id desc);
create index qualification_review_claims on public.qualification_reviews using gin(evidence_claim_ids);

-- Use the same company/claim associations as the profile. A historical round or an award's
-- reported state cannot serve as current-stage or operating-base evidence.
create view public.qualification_evidence_options with (security_invoker=true) as
select e.*, m.dimension from public.profile_evidence_options e
join (values
  ('name','company_identity'),('website','company_identity'),
  ('headquarters.country','india_base'),('operating_base.country','india_base'),
  ('legal.incorporation_date','incorporation_age'),('incorporation_date','incorporation_age'),
  ('stage.assessed_current','current_stage'),
  ('subtheme.relevance','subtheme_relevance'),('product.description','subtheme_relevance'),('company.description','subtheme_relevance'),
  ('product.startup','product_startup'),('product.description','product_startup')
) m(field_path,dimension) on m.field_path=e.field_path
join public.claims c on c.workspace_id=e.workspace_id and c.id=e.id
where e.status in ('excerpt_grounded','analyst_confirmed')
  and (m.dimension <> 'incorporation_age' or c.subject_type='legal_entity')
  and (m.dimension <> 'current_stage' or (c.status='analyst_confirmed' and c.valid_from is not null));

create function public.review_qualification(p_user_id uuid,p_workspace_id uuid,p_input jsonb)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare
  assessment public.qualification_assessments;
  ids uuid[] := array(select jsonb_array_elements_text(p_input->'evidence_claim_ids')::uuid);
  result jsonb;
begin
  if coalesce(public._member_role(p_user_id,p_workspace_id),'') not in ('analyst','admin') then
    perform public._err('forbidden');
  end if;
  select * into assessment from public.qualification_assessments
    where workspace_id=p_workspace_id and id=(p_input->>'assessment_id')::uuid;
  if not found then perform public._err('not_found'); end if;
  if p_input->>'op' is distinct from 'review_qualification' then perform public._err('invalid_contract'); end if;
  if exists(select 1 from public.qualification_assessments a where a.workspace_id=p_workspace_id
       and a.company_id=assessment.company_id and (a.created_at,a.id)>(assessment.created_at,assessment.id)) then
    perform public._err('idempotency_conflict','A newer assessment is available. Refresh this profile.');
  end if;
  if cardinality(ids)>20 or cardinality(ids)<>(select count(distinct x) from unnest(ids) x) then
    perform public._err('invalid_contract','Choose up to 20 distinct evidence claims');
  end if;
  -- Serialize evidence validation with concurrent claim correction. Match only workspace rows.
  perform 1 from public.claims where workspace_id=p_workspace_id and id=any(ids) order by id for share;
  if exists(select 1 from unnest(ids) x where not exists(select 1 from public.qualification_evidence_options e
       where e.id=x and e.workspace_id=p_workspace_id and e.company_id=assessment.company_id and e.dimension=p_input->>'dimension')) then
    perform public._err('invalid_contract','Choose current, cited company evidence for this dimension');
  end if;
  -- Existing clients can still record an uncited opinion. Such entries cannot establish qualification.
  result := public.analyst_mutate(p_user_id,p_workspace_id,p_input);
  update public.qualification_reviews set evidence_claim_ids=ids where id=(result->>'id')::uuid;
  return result;
end $$;
revoke all on function public.review_qualification(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.review_qualification(uuid,uuid,jsonb) to service_role;

create function public._invalidate_qualification_review() returns trigger
language plpgsql security invoker set search_path='' as $$
begin
  update public.qualification_reviews set invalidated_at=statement_timestamp()
    where workspace_id=new.workspace_id and invalidated_at is null and evidence_claim_ids @> array[new.id];
  return new;
end $$;
revoke all on function public._invalidate_qualification_review() from public,anon,authenticated;
create trigger invalidate_qualification_basis after update on public.claims for each row
  when ((old.status is distinct from new.status and new.status in ('disputed','rejected'))
        or old.value is distinct from new.value or old.field_path is distinct from new.field_path
        or old.valid_from is distinct from new.valid_from or old.subject_id is distinct from new.subject_id
        or old.subject_type is distinct from new.subject_type or old.source_role is distinct from new.source_role)
  execute function public._invalidate_qualification_review();

create view public.company_screening_results with (security_invoker=true) as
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
      jsonb_build_object('state',s.state,'reasons',case when r.id is null then coalesce(a.dimensions->k.dimension->'reasons','[]'::jsonb)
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
    )) as ready) valid
  cross join lateral (select case
    when r.id is null then coalesce(a.dimensions->k.dimension->>'state','unknown')
    when r.invalidated_at is not null then 'review'
    when r.state in ('pass','fail') and not valid.ready then 'review'
    when r.state='pass' and k.dimension in ('company_identity','india_base','incorporation_age','current_stage') and (
      a.dimensions->k.dimension->>'state' is distinct from 'pass'
      or not exists(select 1 from unnest(r.evidence_claim_ids) x
        where (a.dimensions->k.dimension->'evidence_claim_keys') ? x::text)
      or exists(select 1 from jsonb_array_elements_text(a.dimensions->k.dimension->'evidence_claim_keys') basis(id)
        where not exists(select 1 from public.company_evidence_links link join public.claims c2
          on c2.id=link.claim_id and c2.workspace_id=link.workspace_id
          where link.workspace_id=c.workspace_id and link.company_id=c.id and c2.id::text=basis.id
            and c2.status in ('analyst_confirmed','excerpt_grounded')))) then 'review'
    else r.state end as state) s
  where a.id is not null
) d on true;

create view public.research_child_progress with (security_invoker=true) as
select j.workspace_id,j.parent_job_id, count(*) as total,
  count(*) filter(where j.state in ('completed','partial','failed','cancelled')) as finished,
  count(distinct j.company_id) as candidates,
  count(distinct j.company_id) filter(where r.bucket='Reviewed qualified' and r.job_id=j.id) as qualified
from public.research_jobs j left join public.company_screening_results r on r.id=j.company_id and r.workspace_id=j.workspace_id
where j.parent_job_id is not null group by j.workspace_id,j.parent_job_id;

revoke all on public.qualification_evidence_options,public.company_screening_results,public.research_child_progress from public,anon,authenticated;
grant select on public.qualification_evidence_options,public.company_screening_results,public.research_child_progress to authenticated,service_role;
