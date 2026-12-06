-- Sort/range the ordinary directory page without scoring the entire workspace.
create index companies_directory_order on public.companies(workspace_id,display_name,id);

-- Check a browser assessment once against the complete source graph, like
-- member_can_read_claim. Each nested table would otherwise re-run its own
-- browser policy for every claim, support and snapshot in each dimension.
create function scout_internal.member_can_read_assessment(ws uuid,job uuid,dimensions jsonb)
returns boolean language sql stable security definer set search_path='' as $$
  select public.is_member(ws) and scout_internal.readable_job(ws,job,auth.uid())
    and scout_internal.readable_dimensions(ws,dimensions,auth.uid())
$$;
revoke all on function scout_internal.member_can_read_assessment(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function scout_internal.member_can_read_assessment(uuid,uuid,jsonb) to authenticated;
alter policy member_read on public.qualification_assessments
  using(scout_internal.member_can_read_assessment(workspace_id,job_id,dimensions));

-- Use definition-time-bound SQL bodies so PostgreSQL can inline these two
-- invoker functions. Their visibility checks also serve explicitly scoped exports.
-- Keep the bound SQL body together when the Supabase CLI splits migration statements.
do $migration$
begin
  execute $definition$
create or replace function scout_internal.latest_visible_assessment(ws uuid,co uuid,actor uuid) returns setof public.qualification_assessments
language sql stable security invoker rows 1 begin atomic
  select a.* from public.qualification_assessments a where a.workspace_id=ws and a.company_id=co
    -- Browser rows already passed the authenticated policy above. A service
    -- export still has to test the supplied actor, including workspace-only NULL.
    and case when current_user='authenticated' and actor=(select auth.uid()) then true
      else scout_internal.readable_job(ws,a.job_id,actor)
        and scout_internal.readable_dimensions(ws,a.dimensions,actor) end
  order by a.created_at desc,a.id desc limit 1;
end;
$definition$;
end
$migration$;
-- Bind each assessment reference to a single claim before expanding the
-- identity views. Joining all workspace claims to a JSON array otherwise makes
-- a hash scan attractive even for a single assessment reference.
create function scout_internal.screening_basis_lost(ws uuid,co uuid,assessment uuid,check_topic boolean,claim uuid)
returns boolean language plpgsql stable strict security invoker set search_path='' as $$
declare origin uuid; field text;
begin
  select l.company_id into origin from public.company_evidence_links l
    where l.workspace_id=ws and l.claim_id=claim;
  if origin<>co then
    if not exists(select from public.qualification_evidence_links e
      where e.workspace_id=ws and e.company_id=co and e.claim_id=claim) then
      return true;
    end if;
  end if;
  if check_topic then
    select c.field_path into field from public.claims c where c.workspace_id=ws and c.id=claim;
    if field='subtheme.relevance' then
      return not exists(select from public.assessment_topic_evidence e
        where e.workspace_id=ws and e.assessment_id=assessment and e.id=claim);
    end if;
  end if;
  return false;
end
$$;
revoke all on function scout_internal.screening_basis_lost(uuid,uuid,uuid,boolean,uuid) from public,anon,authenticated;
grant execute on function scout_internal.screening_basis_lost(uuid,uuid,uuid,boolean,uuid) to authenticated,service_role;
-- Keep the bound SQL body together when the Supabase CLI splits migration statements.
do $migration$
begin
  execute $definition$
create or replace function scout_internal.company_screening(company_row public.companies,actor uuid)
returns table(workspace_id uuid,id uuid,display_name text,primary_domain text,updated_at timestamptz,
  assessment_id uuid,assessed_at timestamptz,research_as_of date,job_id uuid,depth text,dimensions jsonb,reviewed_passes bigint,bucket text)
language sql stable security invoker rows 1 begin atomic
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
    where r.id is null and scout_internal.screening_basis_lost(c.workspace_id,c.id,a.id,
      k.dimension='subtheme_relevance' and coalesce(a.dimensions->k.dimension->>'state'='pass',false),
      case when pg_input_is_valid(basis.id,'uuid') then basis.id::uuid end)
  ) as value offset 0) lost_basis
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
end;
$definition$;
end
$migration$;

-- Only this narrow candidate lookup runs as the table owner. Inside browser
-- RLS Postgres must apply the claims policy before a non-leakproof @@ predicate.
-- Here GIN selects the textual candidates first. Reauthorize every candidate and
-- every supporting source before returning the same deterministic citation.
create function scout_internal.stored_company_matches(ws uuid,term_text text)
returns table(company_id uuid,field_path text,text_value text,source_url text)
language sql stable security definer set search_path='' as $$
  with term as materialized (
    select btrim(term_text) as literal,phraseto_tsquery('simple',btrim(term_text)) as phrase
    where public.is_member(ws) and length(btrim(term_text)) between 1 and 300
  ), matching_text as materialized (
    select c.id,c.subject_id,c.field_path,c.value->>'text' as text_value,c.created_at
    from term t join public.claims c on c.workspace_id=ws
      and c.subject_type='company' and c.status in ('excerpt_grounded','analyst_confirmed') and c.value->>'kind'='text'
      and c.field_path in ('product.description','company.description','product.reported_description',
        'subtheme.relevance','incubator.listed_sector','samarth.programme_sector','feed.category','national_startup_awards.category')
      and to_tsvector('simple',c.value->>'text') @@ t.phrase
      and (t.literal !~ '[^[:alnum:][:space:]]' or strpos(lower(c.value->>'text'),lower(t.literal))>0)
  )
  select distinct on (c.subject_id) c.subject_id,c.field_path,c.text_value,citation.canonical_url
  from matching_text c
  cross join lateral (
    select (array_agg(sn.canonical_url order by cs.id))[1] as canonical_url
    from public.claim_support cs join public.source_snapshots sn on sn.workspace_id=ws and sn.id=cs.snapshot_id
    left join public.sources src on src.workspace_id=ws and src.id=sn.source_id
    where cs.workspace_id=ws and cs.claim_id=c.id
    having count(*)>0 and bool_and(coalesce(src.config->>'permitted_retention','') in ('body_allowed','listing_fields_only'))
  ) citation
  where scout_internal.readable_claim(ws,c.id,(select auth.uid()))
  order by c.subject_id,c.created_at desc,c.id;
$$;
revoke all on function scout_internal.stored_company_matches(uuid,text) from public,anon,authenticated;
grant execute on function scout_internal.stored_company_matches(uuid,text) to authenticated;

-- Keep the bound SQL body together when the Supabase CLI splits migration statements.
do $migration$
begin
  execute $definition$
create or replace function public.search_stored_companies(p_workspace_id uuid,p_term text)
returns table(workspace_id uuid,id uuid,display_name text,primary_domain text,updated_at timestamptz,
  assessment_id uuid,assessed_at timestamptz,research_as_of date,dimensions jsonb,bucket text,
  match_field text,match_value text,source_url text)
language sql stable security invoker
begin atomic
  with term as materialized (
    select btrim(p_term) as literal where public.is_member(p_workspace_id) and length(btrim(p_term)) between 1 and 300
  ), candidates as materialized (
    -- Keep the ordered candidates as the outer input to screening so LIMIT
    -- stops the first page of a broad search before later dossiers are scored.
    select c as company_row,c.workspace_id,c.id,c.display_name,c.primary_domain,c.updated_at,
      m.field_path,m.text_value,m.source_url from term t
    join public.companies c on c.workspace_id=p_workspace_id
    left join scout_internal.stored_company_matches(p_workspace_id,p_term) m on m.company_id=c.id
    where strpos(lower(c.display_name),lower(t.literal))>0 or m.company_id is not null
    order by c.display_name,c.id
  )
  select c.workspace_id,c.id,c.display_name,c.primary_domain,c.updated_at,r.assessment_id,r.assessed_at,r.research_as_of,
    r.dimensions,r.bucket,c.field_path,c.text_value,c.source_url
  from candidates c cross join lateral scout_internal.company_screening(c.company_row,auth.uid()) r
  order by c.display_name,c.id;
end;
$definition$;
end
$migration$;

-- A scalar subquery argument blocks PostgreSQL's table-function inlining. The
-- stable UID expression still identifies the current session throughout the read.
-- Expose the status label as a filterable column. A qualified count can first
-- use the set of companies with a potentially qualifying identity review; full
-- current screening remains authoritative for every candidate that survives.
create or replace view public.company_screening_results with(security_invoker=true) as
  select c.workspace_id,c.id,c.display_name,c.primary_domain,c.updated_at,s.assessment_id,s.assessed_at,s.research_as_of,
    s.job_id,s.depth,s.dimensions,s.reviewed_passes,status.bucket
  from public.companies c
  cross join (values ('Reviewed qualified'),('Discovered'),('Outside mandate'),('Unresolved identity'),
    ('Mandate dimensions pass'),('Possible fit')) status(bucket)
  cross join lateral scout_internal.company_screening(c,auth.uid()) s
  where status.bucket=s.bucket and (status.bucket<>'Reviewed qualified' or exists (
    select from public.qualification_reviews r join public.qualification_assessments a
      on a.workspace_id=r.workspace_id and a.id=r.assessment_id
    join public.research_jobs j on j.workspace_id=a.workspace_id and j.id=a.job_id
    join public.mandate_versions m on m.workspace_id=a.workspace_id and m.id=a.mandate_version_id
    where r.workspace_id=c.workspace_id and a.company_id=c.id and r.dimension='company_identity' and r.state='pass'
      and r.invalidated_at is null and m.is_current and j.kind='company_research' and j.depth='researched_profile'
      and j.state in ('partial','completed')));
