-- Each report stays attributable to a source. Grouping two reports under one event is an explicit analyst choice.
create table public.funding_submissions (
  workspace_id uuid not null, author_id uuid not null references auth.users, submission_key uuid not null,
  event_id uuid not null, input jsonb not null,
  primary key (workspace_id,author_id,submission_key),
  foreign key (event_id,workspace_id) references public.funding_events(id,workspace_id)
);
alter table public.funding_submissions enable row level security;
revoke all on public.funding_submissions from public,anon,authenticated;
grant select,insert on public.funding_submissions to service_role;

create function public._reported_money(phrase text, citation text, instrument text) returns jsonb
language plpgsql immutable set search_path='' as $$
declare
  -- Parse complete monetary expressions in the quote. A prefix of "INR 10 crore" is not ten rupees.
  pattern text := '((₹|[A-Z]{3})[[:blank:]]*([0-9]+(?:,[0-9]+)*(?:\.[0-9]+)?)(?:[[:blank:]]+(crores?|lakhs?|million|billion))?)';
  m text[]; unit_multiplier numeric; n numeric; curr text;
begin
  for m in select regexp_matches(citation,'(?<![[:alnum:]_])'||pattern||'(?![[:alnum:]_]|[.,][0-9])','gi') loop
    if m[1] <> phrase or (m[2]<>'₹' and m[2] !~ '^[A-Z]{3}$') then continue; end if;
    m[4]:=lower(m[4]);
    if m[3] !~ '^(?:[0-9]+|[0-9]{1,3}(?:,[0-9]{3})+|[0-9]{1,2}(?:,[0-9]{2})+,[0-9]{3})(?:\.[0-9]+)?$'
      then perform public._err('invalid_contract','Invalid digit grouping'); end if;
    curr := case m[2] when '₹' then 'INR' else m[2] end;
    if m[4] in ('crore','crores','lakh','lakhs') and curr <> 'INR' then
      perform public._err('invalid_contract','Indian scale is supported for INR amounts'); end if;
    unit_multiplier:=case when m[4] in ('crore','crores') then 10000000 when m[4] in ('lakh','lakhs') then 100000
      when m[4]='million' then 1000000 when m[4]='billion' then 1000000000 else 1 end;
    n:=replace(m[3],',','')::numeric*unit_multiplier;
    return jsonb_build_object('kind','money','amount',trim_scale(n)::text,'currency',curr,'original_text',phrase,'instrument',instrument);
  end loop;
  perform public._err('invalid_contract','Quote the complete amount with its currency and scale');
end $$;

create function public.record_funding_report(p_user_id uuid,p_workspace_id uuid,p_input jsonb)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare
  sk uuid:=(p_input->>'submission_key')::uuid; prior public.funding_submissions;
  company uuid:=(p_input->>'company_id')::uuid; event uuid:=(p_input->>'event_id')::uuid; sid uuid:=gen_random_uuid();
  src text:=p_input->>'source_url'; citation text:=p_input->>'quote'; role_name text:=p_input->>'source_role';
  seen timestamptz:=(p_input->>'observed_at')::timestamptz; pub date:=(p_input->>'published_on')::date;
  event_day date:=(p_input->>'event_on')::date; inst text:=p_input->>'instrument'; scope text:=p_input->>'amount_scope';
  original text:=p_input->>'reported_amount'; party text:=p_input->>'party'; label text:=p_input->>'round_label';
  fields jsonb; fact record; cid uuid; funding_type text;
begin
  if coalesce(public._member_role(p_user_id,p_workspace_id),'') not in ('admin','analyst') then perform public._err('forbidden'); end if;
  if sk is null or company is null or src is null or length(src)>2000
    or src !~* '^https?://[[:alnum:]-]+(\.[[:alnum:]-]+)+(:[0-9]{1,5})?([/?#][^[:space:]\\]*)?$'
    or coalesce(length(btrim(citation)),0) not between 1 and 1200
    or coalesce(role_name,'') not in ('first_party','official_record','independent','syndicated','unknown')
    or coalesce(inst,'') not in ('equity','debt','grant','convertible','unknown')
    or coalesce(scope,'') not in ('individual_closing','financing_total','unspecified')
    or seen is null or seen>now()+interval '2 minutes' or pub>(seen at time zone 'UTC')::date
    or event_day>pub or event_day>(seen at time zone 'UTC')::date or coalesce(length(original),0)>200
    or coalesce(length(party),0)>200 or coalesce(length(label),0)>120 then
    perform public._err('invalid_contract','Check the event, quote, source and dates'); end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text||p_user_id::text||sk::text,0));
  select * into prior from public.funding_submissions where workspace_id=p_workspace_id and author_id=p_user_id and submission_key=sk;
  if found then
    if prior.input <> p_input then perform public._err('idempotency_conflict'); end if;
    return jsonb_build_object('event_id',prior.event_id);
  end if;
  if not exists(select 1 from public.companies where id=company and workspace_id=p_workspace_id) then perform public._err('not_found'); end if;
  if event is null then
    insert into public.funding_events(workspace_id,company_id) values(p_workspace_id,company) returning id into event;
  elsif not exists(select 1 from public.funding_events where id=event and company_id=company and workspace_id=p_workspace_id) then
    perform public._err('not_found','Funding event unavailable for this company'); end if;
  if (party is not null and (length(btrim(party))=0 or position(lower(party) in lower(citation))=0))
    or (label is not null and (length(btrim(label))=0 or position(lower(label) in lower(citation))=0)) then
    perform public._err('invalid_contract','Party name and round label must appear in the quote'); end if;
  if event_day is not null and not exists(select from unnest(array[
    event_day::text,to_char(event_day,'FMDD FMMonth YYYY'),to_char(event_day,'FMDD Mon YYYY'),
    to_char(event_day,'FMMonth FMDD, YYYY'),to_char(event_day,'Mon FMDD, YYYY')]) d
      where position(lower(d) in lower(citation))>0) then
    perform public._err('invalid_contract','The reported event date must appear in the quote'); end if;
  if inst='unknown' and party is null and label is null and original is null then
    perform public._err('invalid_contract','Include a reported instrument, party, label or amount'); end if;
  funding_type:=case inst when 'equity' then '\m(equity|shares?)\M' when 'debt' then '\m(debt|loan|borrowed|credit)\M'
    when 'convertible' then '\m(convertible|SAFE)\M' when 'grant' then '\mgrants?\M' end;
  if funding_type is not null and citation !~* funding_type then perform public._err('invalid_contract','Check the cited instrument or choose Unknown'); end if;
  fields:=jsonb_build_object('funding.instrument',jsonb_build_object('kind','text','text',inst));
  if original is not null then
    fields:=fields||jsonb_build_object('funding.amount',public._reported_money(original,citation,inst));
  end if;
  if scope<>'unspecified' then fields:=fields||jsonb_build_object('funding.amount_scope',jsonb_build_object('kind','text','text',scope)); end if;
  if party is not null then fields:=fields||jsonb_build_object('funding.reported_party',jsonb_build_object('kind','text','text',party)); end if;
  if label is not null then fields:=fields||jsonb_build_object('funding.round_label',jsonb_build_object('kind','text','text',label)); end if;
  if event_day is not null then fields:=fields||jsonb_build_object('funding.event_date',jsonb_build_object('kind','date','precision','day','date',event_day)); end if;
  insert into public.source_snapshots(id,workspace_id,source_id,canonical_url,final_url,fetch_status,retrieved_at,
    published_at,source_family,parser_version,excerpt,extraction_status)
  values(sid,p_workspace_id,'analyst_citation',src,src,'manual_observation',seen,pub::timestamp at time zone 'UTC',
    'analyst_entered_citation','funding-intake-v1',citation,'not_extracted');
  for fact in select * from jsonb_each(fields) loop
    insert into public.claims(workspace_id,subject_type,subject_id,field_path,value,status,source_role,origin_family,
      event_date,extractor_version,grounding_checked_by)
    values(p_workspace_id,'funding_event',event,fact.key,fact.value,'excerpt_grounded',role_name,
      lower(split_part(split_part(src,'/',3),':',1)),event_day,'funding-intake-v1','analyst') returning id into cid;
    insert into public.claim_support(workspace_id,claim_id,snapshot_id,quote,start_offset,end_offset) values(p_workspace_id,cid,sid,citation,0,char_length(citation));
  end loop;
  insert into public.funding_submissions values(p_workspace_id,p_user_id,sk,event,p_input);
  insert into public.audit_events(workspace_id,actor_user_id,action,subject_type,subject_id)
    values(p_workspace_id,p_user_id,'funding_report_recorded','funding_event',event);
  return jsonb_build_object('event_id',event);
end $$;
revoke all on function public.record_funding_report(uuid,uuid,jsonb),public._reported_money(text,text,text) from public,anon,authenticated;
grant execute on function public.record_funding_report(uuid,uuid,jsonb),public._reported_money(text,text,text) to service_role;

-- Derive the timeline from current claim status. Preserve the underlying sources, including disputes,
-- separate scopes and alternative currencies. Never sum reports or derive current stage from a round.
create view public.company_funding_timeline with (security_invoker=true) as
select e.id,e.company_id,e.workspace_id,e.created_at,r.event_on,r.report_dates,r.instruments,r.labels,r.amounts,r.parties,r.scopes,
  case when r.disputed then 'disputed'
       when r.active=0 then 'unresolved'
       when cardinality(r.scopes)>1 then 'multiple_scopes'
       when r.conflicting_amounts or cardinality(r.instruments)>1 or cardinality(r.report_dates)>1 then 'conflicting'
       when r.reviewed then 'analyst_reviewed' else 'reported' end verification
from public.funding_events e left join lateral (
  select
    case when count(distinct event_date) filter(where active and date_evidence)=1 then min(event_date) filter(where active and date_evidence) end event_on,
    array_agg(distinct event_date) filter(where active and date_evidence and event_date is not null) report_dates,
    array_agg(distinct value->>'text') filter(where active and field_path='funding.instrument') instruments,
    array_agg(distinct value->>'text') filter(where active and field_path='funding.round_label') labels,
    jsonb_agg(distinct value) filter(where active and value->>'kind'='money' and field_path='funding.amount') amounts,
    array_agg(distinct value->>'text') filter(where active and field_path='funding.reported_party') parties,
    array_agg(distinct value->>'text') filter(where active and field_path='funding.amount_scope') scopes,
    bool_or(status='disputed') disputed,count(*) filter(where active) active,
    bool_and(status='analyst_confirmed') filter(where active) reviewed,
    count(distinct (value->>'currency',value->>'amount',value->>'instrument')) filter(where active and field_path='funding.amount')>1 conflicting_amounts
  from (select c.*,c.status not in ('disputed','rejected') active,
        (c.field_path='funding.event_date' or c.extractor_version<>'funding-intake-v1') date_evidence from public.claims c
        where c.subject_type='funding_event' and c.subject_id=e.id and c.workspace_id=e.workspace_id) facts
) r on true;
grant select on public.company_funding_timeline to authenticated;
revoke all on public.company_funding_timeline from public,anon;
