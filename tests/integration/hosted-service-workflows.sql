-- Run on a migrated database. All synthetic records are rolled back.
begin;
do $setup$
declare actor uuid:=gen_random_uuid(); ws uuid:=gen_random_uuid();
  worker uuid:=gen_random_uuid(); company uuid:=gen_random_uuid();
begin
  perform set_config('scout.test_actor',actor::text,true);
  perform set_config('scout.test_ws',ws::text,true);
  perform set_config('scout.test_worker',worker::text,true);
  perform set_config('scout.test_company',company::text,true);
  insert into auth.users(id,email,email_confirmed_at)
    values(actor,actor::text||'@scout-verification.invalid',now());
  insert into public.workspaces(id,name) values(ws,'Scout workflow verification');
  insert into public.workspace_members(workspace_id,user_id,role) values(ws,actor,'admin');
  insert into public.mandate_versions(workspace_id,is_current,created_by) values(ws,true,actor);
  insert into public.worker_nodes(id,workspace_id,name) values(worker,ws,'Verification worker');
  insert into public.companies(id,workspace_id,display_name) values(company,ws,'Verification company');
end $setup$;

set local role service_role;
do $test$
declare actor uuid:=current_setting('scout.test_actor')::uuid;
  ws uuid:=current_setting('scout.test_ws')::uuid;
  worker uuid:=current_setting('scout.test_worker')::uuid;
  company uuid:=current_setting('scout.test_company')::uuid;
  input jsonb; submitted jsonb; replayed jsonb; claimed jsonb;
  heartbeat jsonb; result jsonb; job uuid; lease uuid; fence integer;
begin
  -- Exports must work with the exact invoker privileges used by Edge Functions.
  result:=public.research_export(actor,ws,jsonb_build_object('kind','profile','company_id',company));
  if result is null then raise exception 'TEST:Empty profile export'; end if;
  result:=public.research_export(actor,ws,jsonb_build_object('kind','weekly_operations','week_of',current_date));
  if result->>'timezone' is distinct from 'Asia/Kolkata' then raise exception 'TEST:Weekly export failed'; end if;

  result:=public.analyst_mutate(actor,ws,jsonb_build_object('op','add_note','company_id',company,
    'body','Synthetic private note','visibility','private'));
  if result is null then raise exception 'TEST:Private note write failed'; end if;
  result:=public.analyst_mutate(actor,ws,jsonb_build_object('op','create_shortlist',
    'name','Synthetic private shortlist','visibility','private'));
  if result is null then raise exception 'TEST:Shortlist write failed'; end if;

  input:=jsonb_build_object('schema_version','1.0','request_type','live_discovery',
    'query','Synthetic queue verification','depth','quick_screen',
    'target_results',1,'idempotency_key',gen_random_uuid());
  submitted:=public.submit_research(actor,ws,input);
  job:=(submitted->>'job_id')::uuid;
  replayed:=public.submit_research(actor,ws,input);
  if replayed->>'job_id' is distinct from job::text or not (replayed->>'replayed')::boolean then
    raise exception 'TEST:Research submission was not idempotent'; end if;
  claimed:=public.worker_claim(worker);
  if claimed#>>'{result,job,job,job_id}' is distinct from job::text then
    raise exception 'TEST:Worker could not claim the queued job'; end if;
  lease:=(claimed#>>'{result,job,lease_id}')::uuid;
  fence:=(claimed#>>'{result,job,fence}')::integer;
  heartbeat:=public.worker_heartbeat(worker,job,lease,fence,'{}'::jsonb);
  if heartbeat->>'lease_expires_at' is null then raise exception 'TEST:Heartbeat did not extend lease'; end if;
  perform public.worker_complete(worker,job,lease,fence,'completed','Synthetic queue test',array[]::text[]);
  begin
    perform public.worker_heartbeat(worker,job,lease,fence,'{}'::jsonb);
    raise exception 'TEST:Finished lease was reusable';
  exception when others then
    if sqlerrm<>'stale_lease' then raise; end if;
  end;

  -- Cancellation is exercised separately from successful completion.
  input:=jsonb_set(input,'{idempotency_key}',to_jsonb(gen_random_uuid()));
  submitted:=public.submit_research(actor,ws,input);
  result:=public.cancel_research(actor,(submitted->>'job_id')::uuid);
  if result->>'state' is distinct from 'cancelled' then raise exception 'TEST:Queued cancellation failed'; end if;
end $test$;
reset role;
select 'passed: service-role exports, private notes, shortlists; submit, replay, claim, heartbeat, complete, stale-lease rejection, cancellation; fixture rolled back' as result;
rollback;
