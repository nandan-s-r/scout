-- A profile refresh without a source assessment supplies "Research <company>"
-- for its job description. Remember that it supplied no technical mandate,
-- including when the requested record is later renamed or linked to an alias.
alter table public.research_requests add column topic_unspecified boolean not null default false;
update public.research_requests r set topic_unspecified=true from public.companies c
  where r.company_id=c.id and r.workspace_id=c.workspace_id and r.request_type='company_research'
    and scout_internal.topic_label(r.subtheme) is null
    and scout_internal.topic_label(r.query) = scout_internal.topic_label('Research '||c.display_name);
create function scout_internal.mark_unspecified_profile_topic() returns trigger
  language plpgsql security invoker set search_path='' as $$
begin
  if tg_op='INSERT' then
    new.topic_unspecified := exists(select from public.companies c where c.id=new.company_id and c.workspace_id=new.workspace_id
      and scout_internal.topic_label(new.query)=scout_internal.topic_label('Research '||c.display_name));
  elsif new.submitted_input ? 'continuation_assessment_id'
    and coalesce(scout_internal.topic_label(new.submitted_input->>'query'),scout_internal.topic_label(new.submitted_input->>'sector'),
      scout_internal.topic_label(new.submitted_input->>'subtheme')) is null then
    -- An inherited topic stays unspecified after a company rename.
    select r.topic_unspecified into strict new.topic_unspecified from public.qualification_assessments a
      join public.research_jobs j on j.id=a.job_id and j.workspace_id=a.workspace_id
      join public.research_requests r on r.id=j.request_id and r.workspace_id=j.workspace_id
      where a.id=(new.submitted_input->>'continuation_assessment_id')::uuid and a.workspace_id=new.workspace_id;
  end if;
  return new;
end $$;
revoke all on function scout_internal.mark_unspecified_profile_topic() from public,anon,authenticated;
create trigger mark_unspecified_profile_topic before insert or update of submitted_input on public.research_requests for each row
  when (new.request_type='company_research' and scout_internal.topic_label(new.subtheme) is null)
  execute function scout_internal.mark_unspecified_profile_topic();

create or replace function public._job_payload(j public.research_jobs) returns jsonb
language sql stable security invoker set search_path = '' as $$
  select (public._base_job_payload(j) - case when r.topic_unspecified then array['query','sector'] else '{}'::text[] end)
    || jsonb_build_object('target_results',r.target_results)
    || case when j.company_context is null then '{}' else jsonb_build_object('company_context',j.company_context) end
    || case when j.kind='discovery' and r.submitted_input ? 'public_search_query'
       then jsonb_build_object('public_search_query',r.submitted_input->'public_search_query') else '{}' end
  from public.research_requests r where r.id=j.request_id and r.workspace_id=j.workspace_id;
$$;

create or replace view public.assessment_research_topics with(security_invoker=true) as
  select a.workspace_id,a.id as assessment_id,r.query,r.sector,r.subtheme,
    case when not r.topic_unspecified then coalesce(nullif(btrim(r.subtheme),''),nullif(btrim(r.query),''),nullif(btrim(r.sector),'')) end as requested_topic,
    case when not r.topic_unspecified and (labels.subtheme is not null or
      (labels.query is not null and labels.query is distinct from labels.sector)) then nullif(btrim(r.sector),'') end as topic_sector,
    (labels.subtheme is null and labels.query is not null and labels.sector is not null and labels.query<>labels.sector) as narrative_with_sector
  from public.qualification_assessments a join public.research_jobs j on j.id=a.job_id and j.workspace_id=a.workspace_id
  join public.research_requests r on r.id=j.request_id and r.workspace_id=j.workspace_id
  cross join lateral (select scout_internal.topic_label(r.subtheme) as subtheme,scout_internal.topic_label(r.query) as query,
    scout_internal.topic_label(r.sector) as sector) labels;

create or replace view public.assessment_topic_evidence with(security_invoker=true) as
  select e.*,a.id as assessment_id,
    (e.field_path='subtheme.relevance' or ((a.dimensions->'subtheme_relevance'->'evidence_claim_keys') ? e.id::text
      and (not t.narrative_with_sector or a.rules_version='company-screen-v3'))) as supports_positive
  from public.qualification_assessments a join public.assessment_research_topics t
    on t.assessment_id=a.id and t.workspace_id=a.workspace_id
  join public.qualification_evidence_options e on e.workspace_id=a.workspace_id and e.company_id=a.company_id and e.dimension='subtheme_relevance'
  join public.claims c on c.id=e.id and c.workspace_id=e.workspace_id
  where t.requested_topic is not null and (e.field_path<>'subtheme.relevance' or (
    e.status='analyst_confirmed' and c.value->>'kind'='text'
    and scout_internal.topic_label(c.value->>'text')=scout_internal.topic_label(t.requested_topic)
    and scout_internal.topic_label(c.topic_sector) is not distinct from scout_internal.topic_label(t.topic_sector)));
