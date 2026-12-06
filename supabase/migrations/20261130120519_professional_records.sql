-- Published professional evidence is attached to a specific person/company role.
create table public.professional_records(
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces(id),
  role_id uuid not null,
  claim_id uuid not null unique,
  category text not null check(category in ('employment','education','prior_venture','publication','patent',
    'technical_work','professional_page','published_work_email','company_inbox')),
  started_on date, ended_on date,
  author_id uuid not null references auth.users(id),
  request_key uuid not null, input_hash bytea not null,
  check (ended_on is null or started_on is null or ended_on>=started_on),
  unique(workspace_id,author_id,request_key),
  foreign key(role_id,workspace_id) references public.company_person_roles(id,workspace_id),
  foreign key(claim_id,workspace_id) references public.claims(id,workspace_id)
);
alter table public.professional_records enable row level security;
alter table public.professional_records force row level security;
revoke all on public.professional_records from public, anon, authenticated;
grant select on public.professional_records to authenticated;
grant select,insert on public.professional_records to service_role;
create policy member_read on public.professional_records for select to authenticated using(public.is_member(workspace_id));
create index professional_records_by_role on public.professional_records(role_id,started_on desc);
create view public.professional_timeline with (security_invoker=true) as
 select r.workspace_id,r.id,r.role_id,r.category,r.started_on,r.ended_on,role.person_id,role.company_id,
   co.display_name as company_name,c.id as claim_id,c.value->>'text' as detail,c.status,
   s.quote,sn.canonical_url,sn.retrieved_at,sn.published_at
 from public.professional_records r join public.company_person_roles role on role.id=r.role_id
 join public.companies co on co.id=role.company_id join public.claims c on c.id=r.claim_id
 join public.claim_support s on s.claim_id=c.id join public.source_snapshots sn on sn.id=s.snapshot_id;
revoke all on public.professional_timeline from public,anon,authenticated;
grant select on public.professional_timeline to authenticated,service_role;

create function public.record_professional_evidence(p_user_id uuid,p_workspace_id uuid,p_input jsonb) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare
  role_id uuid := (p_input->>'role_id')::uuid;
  k uuid := (p_input->>'idempotency_key')::uuid;
  h bytea := sha256(convert_to(p_input::text,'UTF8'));
  cat text := p_input->>'category'; detail text := btrim(p_input->>'detail');
  src text := p_input->>'source_url'; citation text := p_input->>'quote';
  observed timestamptz := (p_input->>'observed_at')::timestamptz;
  pub date := (p_input->>'published_on')::date;
  started date := (p_input->>'started_on')::date; ended date := (p_input->>'ended_on')::date;
  reason text := btrim(p_input->>'reason'); r public.professional_records;
  snap uuid := gen_random_uuid(); cid uuid; fid text;
begin
  if coalesce(public._member_role(p_user_id,p_workspace_id),'') not in ('admin','analyst') then perform public._err('forbidden'); end if;
  if not exists(select from public.company_person_roles cp where cp.id=role_id and cp.workspace_id=p_workspace_id
    and cp.person_id=(p_input->>'person_id')::uuid) then perform public._err('not_found'); end if;
  if cat not in ('employment','education','prior_venture','publication','patent','technical_work','professional_page','published_work_email','company_inbox')
    or coalesce(p_input->>'source_role','') not in ('first_party','independent','official_record','syndicated','unknown')
    or coalesce(length(detail),0) not between 1 and 400 or coalesce(length(citation),0) not between 1 and 1200
    or coalesce(length(reason),0) not between 3 and 1000 or strpos(lower(citation),lower(detail))=0
    or observed is null or observed>clock_timestamp()+interval '5 minutes' or pub>(observed at time zone 'UTC')::date
    or ended<started or k is null or coalesce(src,'') !~ '^https?://[[:alnum:].-]+(:[0-9]+)?([/?#][^[:space:]]*)?$'
    then perform public._err('invalid_contract','Enter a dated public source and a detail found in its quote'); end if;
  if cat in ('published_work_email','company_inbox') and detail !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$'
    then perform public._err('invalid_contract','Enter one published business address'); end if;
  if cat='professional_page' and detail !~ '^https?://[[:alnum:].-]+([/?#][^[:space:]]*)?$'
    then perform public._err('invalid_contract','Enter a public professional URL'); end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text || p_user_id::text || k::text,0));
  select * into r from public.professional_records where workspace_id=p_workspace_id and author_id=p_user_id and request_key=k;
  if found then
    if r.input_hash<>h then perform public._err('idempotency_conflict'); end if;
    return jsonb_build_object('id',r.id,'claim_id',r.claim_id,'replayed',true);
  end if;
  insert into public.source_snapshots(id,workspace_id,source_id,canonical_url,final_url,fetch_status,retrieved_at,
      published_at,source_family,parser_version,excerpt,extraction_status)
    values(snap,p_workspace_id,'analyst_citation',src,src,'manual_observation',observed,pub::timestamp at time zone 'UTC',
      'analyst_entered_citation','professional-record-v1',citation,'extracted');
  fid := case when cat in ('professional_page','published_work_email','company_inbox') then 'contact.' else 'career.' end || cat;
  insert into public.claims(workspace_id,subject_type,subject_id,field_path,value,status,source_role,
      extractor_version,grounding_checked_by,reviewed_by,reviewed_at,review_reason,event_date)
    values(p_workspace_id,'company_person_role',role_id,fid,jsonb_build_object('kind','text','text',detail),
      'analyst_confirmed',p_input->>'source_role','professional-record-v1','analyst',p_user_id,now(),reason,started)
    returning id into cid;
  insert into public.claim_support(workspace_id,claim_id,snapshot_id,quote,start_offset,end_offset)
    values(p_workspace_id,cid,snap,citation,0,length(citation));
  insert into public.professional_records(workspace_id,role_id,claim_id,category,started_on,ended_on,author_id,request_key,input_hash)
    values(p_workspace_id,role_id,cid,cat,started,ended,p_user_id,k,h) returning * into r;
  insert into public.audit_events(workspace_id,actor_user_id,action,subject_type,subject_id)
    values(p_workspace_id,p_user_id,'professional_record_added','company_person_role',role_id);
  return jsonb_build_object('id',r.id,'claim_id',cid,'replayed',false);
end $$;
revoke all on function public.record_professional_evidence(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.record_professional_evidence(uuid,uuid,jsonb) to service_role;
