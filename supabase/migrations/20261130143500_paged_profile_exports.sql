-- All reads run with the caller's table permissions. Service RPCs supply the
-- authenticated actor explicitly; the browser view uses its own JWT subject.
create function scout_internal.readable_job(ws uuid,job uuid,actor uuid) returns boolean
language sql stable security invoker set search_path='' as $$
  select job is null or exists(select from public.research_jobs j where j.id=job and j.workspace_id=ws
    and (j.visibility='workspace' or j.owner_id=actor))
$$;
create function scout_internal.readable_claim(ws uuid,claim uuid,actor uuid) returns boolean
language sql stable security invoker set search_path='' as $$
  select exists(select from public.claims c where c.id=claim and c.workspace_id=ws and scout_internal.readable_job(ws,c.job_id,actor)
    and not exists(select from public.claim_support cs left join public.source_snapshots sn on sn.id=cs.snapshot_id and sn.workspace_id=ws
      where cs.workspace_id=ws and cs.claim_id=c.id and (sn.id is null or not scout_internal.readable_job(ws,sn.job_id,actor))))
$$;
-- Claim and support policies refer to one another. Perform this narrow boolean
-- check as the table owner, bound to the actual member, to inspect *all*
-- supporting jobs without recursive policies or treating a hidden support as absent.
create function scout_internal.member_can_read_claim(ws uuid,claim uuid) returns boolean
language sql stable security definer set search_path='' as $$
  select public.is_member(ws) and scout_internal.readable_claim(ws,claim,auth.uid())
$$;
revoke all on function scout_internal.member_can_read_claim(uuid,uuid) from public,anon,authenticated;
grant execute on function scout_internal.member_can_read_claim(uuid,uuid) to authenticated;
alter policy member_read on public.claims using (scout_internal.member_can_read_claim(workspace_id,id));
alter policy member_read on public.source_snapshots using (public.is_member(workspace_id)
  and scout_internal.readable_job(workspace_id,job_id,(select auth.uid())));
alter policy member_read on public.claim_support using (scout_internal.member_can_read_claim(workspace_id,claim_id));

create function scout_internal.readable_dimensions(ws uuid,dimensions jsonb,actor uuid) returns boolean
language sql stable security invoker set search_path='' as $$
  select not exists(select from jsonb_each(dimensions) d cross join lateral jsonb_array_elements_text(d.value->'evidence_claim_keys') ref(id)
    where not case when pg_input_is_valid(ref.id,'uuid') then scout_internal.readable_claim(ws,ref.id::uuid,actor) else true end)
$$;
revoke all on function scout_internal.readable_dimensions(uuid,jsonb,uuid) from public,anon,authenticated;
grant execute on function scout_internal.readable_dimensions(uuid,jsonb,uuid) to authenticated,service_role;
alter policy member_read on public.qualification_assessments using (public.is_member(workspace_id)
  and scout_internal.readable_job(workspace_id,job_id,(select auth.uid()))
  and scout_internal.readable_dimensions(workspace_id,dimensions,(select auth.uid())));
alter policy member_read on public.qualification_reviews using (public.is_member(workspace_id)
  and exists(select from public.qualification_assessments a where a.id=qualification_reviews.assessment_id and a.workspace_id=qualification_reviews.workspace_id)
  and not exists(select from unnest(evidence_claim_ids) cited where not scout_internal.member_can_read_claim(workspace_id,cited)));

create function scout_internal.latest_visible_assessment(ws uuid,co uuid,actor uuid) returns setof public.qualification_assessments
language sql stable security invoker rows 1 set search_path='' as $$
  select a.* from public.qualification_assessments a where a.workspace_id=ws and a.company_id=co
    and scout_internal.readable_job(ws,a.job_id,actor)
    and scout_internal.readable_dimensions(ws,a.dimensions,actor)
  order by a.created_at desc,a.id desc limit 1
$$;
create function scout_internal.company_screening(company_row public.companies,actor uuid)
returns table(workspace_id uuid,id uuid,display_name text,primary_domain text,updated_at timestamptz,
  assessment_id uuid,assessed_at timestamptz,research_as_of date,job_id uuid,depth text,dimensions jsonb,reviewed_passes bigint,bucket text)
language sql stable security invoker rows 1 set search_path='' as $$
select c.workspace_id,c.id,c.display_name,c.primary_domain,c.updated_at,a.id as assessment_id,a.assessed_at,a.research_as_of,
  a.job_id,j.depth,coalesce(d.dimensions,'{}'::jsonb) as dimensions,coalesce(d.reviewed_passes,0) as reviewed_passes,
  case when a.id is null then 'Discovered'
    when d.failed then 'Outside mandate'
    when not coalesce(d.identity_pass,false) then 'Unresolved identity'
    when d.reviewed_passes=6 and j.kind='company_research' and j.depth='researched_profile'
      and j.state in ('partial','completed') and m.is_current then 'Reviewed qualified'
    when d.all_pass then 'Mandate dimensions pass'
    else 'Possible fit' end as bucket
from (select (company_row).*) c
left join lateral scout_internal.latest_visible_assessment(c.workspace_id,c.id,actor) a on true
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
    and r.dimension=k.dimension and not exists(select from unnest(r.evidence_claim_ids) ref
      where not scout_internal.readable_claim(c.workspace_id,ref,actor))
    order by r.created_at desc,r.id desc limit 1) r on true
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
$$;
revoke all on function scout_internal.readable_job(uuid,uuid,uuid),scout_internal.readable_claim(uuid,uuid,uuid),
  scout_internal.latest_visible_assessment(uuid,uuid,uuid),scout_internal.company_screening(public.companies,uuid) from public,anon,authenticated;
grant execute on function scout_internal.readable_job(uuid,uuid,uuid),scout_internal.readable_claim(uuid,uuid,uuid),
  scout_internal.latest_visible_assessment(uuid,uuid,uuid),scout_internal.company_screening(public.companies,uuid) to authenticated,service_role;
create or replace view public.company_screening_results with(security_invoker=true) as
  select c.workspace_id,c.id,c.display_name,c.primary_domain,c.updated_at,s.assessment_id,s.assessed_at,s.research_as_of,
    s.job_id,s.depth,s.dimensions,s.reviewed_passes,s.bucket
  from public.companies c cross join lateral scout_internal.company_screening(c,(select auth.uid())) s;

-- A workspace-visible worker context may contain only workspace-visible
-- evidence. The stored historical snapshot continues to be used by the worker;
-- browser clients read its underlying claims under the policies above.
revoke select on public.research_jobs from authenticated;
do $$
declare columns text;
begin
  select string_agg(quote_ident(attname),',') into columns from pg_attribute
    where attrelid='public.research_jobs'::regclass and attnum>0 and not attisdropped and attname<>'company_context';
  execute format('grant select(%s) on public.research_jobs to authenticated',columns);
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
          'status', claim.status, 'snapshot_id', s.snapshot_id) || jsonb_strip_nulls(jsonb_build_object('topic_sector',claim.topic_sector)) as payload
      from public.claims claim
      join lateral (select support.snapshot_id from public.claim_support support
        where support.claim_id = claim.id and support.workspace_id = c.workspace_id
        order by support.id limit 1) s on true
      where claim.workspace_id = c.workspace_id and claim.status <> 'rejected'
        and scout_internal.readable_claim(c.workspace_id,claim.id,case when new.visibility='private' then new.owner_id end) and claim.subject_type in ('company','legal_entity')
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

create or replace function public._review_qualification_evidence(p_user_id uuid,p_workspace_id uuid,p_input jsonb)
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
  if not scout_internal.readable_job(p_workspace_id,assessment.job_id,p_user_id)
     or not scout_internal.readable_dimensions(p_workspace_id,assessment.dimensions,p_user_id) then perform public._err('not_found'); end if;
  if not exists(select from scout_internal.latest_visible_assessment(p_workspace_id,assessment.company_id,p_user_id) current
    where current.id=assessment.id) then perform public._err('idempotency_conflict','A newer assessment is available. Refresh this profile.'); end if;
  if cardinality(ids)>20 or cardinality(ids)<>(select count(distinct x) from unnest(ids) x) then
    perform public._err('invalid_contract','Choose up to 20 distinct evidence claims');
  end if;
  -- Serialize evidence validation with concurrent claim correction. Match only workspace rows.
  perform 1 from public.claims where workspace_id=p_workspace_id and id=any(ids) order by id for share;
  if exists(select 1 from unnest(ids) x where not scout_internal.readable_claim(p_workspace_id,x,p_user_id) or not exists(select 1 from public.qualification_evidence_options e
       where e.id=x and e.workspace_id=p_workspace_id and e.company_id=assessment.company_id and e.dimension=p_input->>'dimension')) then
    perform public._err('invalid_contract','Choose current, cited company evidence for this dimension');
  end if;
  -- Existing clients can still record an uncited opinion. Such entries cannot establish qualification.
  result := public.analyst_mutate(p_user_id,p_workspace_id,p_input);
  update public.qualification_reviews set evidence_claim_ids=ids where id=(result->>'id')::uuid;
  return result;
end $$;

-- This stable read uses one PostgreSQL snapshot for the fingerprint and page.
-- Between requests, the fingerprint detects insertions, removals, edits, changed
-- visibility and retention before any new page is released.
create function scout_internal.profile_export_page(actor uuid,ws uuid,co uuid,cursor jsonb)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare
  company jsonb; assessment jsonb; screening jsonb; outcome jsonb; revision text; total bigint;
  start_at integer:=0; page_size constant integer:=200;
begin
  if public._member_role(actor,ws) is null then perform public._err('forbidden'); end if;
  if cursor is not null then
    if jsonb_typeof(cursor) is distinct from 'object' or coalesce(cursor->>'revision','') !~ '^[0-9a-f]{64}$'
      or jsonb_typeof(cursor->'offset') is distinct from 'number' or (cursor->>'offset') !~ '^[1-9][0-9]{0,9}$'
      or (cursor->>'offset')::numeric>2147483647 then perform public._err('invalid_contract','Invalid profile cursor'); end if;
    start_at:=(cursor->>'offset')::int;
  end if;
  select jsonb_build_object('id',c.id,'name',c.display_name,'domain',c.primary_domain,'updated_at',c.updated_at),
    case when a.id is not null then jsonb_build_object('assessed_at',a.assessed_at,'dimensions',a.dimensions) end,
    jsonb_build_object('assessment_id',s.assessment_id,'assessment_date',s.research_as_of,'status',s.bucket,'dimensions',s.dimensions)
    into company,assessment,screening from public.companies c
    cross join lateral scout_internal.company_screening(c,actor) s
    left join public.qualification_assessments a on a.id=s.assessment_id and a.workspace_id=ws
    where c.workspace_id=ws and c.id=co;
  if company is null then perform public._err('not_found'); end if;

  with visible as materialized (
    select c.id,c.created_at,concat_ws('/',c.xmin,c.ctid) as version
    from public.company_evidence_links l join public.claims c on c.id=l.claim_id and c.workspace_id=l.workspace_id
    where l.company_id=co and l.workspace_id=ws and scout_internal.readable_claim(ws,c.id,actor)
  ), provenance as materialized (
    select s.id,s.claim_id,concat_ws('/',s.xmin,s.ctid) as support_version,sn.id as snapshot_id,concat_ws('/',sn.xmin,sn.ctid) as snapshot_version,sn.source_id
    from visible c join public.claim_support s on s.claim_id=c.id and s.workspace_id=ws
    join public.source_snapshots sn on sn.id=s.snapshot_id and sn.workspace_id=s.workspace_id
  ), versions as (
    select 'claim' as kind,id::text as key,version as value from visible
    union all select 'citation',id::text,concat_ws('/',support_version,snapshot_id,snapshot_version) from provenance
    union all select 'source',source.id, jsonb_build_array(source.config->>'permitted_retention',source.terms_notes)::text
      from (select distinct source_id from provenance) p join public.sources source on source.id=p.source_id and source.workspace_id=ws
  ), manifest as (
    select encode(sha256(convert_to(jsonb_build_array(ws,actor,company,assessment,screening,
      (select string_agg(encode(sha256(convert_to(jsonb_build_array(kind,key,value)::text,'UTF8')),'hex'),''
        order by kind,key) from versions))::text,'UTF8')),'hex') as revision,
      (select count(*) from visible) as total
  ), selected as (
    select c.* from (select id from visible order by created_at desc,id offset start_at limit page_size) page
      join public.claims c on c.id=page.id and c.workspace_id=ws
  ), facts as (
    select c.id,c.created_at,jsonb_build_object('claim_id',c.id,'field',c.field_path,'status',c.status,
      'source_role',c.source_role,'subject_type',c.subject_type,'subject_id',c.subject_id,
      'event_date',case when s.can_export_text then c.event_date end,
      'valid_from',case when s.can_export_text then c.valid_from end,
      'value',case when s.can_export_text then c.value end,'grounding_checked_by',c.grounding_checked_by,
      'citations',coalesce(s.citations,'[]'::jsonb)) fact
    from selected c left join lateral (
      select bool_and(coalesce(src.config->>'permitted_retention','') in ('body_allowed','listing_fields_only')) as can_export_text,
        jsonb_agg(jsonb_build_object('source_id',sn.source_id,'url',sn.canonical_url,
          'published_at',sn.published_at,'retrieved_at',sn.retrieved_at,'content_hash',sn.content_hash,
          'retention',coalesce(src.config->>'permitted_retention','link_only'),
          'terms',coalesce(src.terms_notes,'Consult the original source for reuse terms.'),
          'quote',case when src.config->>'permitted_retention' in ('body_allowed','listing_fields_only') then cs.quote end)
          order by cs.id) as citations
      from public.claim_support cs join public.source_snapshots sn on sn.id=cs.snapshot_id and sn.workspace_id=cs.workspace_id
      left join public.sources src on src.id=sn.source_id and src.workspace_id=sn.workspace_id
      where cs.workspace_id=ws and cs.claim_id=c.id
    ) s on true
  )
  select m.revision,m.total,jsonb_build_object('exported_at',statement_timestamp(),'company',company,'latest_assessment',assessment,'screening',screening,
    'claims',coalesce((select jsonb_agg(fact order by created_at desc,id) from facts),'[]'::jsonb),
    'additional_claims_available',start_at::bigint+page_size<m.total,'total_claims',m.total)
    || case when start_at::bigint+page_size<m.total then jsonb_build_object('next_cursor',jsonb_build_object(
      'offset',start_at::bigint+page_size,'revision',m.revision)) else '{}'::jsonb end
    into revision,total,outcome from manifest m;
  if cursor is not null and revision<>cursor->>'revision' then perform public._err('idempotency_conflict','Profile changed during export'); end if;
  if cursor is not null and start_at>=total then perform public._err('invalid_contract','Profile cursor is out of range'); end if;
  return outcome;
end $$;
revoke all on function scout_internal.profile_export_page(uuid,uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function scout_internal.profile_export_page(uuid,uuid,uuid,jsonb) to service_role;

alter function public.research_export(uuid,uuid,jsonb) rename to _research_export_v1;
create function public.research_export(p_user_id uuid,p_workspace_id uuid,p_input jsonb) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare target uuid; result jsonb; ids uuid[];
begin
  if p_input->>'kind'='companies' then
    if public._member_role(p_user_id,p_workspace_id) is null then perform public._err('forbidden'); end if;
    ids:=array(select jsonb_array_elements_text(p_input->'company_ids')::uuid);
    if cardinality(ids) not between 1 and 100 then perform public._err('invalid_contract'); end if;
    select jsonb_agg(jsonb_build_object('name',c.display_name,'domain',c.primary_domain,'company_id',c.id,
      'status',s.bucket,'assessment_date',s.research_as_of,'updated_at',c.updated_at) order by picked.ord) into result
      from unnest(ids) with ordinality picked(id,ord) join public.companies c on c.id=picked.id and c.workspace_id=p_workspace_id
      cross join lateral scout_internal.company_screening(c,p_user_id) s;
    if jsonb_array_length(coalesce(result,'[]'::jsonb))<>cardinality(ids) then perform public._err('not_found'); end if;
    insert into public.audit_events(workspace_id,actor_user_id,action,subject_type) values(p_workspace_id,p_user_id,'research_export','companies');
    return result;
  end if;
  if p_input->>'kind' is distinct from 'profile' then return public._research_export_v1(p_user_id,p_workspace_id,p_input); end if;
  target:=(p_input->>'company_id')::uuid;
  result:=scout_internal.profile_export_page(p_user_id,p_workspace_id,target,p_input->'cursor');
  insert into public.audit_events(workspace_id,actor_user_id,action,subject_type,subject_id)
    values(p_workspace_id,p_user_id,'research_export','profile',target);
  return result;
end $$;
revoke all on function public.research_export(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.research_export(uuid,uuid,jsonb) to service_role;
