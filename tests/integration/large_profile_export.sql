-- Fresh synthetic workspace and user come from local.initialize.
insert into public.companies(id,workspace_id,display_name) values(:'company',:'ws','Large export fixture');
select public.submit_research(:'actor',:'ws',jsonb_build_object('schema_version','1.0','request_type','live_discovery',
  'query','Large export fixture','depth','quick_screen','idempotency_key',gen_random_uuid()))->>'job_id' as job \gset
update public.research_jobs set state='partial' where id=:'job';
insert into public.sources(workspace_id,id,url,source_family,access_method,config)
values(:'ws','export-fixture','https://example.invalid/evidence','fixture','http_text','{"permitted_retention":"body_allowed"}'),
  (:'ws','restricted-fixture','https://example.invalid/restricted','fixture','http_text','{"permitted_retention":"metadata_only"}');
insert into public.source_snapshots(id,workspace_id,source_id,canonical_url,final_url,fetch_status,
  retrieved_at,published_at,source_family,parser_version,excerpt)
select gen_random_uuid(),:'ws',id,url,url,'ok','2026-11-29','2026-11-27','fixture','fixture','Documented fixture evidence.'
from public.sources where workspace_id=:'ws' and id in ('export-fixture','restricted-fixture');
with members as (
  insert into public.claims(workspace_id,subject_type,subject_id,field_path,value,status,source_role,extractor_version,
    created_at,job_id,claim_key,valid_from,event_date)
  select :'ws','company',:'company',case i when 405 then 'name' else 'fixture.fact.'||i end,
    jsonb_build_object('kind','text','text',case i when 405 then 'Large export fixture' else 'Fixture fact '||i end),
    'excerpt_grounded','official_record','fixture', '2026-11-29'::timestamptz+i*interval '1 second',:'job','fixture-'||i,
    '2026-09-01','2026-08-01' from generate_series(1,405) i
  returning id,field_path
)
insert into public.claim_support(workspace_id,claim_id,snapshot_id,quote,start_offset,end_offset)
select :'ws',c.id,s.id,'Documented fixture evidence.',0,28 from members c
join public.source_snapshots s on s.workspace_id=:'ws' and s.source_id=
  case when c.field_path='fixture.fact.2' then 'restricted-fixture' else 'export-fixture' end;
select :'job';
