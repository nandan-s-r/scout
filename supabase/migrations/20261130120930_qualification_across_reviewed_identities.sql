-- Evidence eligibility is narrower than budget grouping. A disputed identity proof
-- immediately separates these sources for qualification while preserving accounting.
create view public.qualification_identity_members with(security_invoker=true) as
  select c.workspace_id,c.id as company_id,coalesce(r.canonical_id,c.id) as canonical_id
  from public.companies c left join (
    select l.workspace_id,l.alias_id,l.canonical_id from public.company_identity_links l
    join public.claims ac on ac.id=l.alias_claim_id and ac.workspace_id=l.workspace_id
    join public.claims cc on cc.id=l.canonical_claim_id and cc.workspace_id=l.workspace_id
    where l.removed_at is null and ac.status in ('excerpt_grounded','analyst_confirmed')
      and cc.status in ('excerpt_grounded','analyst_confirmed')
  ) r on r.workspace_id=c.workspace_id and r.alias_id=c.id;

create view public.qualification_evidence_links with(security_invoker=true) as
  select e.workspace_id,profile.company_id,e.claim_id,origin.company_id as origin_company_id
  from public.company_evidence_links e join public.qualification_identity_members origin
    on origin.workspace_id=e.workspace_id and origin.company_id=e.company_id
  join public.qualification_identity_members profile
    on profile.workspace_id=origin.workspace_id and profile.canonical_id=origin.canonical_id;

alter view public.qualification_evidence_options rename to direct_qualification_evidence_options;
create view public.qualification_evidence_options with(security_invoker=true) as
  select e.workspace_id,profile.company_id,e.id,e.field_path,e.value,e.source_role,e.origin_family,e.status,
    e.quote,e.canonical_url,e.retrieved_at,e.dimension,e.company_id as origin_company_id,origin.display_name as origin_name
  from public.direct_qualification_evidence_options e join public.qualification_identity_members member
    on member.workspace_id=e.workspace_id and member.company_id=e.company_id
  join public.qualification_identity_members profile
    on profile.workspace_id=member.workspace_id and profile.canonical_id=member.canonical_id
  join public.companies origin on origin.workspace_id=e.workspace_id and origin.id=e.company_id;
revoke all on public.qualification_identity_members,public.qualification_evidence_links,public.qualification_evidence_options
  from public,anon,authenticated;
grant select on public.qualification_identity_members,public.qualification_evidence_links,public.qualification_evidence_options
  to authenticated,service_role;

-- A previously reviewed cross-record determination must go back for review after an
-- identity is undone or its identifying claim is disputed, even if re-linked later.
create function public._invalidate_cross_record_reviews() returns trigger language plpgsql security invoker set search_path='' as $$
begin
  if tg_table_name='claims' and not exists(select from public.company_identity_links l
    where l.workspace_id=new.workspace_id and l.removed_at is null and new.id in (l.alias_claim_id,l.canonical_claim_id)) then
    return new;
  end if;
  update public.qualification_reviews r set invalidated_at=statement_timestamp()
    from public.qualification_assessments a where r.workspace_id=new.workspace_id and a.workspace_id=r.workspace_id
      and a.id=r.assessment_id and r.invalidated_at is null and exists(select from unnest(r.evidence_claim_ids) selected(id)
        where not exists(select from public.qualification_evidence_links e
          where e.workspace_id=r.workspace_id and e.company_id=a.company_id and e.claim_id=selected.id));
  return new;
end $$;
revoke all on function public._invalidate_cross_record_reviews() from public,anon,authenticated;
create trigger invalidate_removed_identity after update of removed_at on public.company_identity_links
  for each row when(old.removed_at is null and new.removed_at is not null) execute function public._invalidate_cross_record_reviews();
create trigger invalidate_disputed_identity after update of status on public.claims
  for each row when(old.status in ('excerpt_grounded','analyst_confirmed') and new.status not in ('excerpt_grounded','analyst_confirmed'))
  execute function public._invalidate_cross_record_reviews();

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
      jsonb_build_object('state',s.state,'reasons',case when r.id is null and lost_basis.value then jsonb_build_array('A cited claim belongs to a separate company record')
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
    )) as ready) valid
  cross join lateral (select exists(
    select from jsonb_array_elements_text(a.dimensions->k.dimension->'evidence_claim_keys') basis(id)
    join public.company_evidence_links original on original.workspace_id=c.workspace_id and original.claim_id=case when pg_input_is_valid(basis.id,'uuid') then basis.id::uuid end
    where original.company_id<>c.id and not exists(select from public.qualification_evidence_links eligible
      where eligible.workspace_id=c.workspace_id and eligible.company_id=c.id and eligible.claim_id=original.claim_id)
  ) as value) lost_basis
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

-- Serialize analyst qualification with relinking, and hold the original proof
-- while validating so a concurrent dispute cannot miss the new review.
alter function public.review_qualification(uuid,uuid,jsonb) rename to _review_qualification_evidence;
create function public.review_qualification(p_user_id uuid,p_workspace_id uuid,p_input jsonb) returns jsonb
language plpgsql security invoker set search_path='' as $$
begin
  if coalesce(public._member_role(p_user_id,p_workspace_id),'') not in ('admin','analyst') then perform public._err('forbidden'); end if;
  perform pg_advisory_xact_lock(hashtextextended('company-identity/'||p_workspace_id,0));
  perform 1 from public.claims proof where proof.workspace_id=p_workspace_id and exists(
    select from public.qualification_assessments a join public.company_identity_members m
      on m.workspace_id=a.workspace_id and m.company_id=a.company_id
    join public.company_identity_links l on l.workspace_id=m.workspace_id and l.canonical_id=m.canonical_id and l.removed_at is null
    where a.workspace_id=p_workspace_id and a.id=(p_input->>'assessment_id')::uuid
      and proof.id in (l.alias_claim_id,l.canonical_claim_id)
  ) order by proof.id for share;
  return public._review_qualification_evidence(p_user_id,p_workspace_id,p_input);
end $$;
revoke all on function public.review_qualification(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.review_qualification(uuid,uuid,jsonb) to service_role;
