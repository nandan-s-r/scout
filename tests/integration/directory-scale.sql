\set ON_ERROR_STOP on
begin;
-- Use a migrated disposable database. All fixture rows and planner statistics roll back.
-- psql "$SCOUT_TEST_DB" -X -f tests/integration/directory-scale.sql
select gen_random_uuid() actor,gen_random_uuid() ws,gen_random_uuid() sn \gset
insert into auth.users(id,email,aud,role) values(:'actor',:'actor'||'@test.invalid','authenticated','authenticated');
insert into public.workspaces(id,name) values(:'ws','Stored search fixture');
insert into public.workspace_members(workspace_id,user_id,role) values(:'ws',:'actor','analyst');
insert into public.sources(workspace_id,id,url,source_family,access_method,config)
 values(:'ws','fixture','https://directory.example','incubator','http_text','{"permitted_retention":"listing_fields_only"}');
insert into public.source_snapshots(id,workspace_id,source_id,canonical_url,final_url,fetch_status,retrieved_at,source_family,parser_version)
 values(:'sn',:'ws','fixture','https://directory.example/list','https://directory.example/list','ok',now(),'incubator','fixture');
insert into public.companies(workspace_id,display_name) select :'ws','Fixture '||g from generate_series(1,2000) g;
with facts as (
 insert into public.claims(workspace_id,subject_type,subject_id,field_path,value,status,source_role,extractor_version)
 select :'ws','company',c.id,'product.description',jsonb_build_object('kind','text','text',
   case when c.display_name in ('Fixture 6','Fixture 11','Fixture 500','Fixture 1291','Fixture 1999') and f=1
     then 'resonant photonics' else 'test engineering' end),'excerpt_grounded','first_party','fixture'
 from public.companies c cross join generate_series(1,4) f where workspace_id=:'ws' returning id,value)
 insert into public.claim_support(workspace_id,claim_id,snapshot_id,quote,start_offset,end_offset)
 select :'ws',id,:'sn',value->>'text',0,length(value->>'text') from facts;
analyze public.companies;
analyze public.claims;
analyze public.claim_support;
insert into public.mandate_versions(workspace_id,is_current) values(:'ws',true) returning id as mid \gset
select public.submit_research(:'actor',:'ws',jsonb_build_object('schema_version','1.0','request_type','live_discovery','depth','quick_screen','query','electronics','idempotency_key',gen_random_uuid()))->>'job_id' as jid \gset
insert into public.qualification_assessments(workspace_id,company_id,mandate_version_id,research_as_of,assessed_at,rules_version,dimensions,job_id)
select :'ws',co.id,:'mid',current_date,now(),'fixture',jsonb_build_object(
  'product_startup',jsonb_build_object('state','review','evidence_claim_keys',jsonb_build_array(c.id)),
  'subtheme_relevance',jsonb_build_object('state','review','evidence_claim_keys',jsonb_build_array(c.id)),
  'india_base',jsonb_build_object('state','unknown','evidence_claim_keys','[]'::jsonb),
  'current_stage',jsonb_build_object('state','unknown','evidence_claim_keys','[]'::jsonb)),:'jid'
from public.companies co cross join lateral (select id from public.claims
  where workspace_id=co.workspace_id and subject_type='company' and subject_id=co.id order by id limit 1) c
where co.workspace_id=:'ws';
update public.workspace_members set role='viewer' where workspace_id=:'ws';
analyze public.qualification_assessments;

create function pg_temp.require(ok boolean, message text) returns void language plpgsql as $$
begin
  if ok is distinct from true then raise exception '%',message; end if;
end
$$;

set local role authenticated;
select set_config('request.jwt.claim.sub',:'actor',true) \g /dev/null
set local statement_timeout='8s';
\timing on

select pg_temp.require(count(*)=5,'exact search count')
from public.search_stored_companies(:'ws','resonant photonics');

with page as materialized (
  select * from public.search_stored_companies(:'ws','resonant photonics') order by display_name,id limit 11
)
select pg_temp.require(array_agg(display_name order by display_name,id)=array[
    'Fixture 11','Fixture 1291','Fixture 1999','Fixture 500','Fixture 6']
  and bool_and(coalesce(match_field='product.description' and match_value='resonant photonics'
    and source_url='https://directory.example/list' and assessment_id is not null
    and dimensions->'product_startup'->>'state'='review' and bucket='Unresolved identity',false)),'full search page') from page;

with page as materialized (
  select * from public.company_screening_results where workspace_id=:'ws' order by display_name,id limit 11
)
select pg_temp.require(count(*)=11 and min(display_name)='Fixture 1' and max(display_name)='Fixture 1007'
  and bool_and(coalesce(assessment_id is not null and dimensions->'product_startup'->>'state'='review'
    and bucket='Unresolved identity',false)),'first directory page') from page;

select pg_temp.require(count(*)=0,'reviewed-qualified count') from public.company_screening_results
where workspace_id=:'ws' and bucket='Reviewed qualified';
with page as materialized (
  select * from public.search_stored_companies(:'ws','test engineering') order by display_name,id limit 11
)
select pg_temp.require(count(*)=11 and min(display_name)='Fixture 1' and max(display_name)='Fixture 1007'
  and bool_and(coalesce(match_value='test engineering' and assessment_id is not null
    and dimensions->'product_startup'->>'state'='review',false)),'broad search page') from page;

select pg_temp.require(count(*)=2000,'screening status covers all assessed fixture companies')
from public.company_screening_results where workspace_id=:'ws' and bucket='Unresolved identity';
rollback;
