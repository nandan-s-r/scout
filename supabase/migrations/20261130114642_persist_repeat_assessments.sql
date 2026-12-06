-- Older pilot databases already applied the first identity-matching migration.
-- Preserve subsequent wrappers and grants when upgrading its implementation in place.
do $upgrade$
declare
  implementation regprocedure;
  definition text;
  old_call constant text := $old$response := public._commit_without_listing_match(p_worker_id,jsonb_set(p_body,'{candidate_claims}',rewritten));$old$;
begin
  for implementation in
    select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public' and p.proname in ('worker_commit_batch','_commit_metered_batch')
      and p.proargtypes='2950 3802'::oidvector and strpos(p.prosrc,old_call)>0
  loop
    definition := pg_get_functiondef(implementation);
    execute replace(definition,old_call,$new$p_body := jsonb_set(p_body,'{candidate_claims}',rewritten);
  if p_body ? 'qualification_assessments' then
    select coalesce(jsonb_agg(case when lookup->(item->>'subject_ref')->>'company_id' is null then item
      else jsonb_set(item,'{subject_ref}',lookup->(item->>'subject_ref')->'company_id') end order by seq),'[]'::jsonb)
      into rewritten from jsonb_array_elements(p_body->'qualification_assessments') with ordinality as a(item,seq);
    p_body := jsonb_set(p_body,'{qualification_assessments}',rewritten);
  end if;
  response := public._commit_without_listing_match(p_worker_id,p_body);$new$);
  end loop;
end
$upgrade$;
