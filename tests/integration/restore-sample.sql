-- Seed the disposable source through the same queue, evidence and analyst RPCs as the app.
select worker_id as worker from public.worker_authenticate(encode(sha256(convert_to('fixture-only-scoped-worker-credential','utf8')),'hex')) \gset
select public.submit_research(:'uid', :'ws', jsonb_build_object(
  'schema_version','1.0','request_type','live_discovery','depth','quick_screen',
  'query','silicon photonics','idempotency_key',gen_random_uuid()))->>'job_id' as parent \gset
select public.worker_claim_with_sources(:'worker','[{"id":"example_cohort","origin":"https://example.org","family":"incubator",
 "terms":"allowed","robots":"allowed","retention":"listing_fields_only","readiness":"ready","interval_seconds":86400}]'::jsonb)->'result'->'job' as lease \gset
select public.worker_discovery_plan(:'worker', :'parent',
  (:'lease'::jsonb->>'lease_id')::uuid, (:'lease'::jsonb->>'fence')::int,
  jsonb_build_object('version',1,'topic','silicon photonics','phrases',jsonb_build_array('silicon photonics'),
    'source_targets',jsonb_build_array(jsonb_build_object('source_id','example_cohort','config_hash',repeat('a',64))),
    'evidence_questions',jsonb_build_array('What was demonstrated?'),'vocabulary_version','test-v1',
    'page_limit',1,'search_limit',0));
select gen_random_uuid() as page_attempt \gset
select public.worker_reserve_usage(:'worker',jsonb_build_object(
  'job_id',:'parent','lease_id',:'lease'::jsonb->>'lease_id','fence',(:'lease'::jsonb->>'fence')::int,
  'attempt_id',:'page_attempt','provider','http','source_id','example_cohort',
  'resources','[{"resource":"page_fetch","units":1}]'::jsonb));
with base as (
  select (:'batch')::jsonb as data
), claims as (
  select data, jsonb_set(data->'candidate_claims'->0,'{subject_ref}',to_jsonb(:'co'::text)) as product
    from base
), input as (
  select jsonb_set(data->'snapshots','{0,source_id}','"example_cohort"') as snapshots,jsonb_build_array(
    product || jsonb_build_object('claim_key','restore-name','field_path','name',
      'value',jsonb_build_object('kind','text','text','Lumen Photonics Pvt Ltd'),
      'support',jsonb_build_array(product->'support'->0 ||
        '{"quote":"Lumen Photonics Pvt Ltd","start_offset":0,"end_offset":23}'::jsonb)), product
  ) as candidate_claims, '[]'::jsonb as qualification_assessments from claims
), payload as (
  select to_jsonb(input) as evidence from input
)
select public.worker_commit_batch(:'worker', (:'batch')::jsonb || evidence || jsonb_build_object(
  'job_id',:'parent','lease_id',(:'lease')::jsonb->>'lease_id','fence',(:'lease')::jsonb->'fence',
  'usage_receipts',jsonb_build_array(jsonb_build_object('attempt_id',:'page_attempt','provider','http',
    'resource','page_fetch','units',1,'outcome','charged','source_not_before',now()+interval '2 days')),
  'output_hash',encode(sha256(convert_to(evidence::text,'utf8')),'hex')))
  from payload \g /dev/null
select public.worker_complete(:'worker',:'parent',((:'lease')::jsonb->>'lease_id')::uuid,
  ((:'lease')::jsonb->>'fence')::int,'partial','Source listing observed',array['Further research required']) \g /dev/null
select public.worker_claim(:'worker')->'result'->'job' as child_lease \gset
select (:'child_lease')::jsonb->'job'->>'job_id' as child \gset
select public.worker_complete(:'worker',:'child',((:'child_lease')::jsonb->>'lease_id')::uuid,
  ((:'child_lease')::jsonb->>'fence')::int,'partial','Company screen finished',array['Current stage unknown']) \g /dev/null
select id as cited from public.claims where job_id=:'parent' and field_path='product.description' \gset

select gen_random_uuid() as decision \gset
select public.decision_mutate(:'uid',:'ws',jsonb_build_object('op','decision_create','decision_id',:'decision',
  'company_id',:'co','label','watch','rationale','Check integration data.','research_as_of',current_date,
  'considered_job_id',:'child','evidence_claim_ids',jsonb_build_array(:'cited'))) \g /dev/null
select public.decision_mutate(:'uid',:'ws',jsonb_build_object('op','decision_revise','decision_id',:'decision',
  'expected_version',1,'label','pursue','rationale','Review the reported transceiver.','research_as_of',current_date,
  'considered_job_id',:'child','evidence_claim_ids',jsonb_build_array(:'cited'))) \g /dev/null
insert into public.people(workspace_id,display_name) values(:'ws','Test Recipient') returning id as person \gset
select public.analyst_mutate(:'uid',:'ws','{"op":"save_sender","sender_name":"Test Analyst","title":"Analyst","signature":"Test Analyst, Fixture"}')->>'id' as sender \gset
select public.request_draft(:'uid',:'ws',jsonb_build_object('schema_version','1.0','recipient_person_id',:'person',
  'sender_profile_id',:'sender','evidence_claim_ids',jsonb_build_array(:'cited'),'format','email',
  'goal','Could we discuss the transceiver?','idempotency_key',gen_random_uuid()))->>'draft_id' as draft \gset
select public.worker_claim(:'worker') \g /dev/null
select public.analyst_mutate(:'uid',:'ws',jsonb_build_object('op','revise_draft','draft_id',:'draft',
  'body','Human-reviewed transceiver question.','expected_revision',1)) \g /dev/null

-- Memo saves use the Edge function's service-role RPC with the verified user.
set local role service_role;
select gen_random_uuid() as memo_id \gset
select public.company_memos(:'uid',:'ws',jsonb_build_object(
  'op','save','company_id',:'co','memo_id',:'memo_id','expected_version',0,
  'idempotency_key',gen_random_uuid(),'title','Device assessment','sections',
  jsonb_build_object('company_product','Transceiver [['||:'cited'||']]'),'claim_ids',jsonb_build_array(:'cited'))) \g /dev/null
select public.company_memos(:'uid',:'ws',jsonb_build_object(
  'op','save','company_id',:'co','memo_id',:'memo_id','expected_version',1,
  'idempotency_key',gen_random_uuid(),'title','Device assessment after review','sections',
  jsonb_build_object('technology','Verify integration [['||:'cited'||']]'),'claim_ids',jsonb_build_array(:'cited'))) \g /dev/null
reset role;

-- Financial scenario RPCs obtain the owner directly from the signed-in role.
set local role authenticated;
select set_config('request.jwt.claim.sub',:'uid',true) \g /dev/null
select gen_random_uuid() as scenario_id, '{
  "instrument":"fully_diluted_priced_equity","currency":"INR",
  "entry":{"date":"2024-01-01","valuation_basis":"pre_money","valuation":"800","round_total":"200","investment":"100"},
  "rounds":[{"date":"2024-12-31","valuation_basis":"post_money","valuation":"2500","round_total":"500","investment":"150"}],
  "exit":{"date":"2025-12-31","equity_value":"5000"}
}'::jsonb as assumptions \gset
select public.save_investment_scenario(:'ws',:'co',:'scenario_id',0,gen_random_uuid(),'Expansion',:'assumptions') \g /dev/null
select public.save_investment_scenario(:'ws',:'co',:'scenario_id',1,gen_random_uuid(),'Expansion upside',
  jsonb_set(jsonb_set(:'assumptions','{rounds,0,investment}','"125"'),'{exit,equity_value}','"9007199254740993.123456"')) \g /dev/null
