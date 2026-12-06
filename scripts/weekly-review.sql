-- Run under the analyst's authenticated database role for their workspace.
-- week_of may be any ISO date within the requested Monday-to-Sunday India week.
with bounds as (
  select date_trunc('week', :'week_of'::date::timestamp) as local_start
), period as (
  select local_start at time zone 'Asia/Kolkata' as starts,
         (local_start + interval '1 week') at time zone 'Asia/Kolkata' as ends
  from bounds
), mandatory(dimension) as (
  values ('company_identity'),('incorporation_age'),('india_base'),('current_stage'),('subtheme_relevance'),('product_startup')
), latest_reviews as (
  select distinct on (r.assessment_id,r.dimension)
         r.assessment_id,r.dimension,r.state,r.created_at
  from public.qualification_reviews r cross join period p
  where r.workspace_id=:'workspace_id'::uuid and r.created_at<p.ends
    and r.dimension in (select dimension from mandatory)
  order by r.assessment_id,r.dimension,r.created_at desc,r.id
), review_counts as (
  select assessment_id, count(*) as reviewed, count(*) filter (where state='pass') as passed,
         max(created_at) as last_review_at
  from latest_reviews group by assessment_id
), profiles as (
  select distinct on (m.canonical_id) m.canonical_id as company_id,a.company_id as observed_company_id,a.id as assessment_id,j.depth,j.kind,
         coalesce(r.reviewed,0) as dimensions_reviewed,coalesce(r.passed,0) as dimensions_passed,
         r.last_review_at
  from public.qualification_assessments a
  join public.qualification_identity_members m on m.company_id=a.company_id and m.workspace_id=a.workspace_id
  join public.research_jobs j on j.id=a.job_id and j.workspace_id=a.workspace_id
  cross join period p left join review_counts r on r.assessment_id=a.id
  where a.workspace_id=:'workspace_id'::uuid and a.created_at<p.ends
    and (a.created_at>=p.starts or r.last_review_at>=p.starts)
  order by m.canonical_id,(j.kind='company_research' and j.depth='researched_profile') desc,
           a.created_at desc,a.id
)
select p.company_id,c.display_name,p.observed_company_id,p.assessment_id,p.kind,p.depth,
       p.dimensions_reviewed,p.dimensions_passed,
       (select jsonb_object_agg(m.dimension,coalesce(d.state,'unreviewed'))
        from mandatory m left join latest_reviews d
          on d.assessment_id=p.assessment_id and d.dimension=m.dimension) as analyst_decisions,
       p.last_review_at,count(*) over () as distinct_companies_with_activity,
       coalesce(r.bucket='Reviewed qualified' and r.assessment_id=p.assessment_id,false) as currently_reviewed_qualified,
       count(*) filter (where r.bucket='Reviewed qualified' and r.assessment_id=p.assessment_id) over ()
         as distinct_currently_qualified_in_report
from profiles p join public.companies c on c.id=p.company_id and c.workspace_id=:'workspace_id'::uuid
left join public.company_screening_results r on r.workspace_id=c.workspace_id and r.id=p.observed_company_id
order by p.dimensions_passed desc,c.display_name,p.company_id;
