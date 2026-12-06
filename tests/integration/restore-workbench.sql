-- Read using the same roles and operations used by the company workbench.
begin;
set local role service_role;
select public.company_memos(:'uid',:'ws',jsonb_build_object('op','list','company_id',:'co'))
  #>>'{memos,0,id}' as memo_id \gset
select jsonb_agg(public.company_memos(:'uid',:'ws',jsonb_build_object('op','open','company_id',:'co',
  'memo_id',:'memo_id','version',v)) order by v) as opened from generate_series(1,2) v \gset
reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub',:'uid',true) \g /dev/null
with history as (
  select m.record, r.version, to_jsonb(s) as scenario, to_jsonb(r) as revision
  from jsonb_array_elements(:'opened') m(record)
  join public.investment_scenarios s on s.workspace_id=:'ws' and s.company_id=:'co'
    and s.owner_id=:'uid' and s.current_version=2
  join public.investment_scenario_revisions r on r.workspace_id=s.workspace_id
    and r.owner_id=s.owner_id and r.scenario_id=s.id and r.version=(m.record#>>'{memo,version}')::integer
  join public.claims c on c.id=(m.record#>>'{memo,facts,0,claim_id}')::uuid and c.field_path='product.description'
  join public.claim_support cs on cs.claim_id=c.id and cs.id=(m.record#>>'{memo,facts,0,support_id}')::uuid
  join public.source_snapshots snap on snap.id=cs.snapshot_id and snap.id=(m.record#>>'{memo,facts,0,snapshot_id}')::uuid
  where m.record#>>'{memo,visibility}'='private' and m.record#>>'{memo,facts,0,available}'='true'
    and cs.quote=m.record#>>'{memo,facts,0,quote}'
    and (m.record#>>'{memo,sections,company_product}'='Transceiver [['||c.id||']]'
      or m.record#>>'{memo,sections,technology}'='Verify integration [['||c.id||']]')
)
select jsonb_agg(to_jsonb(h) order by version) from history h
having count(*)=2
  and array_agg(record#>>'{memo,title}' order by version)=array['Device assessment','Device assessment after review']
  and array_agg(revision#>'{assumptions,exit,equity_value}' order by version)=array['"5000"'::jsonb,'"9007199254740993.123456"'::jsonb]
  and array_agg(revision#>'{result,gross_proceeds}' order by version)=array['"700"'::jsonb,'"1170935903116329.106049"'::jsonb]
  and array_agg(revision#>'{result,exit_ownership}' order by version)=array['"0.14"'::jsonb,'"0.13"'::jsonb];
rollback;
