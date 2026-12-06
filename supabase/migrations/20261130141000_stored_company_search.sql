-- Search published evidence fields separately from private request text and job summaries.
create index claims_company_text_search on public.claims using gin
  (to_tsvector('simple'::regconfig, value->>'text'))
  where subject_type='company' and status in ('excerpt_grounded','analyst_confirmed')
    and value->>'kind'='text';

create function public.search_stored_companies(p_workspace_id uuid,p_term text)
returns table (
  workspace_id uuid,id uuid,display_name text,primary_domain text,updated_at timestamptz,
  assessment_id uuid,assessed_at timestamptz,research_as_of date,dimensions jsonb,bucket text,
  match_field text,match_value text,source_url text
) language sql stable security invoker set search_path='' as $$
  with term as (
    select btrim(p_term) as literal, phraseto_tsquery('simple',btrim(p_term)) as phrase
    where public.is_member(p_workspace_id) and length(btrim(p_term)) between 1 and 300
  ), matches as (
    select distinct on (c.subject_id) c.subject_id,c.field_path,c.value->>'text' as text_value,sn.canonical_url
    from term t join public.claims c on c.workspace_id=p_workspace_id
      and c.subject_type='company' and c.status in ('excerpt_grounded','analyst_confirmed')
      and c.value->>'kind'='text'
      and c.field_path in ('product.description','company.description','product.reported_description',
        'subtheme.relevance','incubator.listed_sector','samarth.programme_sector','feed.category',
        'national_startup_awards.category')
      and to_tsvector('simple',c.value->>'text') @@ t.phrase
    join public.claim_support cs on cs.workspace_id=c.workspace_id and cs.claim_id=c.id
    join public.source_snapshots sn on sn.workspace_id=cs.workspace_id and sn.id=cs.snapshot_id
    where (c.job_id is null or exists(select from public.research_jobs j where j.workspace_id=c.workspace_id and j.id=c.job_id))
      and not exists (
        select from public.claim_support support
        left join public.source_snapshots s on s.workspace_id=support.workspace_id and s.id=support.snapshot_id
        left join public.sources src on src.workspace_id=s.workspace_id and src.id=s.source_id
        where support.workspace_id=c.workspace_id and support.claim_id=c.id and
          (coalesce(src.config->>'permitted_retention','') not in ('body_allowed','listing_fields_only')
           or (s.job_id is not null and not exists(select from public.research_jobs j where j.workspace_id=s.workspace_id and j.id=s.job_id)))
      )
      -- Text search discards punctuation; preserve literal distinctions in terms such as C++ and C#.
      and (t.literal !~ '[^[:alnum:][:space:]]' or strpos(lower(c.value->>'text'),lower(t.literal))>0)
    order by c.subject_id,c.created_at desc,c.id,cs.id
  )
  select r.workspace_id,r.id,r.display_name,r.primary_domain,r.updated_at,r.assessment_id,r.assessed_at,
    r.research_as_of,r.dimensions,r.bucket,m.field_path,m.text_value,m.canonical_url
  from term t join public.company_screening_results r on r.workspace_id=p_workspace_id
  left join matches m on m.subject_id=r.id
  where strpos(lower(r.display_name),lower(t.literal))>0 or m.subject_id is not null;
$$;
revoke all on function public.search_stored_companies(uuid,text) from public,anon;
grant execute on function public.search_stored_companies(uuid,text) to authenticated;
