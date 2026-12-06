-- Analyst's source journal. Shared submissions additionally project a reviewed fact into the
-- research ledger. Private entries never enter snapshots, claims, worker jobs or provider inputs.
alter table public.companies add column primary_domain_claim_id uuid,
  add foreign key(primary_domain_claim_id,workspace_id) references public.claims(id,workspace_id);

create table public.analyst_evidence_entries (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null,
  author_id uuid not null references auth.users,
  submission_key uuid not null,
  company_id uuid not null,
  visibility text not null check (visibility in ('private','team')),
  input jsonb not null,
  claim_id uuid,
  created_at timestamptz not null default now(),
  unique(workspace_id,author_id,submission_key),
  foreign key(company_id,workspace_id) references public.companies(id,workspace_id),
  foreign key(claim_id,workspace_id) references public.claims(id,workspace_id)
);
alter table public.analyst_evidence_entries enable row level security;
alter table public.analyst_evidence_entries force row level security;
revoke all on public.analyst_evidence_entries from public,anon,authenticated;
grant select on public.analyst_evidence_entries to authenticated;
grant select,insert on public.analyst_evidence_entries to service_role;
create policy journal_owner on public.analyst_evidence_entries for select to authenticated
  using (author_id=auth.uid() and public.is_member(workspace_id));
create index journal_company on public.analyst_evidence_entries(workspace_id,company_id,author_id,created_at desc);

create function public.record_analyst_evidence(p_user_id uuid,p_workspace_id uuid,p_input jsonb)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare
  prior public.analyst_evidence_entries;
  co public.companies;
  legal public.legal_entities;
  sid uuid:=gen_random_uuid(); cid uuid; entry_id uuid;
  skey uuid:=(p_input->>'submission_key')::uuid;
  fid text:=p_input->>'field'; val text:=btrim(p_input->>'value'); src text:=p_input->>'source_url';
  citation text:=p_input->>'quote'; rationale text:=btrim(p_input->>'reason'); vis text:=p_input->>'visibility';
  source_role text:=p_input->>'source_role'; observed timestamptz:=(p_input->>'observed_at')::timestamptz;
  published date:=(p_input->>'published_on')::date; effective date:=(p_input->>'effective_on')::date;
  incorporation date; typed jsonb; company_domain text; target uuid; target_type text:='company';
  new_company boolean:=p_input->>'op'='create_company_from_source';
begin
  if coalesce(public._member_role(p_user_id,p_workspace_id),'') not in ('analyst','admin') then perform public._err('forbidden'); end if;
  if skey is null or p_input->>'op' not in ('create_company_from_source','record_company_evidence')
    or coalesce(vis,'') not in ('private','team')
    or coalesce(fid,'') not in ('name','website','headquarters.country','operating_base.country','parent.country',
      'legal.incorporation_date','stage.assessed_current','product.description','team.reported_founder','subtheme.relevance','product.startup')
    or coalesce(length(val),0) not between 1 and 500 or coalesce(length(btrim(citation)),0)=0 or length(citation)>1200
    or coalesce(length(rationale),0) not between 3 and 1000
    or coalesce(source_role,'') not in ('first_party','official_record','independent','syndicated','unknown')
    or src is null or length(src)>2000 or src !~* '^https?://[[:alnum:]-]+(\.[[:alnum:]-]+)+(:[0-9]{1,5})?([/?#][^[:space:]\\]*)?$'
    or observed is null or observed > now()+interval '2 minutes' or published>(observed at time zone 'Asia/Kolkata')::date
    or effective>(observed at time zone 'Asia/Kolkata')::date then
    perform public._err('invalid_contract','Check the source, dates and cited fact'); end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text||p_user_id::text||skey::text,0));
  select * into prior from public.analyst_evidence_entries
    where workspace_id=p_workspace_id and author_id=p_user_id and submission_key=skey;
  if found then
    if prior.input<>p_input then perform public._err('idempotency_conflict'); end if;
    return jsonb_build_object('id',prior.id,'company_id',prior.company_id,'claim_id',prior.claim_id);
  end if;
  if new_company then
    if fid<>'name' or vis<>'team' or p_input ? 'company_id' or length(val)>200 then perform public._err('invalid_contract'); end if;
    insert into public.companies(workspace_id,display_name) values(p_workspace_id,val) returning * into co;
  else
    select * into co from public.companies where id=(p_input->>'company_id')::uuid and workspace_id=p_workspace_id for update;
    if not found then perform public._err('not_found','Company unavailable'); end if;
  end if;
  typed:=jsonb_build_object('kind','text','text',val);
  if fid='name' and length(val)>200 then perform public._err('invalid_contract','Name is too long'); end if;
  if fid in ('name','team.reported_founder') and strpos(lower(citation),lower(val))=0 then
    perform public._err('invalid_contract','The exact quote must contain the reported name'); end if;
  if fid in ('headquarters.country','operating_base.country','parent.country') and val !~ '^[A-Z]{2}$' then
    perform public._err('invalid_contract','Use a two-letter country code'); end if;
  if fid='stage.assessed_current' and (effective is null or val not in ('pre-seed','seed','pre-Series A','Series A or later','bootstrapped','unknown')) then
    perform public._err('invalid_contract','Select a current stage and its assessment date'); end if;
  if fid='product.startup' and val not in ('supported','contradicted') then perform public._err('invalid_contract'); end if;
  if fid='website' then
    if val !~* '^https?://[a-z0-9-]+(\.[a-z0-9-]+)+/?$' then perform public._err('invalid_contract','Use the company homepage with its full scheme'); end if;
    company_domain:=lower(split_part(regexp_replace(val,'^https?://','','i'),'/',1));
    typed:=jsonb_build_object('kind','url','url',val);
  end if;
  if fid='legal.incorporation_date' then
    if source_role<>'official_record' or val !~ '^\d{4}-\d{2}-\d{2}$' then
      perform public._err('invalid_contract','An exact date from an official legal record is required'); end if;
    begin incorporation:=val::date;
    exception when datetime_field_overflow or invalid_datetime_format then perform public._err('invalid_contract','Invalid incorporation date'); end;
    if incorporation>(observed at time zone 'Asia/Kolkata')::date then perform public._err('invalid_contract','Incorporation postdates observation'); end if;
    if p_input ? 'legal_entity_id' then
      select * into legal from public.legal_entities where workspace_id=p_workspace_id and company_id=co.id and id=(p_input->>'legal_entity_id')::uuid;
      if not found then perform public._err('not_found','Legal entity unavailable'); end if;
    elsif coalesce(length(btrim(p_input->>'legal_name')),0) not between 1 and 200 then
      perform public._err('invalid_contract','Choose a legal entity or identify a distinct one'); end if;
    typed:=jsonb_build_object('kind','date','precision','day','date',val);
  end if;
  if vis='team' then
    target:=co.id;
    if fid='website' then
      if co.primary_domain is not null and lower(co.primary_domain)<>company_domain then
        perform public._err('idempotency_conflict','Company already has a different canonical domain'); end if;
      insert into public.company_domains(workspace_id,company_id,domain) values(p_workspace_id,co.id,company_domain)
        on conflict(workspace_id,domain) do nothing;
      if not exists(select from public.company_domains where workspace_id=p_workspace_id and domain=company_domain and company_id=co.id)
        or exists(select from public.companies where workspace_id=p_workspace_id and id<>co.id and lower(primary_domain)=company_domain) then
        perform public._err('idempotency_conflict','Another company has this domain. Review its identity first.'); end if;

    elsif fid='legal.incorporation_date' then
      if legal.id is null then
        insert into public.legal_entities(workspace_id,company_id,legal_name)
          values(p_workspace_id,co.id,btrim(p_input->>'legal_name')) returning * into legal;
      end if;
      target:=legal.id; target_type:='legal_entity';
    end if;
    insert into public.source_snapshots(id,workspace_id,source_id,canonical_url,final_url,fetch_status,retrieved_at,
      published_at,source_family,parser_version,excerpt,extraction_status)
      values(sid,p_workspace_id,'analyst_citation',src,src,'manual_observation',observed,published::timestamp at time zone 'UTC',
      'analyst_entered_citation','manual-v1',citation,'not_extracted');
    insert into public.claims(workspace_id,subject_type,subject_id,field_path,value,status,source_role,origin_family,
      valid_from,event_date,extractor_version,grounding_checked_by,reviewed_by,reviewed_at,review_reason)
      values(p_workspace_id,target_type,target,fid,typed,'analyst_confirmed',source_role,lower(split_part(split_part(src,'/',3),':',1)),
        effective,incorporation,'manual-v1','analyst',p_user_id,now(),rationale) returning id into cid;
    insert into public.claim_support(workspace_id,claim_id,snapshot_id,quote,start_offset,end_offset)
      values(p_workspace_id,cid,sid,citation,0,char_length(citation));
    if fid='website' and (co.primary_domain is null or co.primary_domain_claim_id is not null) then
      update public.companies set primary_domain=company_domain,primary_domain_claim_id=cid where id=co.id;
    end if;
    if legal.id is not null and legal.incorporation_date is null then
      update public.legal_entities set incorporation_date=incorporation,incorporation_claim_id=cid where id=legal.id;
    end if;
    update public.companies set updated_at=now() where id=co.id;
  end if;
  insert into public.analyst_evidence_entries(workspace_id,author_id,company_id,submission_key,visibility,input,claim_id)
    values(p_workspace_id,p_user_id,co.id,skey,vis,p_input,cid) returning id into entry_id;
  insert into public.audit_events(workspace_id,actor_user_id,action,subject_type,subject_id)
    values(p_workspace_id,p_user_id,'analyst_citation_recorded','evidence_entry',entry_id);
  return jsonb_build_object('id',entry_id,'company_id',co.id,'claim_id',cid);
end $$;
revoke all on function public.record_analyst_evidence(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.record_analyst_evidence(uuid,uuid,jsonb) to service_role;

-- Withdraw the projection from the profile when its specific supporting source is rejected.
-- Keep the claim and citation so the reviewer can see what changed.
create function public._withdraw_manual_identity() returns trigger
language plpgsql security invoker set search_path='' as $$
begin
  if new.field_path='website' then
    delete from public.company_domains d using public.companies c
      where c.id=new.subject_id and c.workspace_id=new.workspace_id and c.primary_domain_claim_id=new.id
        and d.company_id=c.id and d.workspace_id=c.workspace_id and d.domain=c.primary_domain;
    update public.companies set primary_domain=null,primary_domain_claim_id=null,updated_at=now()
      where workspace_id=new.workspace_id and id=new.subject_id and primary_domain_claim_id=new.id;
  elsif new.field_path='legal.incorporation_date' then
    update public.legal_entities set incorporation_date=null,incorporation_claim_id=null
      where workspace_id=new.workspace_id and id=new.subject_id and incorporation_claim_id=new.id;
  end if;
  return new;
end $$;
revoke all on function public._withdraw_manual_identity() from public,anon,authenticated;
create trigger withdraw_manual_identity after update of status on public.claims for each row
  when (new.extractor_version='manual-v1' and old.status is distinct from new.status and new.status in ('rejected','disputed'))
  execute function public._withdraw_manual_identity();
