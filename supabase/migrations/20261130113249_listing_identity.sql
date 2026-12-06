-- Re-observing one identifiable row in one publication should add evidence to the
-- existing company. Name-only and ambiguous rows stay separate for analyst review.
create table public.listing_identities (
  workspace_id uuid not null references public.workspaces(id),
  record_hash bytea not null,
  company_id uuid not null,
  primary key(workspace_id, record_hash),
  foreign key(company_id, workspace_id) references public.companies(id, workspace_id)
);
alter table public.listing_identities enable row level security;
alter table public.listing_identities force row level security;
revoke all on public.listing_identities from public,anon,authenticated;

create function public._listing_hash(source_id text, publication text, fields jsonb) returns bytea
language sql immutable strict set search_path = '' as $$
  select case when jsonb_typeof(fields->'name'->'text')='string' and
     (fields->'website'->>'kind'='url'
      or (fields ? 'national_startup_awards.category' and fields ? 'national_startup_awards.reported_state')
      or (fields ? 'samarth.programme' and fields ? 'samarth.selection'))
    then sha256(convert_to(jsonb_build_array(source_id,publication,fields)::text,'UTF8')) end;
$$;

-- Recover associations for previously committed rows. Ambiguous historical records
-- cannot establish a preferred company.
with observations as (
  select c.workspace_id,c.subject_id,s.id,s.source_id,s.canonical_url,
    jsonb_object_agg(c.field_path,c.value) as fields
  from public.claims c join public.claim_support cs on cs.claim_id=c.id and cs.workspace_id=c.workspace_id
    join public.source_snapshots s on s.id=cs.snapshot_id and s.workspace_id=c.workspace_id
    join public.research_jobs j on j.id=c.job_id and j.kind='discovery'
  where c.subject_type='company' and c.status in ('excerpt_grounded','analyst_confirmed')
  group by c.workspace_id,c.subject_id,s.id,s.source_id,s.canonical_url
), keys as (
  select workspace_id,subject_id,public._listing_hash(source_id,canonical_url,fields) as hash from observations
)
insert into public.listing_identities(workspace_id,record_hash,company_id)
select workspace_id,hash,min(subject_id::text)::uuid from keys where hash is not null
group by workspace_id,hash having count(distinct subject_id)=1;

alter function public.worker_commit_batch(uuid,jsonb) rename to _commit_without_listing_match;
revoke execute on function public._commit_without_listing_match(uuid,jsonb) from service_role;
create function public.worker_commit_batch(p_worker_id uuid,p_body jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  j public.research_jobs := public._check_lease(p_worker_id,(p_body->>'job_id')::uuid,
    (p_body->>'lease_id')::uuid,(p_body->>'fence')::int);
  prior_job uuid;
  lookup jsonb;
  rewritten jsonb;
  response jsonb;
begin
  select job_id into prior_job from public.job_batches where workspace_id=j.workspace_id
    and idempotency_key=(p_body->>'idempotency_key')::uuid;
  if prior_job is not null and prior_job<>j.id then perform public._err('idempotency_conflict'); end if;
  if j.kind <> 'discovery' or prior_job is not null or jsonb_array_length(p_body->'candidate_claims')=0 then
    return public._commit_without_listing_match(p_worker_id,p_body);
  end if;

  -- Serialize at most one short identity-changing discovery transaction per workspace.
  perform 1 from public.workspaces where id=j.workspace_id for update;
  with observations as (
    select c->>'subject_ref' as ref, s->>'source_id' as source_id,s->>'canonical_url' as publication,
      jsonb_object_agg(c->>'field_path',c->'value') as fields,
      max(c->>'claim_key') filter(where c->>'field_path'='name') as name_key,
      array_agg(c->>'claim_key') as claim_keys
    from jsonb_array_elements(p_body->'candidate_claims') c
    join jsonb_array_elements(p_body->'snapshots') s on s->>'snapshot_id'=c->'support'->0->>'snapshot_id'
    where c->>'subject_type'='company' and c->>'subject_ref' like 'tmp:%' and c->>'status'='excerpt_grounded'
    group by 1,2,3
    having count(*)=count(distinct c->>'field_path')
  ), fingerprints as (
    select ref,name_key,claim_keys,public._listing_hash(source_id,publication,fields) as hash from observations
  ), unambiguous as (
    select *,count(*) over(partition by hash) as occurrences,count(*) over(partition by ref) as publications from fingerprints
  )
  select coalesce(jsonb_object_agg(ref,jsonb_build_object('hash',encode(hash,'hex'),'company_id',m.company_id,
    'name_key',name_key,'claim_keys',claim_keys)),'{}') into lookup from unambiguous u
    left join public.listing_identities m on m.workspace_id=j.workspace_id and m.record_hash=u.hash
    where hash is not null and occurrences=1 and publications=1;
  select jsonb_agg(case when lookup->(item->>'subject_ref')->>'company_id' is null then item
    else jsonb_set(item,'{subject_ref}',lookup->(item->>'subject_ref')->'company_id') end order by seq)
    into rewritten from jsonb_array_elements(p_body->'candidate_claims') with ordinality as c(item,seq);
  p_body := jsonb_set(p_body,'{candidate_claims}',rewritten);
  if p_body ? 'qualification_assessments' then
    select coalesce(jsonb_agg(case when lookup->(item->>'subject_ref')->>'company_id' is null then item
      else jsonb_set(item,'{subject_ref}',lookup->(item->>'subject_ref')->'company_id') end order by seq),'[]'::jsonb)
      into rewritten from jsonb_array_elements(p_body->'qualification_assessments') with ordinality as a(item,seq);
    p_body := jsonb_set(p_body,'{qualification_assessments}',rewritten);
  end if;
  response := public._commit_without_listing_match(p_worker_id,p_body);
  insert into public.listing_identities(workspace_id,record_hash,company_id)
    select j.workspace_id,decode(entry.value->>'hash','hex'),c.subject_id
    from jsonb_each(lookup) entry join public.claims c on c.workspace_id=j.workspace_id and c.job_id=j.id
      and c.commit_id=(response->'result'->>'commit_id')::uuid and c.claim_key=entry.value->>'name_key'
    where entry.value->>'company_id' is null and not exists (
      select from jsonb_array_elements(response->'result'->'rejected_claims') r
      where (entry.value->'claim_keys') ? (r->>'claim_key'))
    on conflict do nothing;
  return response;
end $$;
revoke all on function public.worker_commit_batch(uuid,jsonb),public._listing_hash(text,text,jsonb) from public,anon,authenticated;
grant execute on function public.worker_commit_batch(uuid,jsonb) to service_role;
