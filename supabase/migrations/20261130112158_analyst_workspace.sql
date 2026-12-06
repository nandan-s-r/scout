-- Analyst writes enter through authenticated Edge handlers. Reads always use member RLS.
create table public.analyst_tasks (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces,
  company_id uuid not null,
  owner_id uuid not null references auth.users,
  body text not null,
  done boolean not null default false,
  created_at timestamptz not null default now(),
  foreign key (company_id,workspace_id) references public.companies(id,workspace_id)
);
create table public.qualification_reviews (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces,
  assessment_id uuid not null references public.qualification_assessments,
  dimension text not null,
  state text not null check (state in ('pass','fail','unknown','review')),
  reason text not null,
  author_id uuid not null references auth.users,
  created_at timestamptz not null default now()
);
create table public.sender_profiles (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces,
  owner_id uuid not null references auth.users,
  sender_name text not null, title text not null, signature text not null,
  visibility text not null default 'private' check (visibility in ('private','team')),
  unique (workspace_id,owner_id), unique (id,workspace_id)
);
-- The evidence link makes confirmation idempotent while preserving separate same-name people.
alter table public.company_person_roles add column founder_claim_id uuid unique,
  add foreign key (founder_claim_id,workspace_id) references public.claims(id,workspace_id);

create table public.drafts (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces,
  owner_id uuid not null references auth.users,
  recipient_person_id uuid not null, sender_profile_id uuid,
  goal text not null, format text not null check (format in ('email','linkedin_message','short_note')),
  inputs jsonb not null, job_id uuid not null unique,
  state text not null default 'requested' check (state in ('requested','needs_context','review_required','reviewed','edited','archived')),
  current_revision int not null default 0,
  created_at timestamptz not null default now(),
  unique (id,workspace_id),
  foreign key (job_id,workspace_id) references public.research_jobs(id,workspace_id),
  foreign key (sender_profile_id,workspace_id) references public.sender_profiles(id,workspace_id),
  foreign key (recipient_person_id,workspace_id) references public.people(id,workspace_id)
);
create table public.draft_revisions (
  draft_id uuid not null, workspace_id uuid not null,
  revision int not null, body text not null, evidence_claim_ids uuid[] not null,
  author_id uuid references auth.users, generator_version text,
  created_at timestamptz not null default now(),
  foreign key (draft_id,workspace_id) references public.drafts(id,workspace_id),
  primary key (draft_id,revision)
);
do $$
declare t text;
begin
  foreach t in array array['analyst_tasks','qualification_reviews','sender_profiles','drafts','draft_revisions'] loop
    execute format('alter table public.%I enable row level security',t);
    execute format('alter table public.%I force row level security',t);
    execute format('revoke all on public.%I from public, anon, authenticated',t);
    execute format('grant select on public.%I to authenticated',t);
    execute format('grant all on public.%I to service_role',t);
  end loop;
end $$;
create policy owner_read on public.analyst_tasks for select to authenticated
  using (public.is_member(workspace_id) and owner_id = (select auth.uid()));
create policy member_read on public.qualification_reviews for select to authenticated using (public.is_member(workspace_id));
create policy sender_read on public.sender_profiles for select to authenticated
  using (public.is_member(workspace_id) and (owner_id = (select auth.uid()) or visibility = 'team'));
create policy owner_read on public.drafts for select to authenticated
  using (public.is_member(workspace_id) and owner_id = (select auth.uid()));
create policy parent_read on public.draft_revisions for select to authenticated
  using (exists (select 1 from public.drafts d where d.id = draft_id));

-- Retain the exact accepted request to detect conflicting retries, including concurrent submissions.
alter table public.research_requests add column submitted_input jsonb;
alter function public.submit_research(uuid,uuid,jsonb) rename to _insert_research;
create function public.submit_research(p_user_id uuid,p_workspace_id uuid,p_request jsonb)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare previous public.research_requests; response jsonb;
begin
  if coalesce(public._member_role(p_user_id,p_workspace_id),'') not in ('analyst','admin') then
    perform public._err('forbidden');
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text || p_user_id::text || (p_request->>'idempotency_key'),0));
  select * into previous from public.research_requests where workspace_id=p_workspace_id
    and author_id=p_user_id and idempotency_key=(p_request->>'idempotency_key')::uuid;
  if found and (previous.request_type is distinct from p_request->>'request_type' or
       (previous.submitted_input is not null and previous.submitted_input <> p_request)) then
    perform public._err('idempotency_conflict','Request key already used for different input');
  end if;
  if p_request->>'request_type'='company_research' then
    perform 1 from public.companies where workspace_id=p_workspace_id and id=(p_request->>'company_id')::uuid for update;
  end if;
  response := public._insert_research(p_user_id,p_workspace_id,p_request);
  if not (response->>'replayed')::boolean then
    update public.research_requests set submitted_input=p_request where id=(response->>'request_id')::uuid;
  end if;
  return response;
end $$;

create function public.request_draft(p_user_id uuid,p_workspace_id uuid,p_request jsonb)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare previous public.research_requests; d public.drafts; req_id uuid; jid uuid;
  recipient uuid := (p_request->>'recipient_person_id')::uuid; sender uuid := (p_request->>'sender_profile_id')::uuid;
  ids uuid[] := array(select jsonb_array_elements_text(p_request->'evidence_claim_ids')::uuid);
  mv uuid;
begin
  if coalesce(public._member_role(p_user_id,p_workspace_id),'') not in ('admin','analyst') then perform public._err('forbidden'); end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text || p_user_id::text || (p_request->>'idempotency_key'),0));
  select * into previous from public.research_requests where workspace_id=p_workspace_id
    and author_id=p_user_id and idempotency_key=(p_request->>'idempotency_key')::uuid;
  if found then
    if previous.request_type <> 'draft' or previous.submitted_input is distinct from p_request then
      perform public._err('idempotency_conflict','Request key already used for different input');
    end if;
    select x.* into strict d from public.drafts x join public.research_jobs j on j.id=x.job_id where j.request_id=previous.id;
    return jsonb_build_object('draft_id',d.id,'job_id',d.job_id,'state',d.state,'replayed',true);
  end if;
  if not exists(select from public.people where id=recipient and workspace_id=p_workspace_id) then perform public._err('not_found','Recipient not found'); end if;
  if sender is not null and not exists(select from public.sender_profiles where id=sender and workspace_id=p_workspace_id and (owner_id=p_user_id or visibility='team')) then
    perform public._err('not_found','Sender profile not available');
  end if;
  if cardinality(ids) not between 1 and 20 or (select count(*) from public.claims c where c.workspace_id=p_workspace_id and c.id=any(ids)
     and c.status in ('excerpt_grounded','analyst_confirmed') and exists(select from public.claim_support s where s.claim_id=c.id)) <> cardinality(ids) then
    perform public._err('invalid_contract','Select distinct supported evidence from this workspace');
  end if;
  select id into mv from public.mandate_versions where workspace_id=p_workspace_id and is_current;
  if mv is null then perform public._err('unavailable','No current mandate'); end if;
  insert into public.research_requests(workspace_id,author_id,request_type,depth,query,mandate_version_id,idempotency_key,submitted_input)
    values (p_workspace_id,p_user_id,'draft','quick_screen','Prepare private outreach draft',mv,(p_request->>'idempotency_key')::uuid,p_request) returning id into req_id;
  insert into public.research_jobs(workspace_id,request_id,kind,visibility,owner_id,depth,limits)
    values (p_workspace_id,req_id,'draft','private',p_user_id,'quick_screen','{}') returning id into jid;
  insert into public.drafts(workspace_id,owner_id,recipient_person_id,sender_profile_id,goal,format,inputs,job_id)
    values (p_workspace_id,p_user_id,recipient,sender,p_request->>'goal',p_request->>'format',p_request,jid) returning * into d;
  insert into public.audit_events(workspace_id,actor_user_id,action,subject_type,subject_id) values (p_workspace_id,p_user_id,'draft_requested','draft',d.id);
  return jsonb_build_object('draft_id',d.id,'job_id',jid,'state',d.state,'replayed',false);
end $$;

-- One bounded local rendering per worker poll. The private content stays in the member's workspace.
alter function public.worker_claim(uuid) rename to _claim_research;
create function public.worker_claim(p_worker_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare ws uuid := public._worker_ws(p_worker_id); d public.drafts; recipient text; sig text;
  evidence text; rendered text; ids uuid[]; next_state text; quote_row record;
  used_ids uuid[] := '{}'; excerpt_words text[]; remaining int; clipped text; greeting text; signoff text;
  context_line text; intro text; ready boolean;
begin
  select x.* into d from public.drafts x join public.research_jobs j on x.job_id=j.id
    where x.workspace_id=ws and j.state='queued' and not j.cancel_requested and x.state='requested'
    order by j.created_at,j.id limit 1 for update of j,x skip locked;
  if found then
    ids := array(select jsonb_array_elements_text(d.inputs->'evidence_claim_ids')::uuid);
    select display_name into recipient from public.people where id=d.recipient_person_id and workspace_id=ws;
    select signature into sig from public.sender_profiles where id=d.sender_profile_id and workspace_id=ws and (owner_id=d.owner_id or visibility='team');
    -- Only include text backed by selected claims. Keep revisions short enough to use in the chosen channel.
    greeting := case when d.format='short_note' then recipient || ','
      when lower(d.inputs->>'tone') in ('formal','professional') then 'Dear ' || recipient || ','
      else 'Hi ' || recipient || ',' end;
    context_line := nullif(trim(d.inputs->>'relationship_context'),'');
    signoff := case when d.format='email' then 'Best,' || E'\n' else '' end || coalesce(sig,'[Your signature]');
    intro := case when d.format='email' then 'I came across this in my research:' else 'From my research:' end;
    remaining := coalesce((d.inputs->>'max_words')::int, case d.format when 'short_note' then 70 when 'linkedin_message' then 100 else 180 end)
      - cardinality(regexp_split_to_array(trim(concat_ws(' ',greeting,context_line,intro,d.goal,signoff)), E'\\s+'));
    for quote_row in select c.id, e.quote from unnest(ids) with ordinality i(id,ord)
      join public.claims c on c.id=i.id and c.workspace_id=ws and c.status in ('excerpt_grounded','analyst_confirmed')
      cross join lateral (select quote from public.claim_support where claim_id=c.id order by id limit 1) e
      order by i.ord loop
      exit when remaining < 1;
      excerpt_words := regexp_split_to_array(trim(quote_row.quote), E'\\s+');
      clipped := array_to_string(excerpt_words[1:least(remaining,36)],' ');
      if cardinality(excerpt_words) > least(remaining,36) then clipped := clipped || '…'; end if;
      evidence := concat_ws(E'\n', evidence, '“' || clipped || '”');
      remaining := remaining - least(cardinality(excerpt_words),36);
      used_ids := array_append(used_ids,quote_row.id);
    end loop;
    ready := evidence is not null and sig is not null;
    if coalesce(public._member_role(d.owner_id,ws),'') not in ('analyst','admin') or
       (select count(*) from public.claims where id=any(ids) and status in ('excerpt_grounded','analyst_confirmed')) <> cardinality(ids) then
      update public.drafts set state='needs_context' where id=d.id;
      update public.research_jobs set state='partial',finished_at=now(),updated_at=now(),missing_work=array['Request or evidence requires review'] where id=d.job_id;
    else
      rendered := concat_ws(E'\n\n',greeting,context_line,
        case when evidence is not null then intro || E'\n' || evidence end,d.goal,signoff);
      next_state := case when ready then 'review_required' else 'needs_context' end;
      insert into public.draft_revisions(draft_id,workspace_id,revision,body,evidence_claim_ids,generator_version)
        values(d.id,ws,1,rendered,used_ids,'cited-template-v1');
      update public.drafts set state=next_state,current_revision=1 where id=d.id;
      update public.research_jobs set state='completed',finished_at=now(),updated_at=now(),outcome_summary='Private draft prepared for review' where id=d.job_id;
    end if;
    insert into public.job_events(workspace_id,job_id,event) values(ws,d.job_id,'draft_processed');
  end if;
  return public._claim_research(p_worker_id);
end $$;

create function public.analyst_mutate(p_user_id uuid,p_workspace_id uuid,p_input jsonb)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare op text := p_input->>'op'; co uuid := (p_input->>'company_id')::uuid;
  subject uuid; subject_type text; founder public.claims; person uuid; assessment public.qualification_assessments; d public.drafts;
  evidence uuid[]; next_state text; sender uuid;
begin
  if coalesce(public._member_role(p_user_id,p_workspace_id),'') not in ('admin','analyst') then perform public._err('forbidden'); end if;
  if co is not null and not exists (select from public.companies where id=co and workspace_id=p_workspace_id) then perform public._err('not_found'); end if;
  case op
    when 'add_note' then
      insert into public.analyst_notes(workspace_id,author_id,subject_type,subject_id,body,visibility)
        values (p_workspace_id,p_user_id,'company',co,p_input->>'body',p_input->>'visibility') returning id into subject;
      subject_type := 'note';
    when 'create_shortlist' then
      insert into public.shortlists(workspace_id,owner_id,name,visibility)
        values (p_workspace_id,p_user_id,p_input->>'name',p_input->>'visibility') returning id into subject;
      subject_type := 'shortlist';
    when 'set_shortlist_member' then
      subject_type := 'shortlist';
      select id into subject from public.shortlists where id=(p_input->>'shortlist_id')::uuid and workspace_id=p_workspace_id and owner_id=p_user_id;
      if subject is null then perform public._err('not_found'); end if;
      if (p_input->>'included')::boolean then
        insert into public.shortlist_members(workspace_id,shortlist_id,company_id,added_by) values (p_workspace_id,subject,co,p_user_id)
          on conflict (shortlist_id,company_id) do nothing;
      else
        delete from public.shortlist_members where shortlist_id=subject and company_id=co;
      end if;
    when 'add_task' then
      insert into public.analyst_tasks(workspace_id,owner_id,company_id,body) values(p_workspace_id,p_user_id,co,p_input->>'body') returning id into subject;
      subject_type := 'task';
    when 'set_task_done' then
      update public.analyst_tasks set done=(p_input->>'done')::boolean where id=(p_input->>'task_id')::uuid
        and workspace_id=p_workspace_id and owner_id=p_user_id returning id into subject;
      subject_type := 'task';
    when 'review_claim' then
      if p_input->>'status' not in ('analyst_confirmed','rejected','disputed') then perform public._err('invalid_contract'); end if;
      update public.claims set status=p_input->>'status',reviewed_at=now(),reviewed_by=p_user_id,review_reason=p_input->>'reason'
        where id=(p_input->>'claim_id')::uuid and workspace_id=p_workspace_id returning id into subject;
      subject_type := 'claim';
    when 'confirm_founder' then
      select * into founder from public.claims where id=(p_input->>'claim_id')::uuid and workspace_id=p_workspace_id for update;
      if not found then perform public._err('not_found'); end if;
      if founder.subject_type <> 'company' or founder.field_path <> 'team.reported_founder' or founder.source_role <> 'first_party'
        or founder.value->>'kind' is distinct from 'text' or nullif(trim(founder.value->>'text'),'') is null
        or founder.status not in ('excerpt_grounded','analyst_confirmed') or not exists(select from public.claim_support where claim_id=founder.id) then
        perform public._err('invalid_contract','Choose a supported first-party founder claim');
      end if;
      select id,person_id into subject,person from public.company_person_roles where founder_claim_id=founder.id;
      if subject is not null and p_input ? 'person_id' and person<>(p_input->>'person_id')::uuid then
        perform public._err('idempotency_conflict','A different person is linked to this evidence');
      elsif subject is null then
        if p_input ? 'person_id' then
          select id into person from public.people where id=(p_input->>'person_id')::uuid and workspace_id=p_workspace_id;
          if person is null then perform public._err('not_found'); end if;
        else
          insert into public.people(workspace_id,display_name) values(p_workspace_id,trim(founder.value->>'text')) returning id into person;
        end if;
        insert into public.company_person_roles(workspace_id,company_id,person_id,title,founder_claim_id)
          values(p_workspace_id,founder.subject_id,person,'Founder',founder.id) returning id into subject;
      end if;
      subject_type := 'company_person_role';
    when 'review_qualification' then
      select * into assessment from public.qualification_assessments where id=(p_input->>'assessment_id')::uuid and workspace_id=p_workspace_id;
      if not found then perform public._err('not_found'); end if;
      if not (assessment.dimensions ? (p_input->>'dimension')) then perform public._err('invalid_contract','Unknown dimension'); end if;
      insert into public.qualification_reviews(workspace_id,assessment_id,dimension,state,reason,author_id)
        values(p_workspace_id,assessment.id,p_input->>'dimension',p_input->>'state',p_input->>'reason',p_user_id) returning id into subject;
      subject_type := 'qualification_review';
    when 'save_sender' then
      insert into public.sender_profiles(workspace_id,owner_id,sender_name,title,signature)
        values (p_workspace_id,p_user_id,p_input->>'sender_name',p_input->>'title',p_input->>'signature')
        on conflict(workspace_id,owner_id) do update set sender_name=excluded.sender_name,title=excluded.title,signature=excluded.signature returning id into subject;
      subject_type := 'sender_profile';
    else
      if op not in ('revise_draft','review_draft','archive_draft') then perform public._err('invalid_contract','Unknown action'); end if;
      select * into d from public.drafts where id=(p_input->>'draft_id')::uuid and workspace_id=p_workspace_id and owner_id=p_user_id for update;
      if not found then perform public._err('not_found'); end if;
      if d.current_revision <> (p_input->>'expected_revision')::int or d.current_revision=0 or d.state='archived' then
        perform public._err('idempotency_conflict','Draft changed or is not editable; refresh the draft');
      end if;
      sender := coalesce((p_input->>'sender_profile_id')::uuid,d.sender_profile_id);
      if sender is not null and not exists(select from public.sender_profiles where id=sender and workspace_id=p_workspace_id and (owner_id=p_user_id or visibility='team')) then
        perform public._err('not_found','Sender unavailable');
      end if;
      if op='revise_draft' then
        select evidence_claim_ids into evidence from public.draft_revisions where draft_id=d.id and revision=d.current_revision;
        insert into public.draft_revisions(draft_id,workspace_id,revision,body,evidence_claim_ids,author_id)
          values(d.id,p_workspace_id,d.current_revision+1,p_input->>'body',evidence,p_user_id);
        next_state := case when sender is null then 'needs_context' else 'edited' end;
        update public.drafts set current_revision=current_revision+1,sender_profile_id=sender,state=next_state where id=d.id;
      elsif op='review_draft' then
        if sender is null then perform public._err('invalid_contract','Provide sender details before review'); end if;
        if not exists(select from public.draft_revisions where draft_id=d.id and revision=d.current_revision and cardinality(evidence_claim_ids)>0) then
          perform public._err('invalid_contract','Request a new draft with room for supporting evidence');
        end if;
        if exists(select from public.draft_revisions r cross join unnest(r.evidence_claim_ids) e(claim_id)
          left join public.claims c on c.id=e.claim_id where r.draft_id=d.id and r.revision=d.current_revision
          and coalesce(c.status,'') not in ('excerpt_grounded','analyst_confirmed')) then
          perform public._err('invalid_contract','Selected evidence requires review');
        end if;
        update public.drafts set state='reviewed' where id=d.id;
      else
        update public.drafts set state='archived' where id=d.id;
      end if;
      subject := d.id; subject_type := 'draft';
  end case;
  if subject is null then perform public._err('not_found'); end if;
  insert into public.audit_events(workspace_id,actor_user_id,action,subject_type,subject_id,detail)
    values(p_workspace_id,p_user_id,op,subject_type,subject,
      case when op='review_claim' then jsonb_build_object('status',p_input->>'status','reason',p_input->>'reason')
           when op in ('revise_draft','review_draft','archive_draft') then jsonb_build_object('previous_revision',d.current_revision)
           else '{}'::jsonb end);
  return jsonb_build_object('id',subject) || case when op='confirm_founder' then jsonb_build_object('person_id',person) else '{}'::jsonb end;
end $$;

create function public.scoped_cancel(p_user_id uuid,p_workspace_id uuid,p_job_id uuid)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare result jsonb;
begin
  if coalesce(public._member_role(p_user_id,p_workspace_id),'') not in ('admin','analyst') then perform public._err('forbidden'); end if;
  if not exists(select from public.research_jobs where id=p_job_id and workspace_id=p_workspace_id
      and (visibility='workspace' or owner_id=p_user_id)) then perform public._err('not_found'); end if;
  result := public.cancel_research(p_user_id,p_job_id);
  if result->>'state'='cancelled' then update public.drafts set state='archived' where job_id=p_job_id and state='requested'; end if;
  return result;
end $$;

create function public.manage_membership(p_user_id uuid,p_workspace_id uuid,p_input jsonb,p_token_hash text default null)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare op text:=p_input->>'op'; target uuid; members jsonb;
begin
  perform 1 from public.workspaces where id=p_workspace_id for update;
  if public._member_role(p_user_id,p_workspace_id) is distinct from 'admin' then perform public._err('forbidden'); end if;
  case op
    when 'list_members' then
      select coalesce(jsonb_agg(jsonb_build_object('user_id',user_id,'role',role,'status',status) order by created_at,user_id),'[]') into members
        from public.workspace_members where workspace_id=p_workspace_id;
      return jsonb_build_object('members',members);
    when 'set_member' then
      target := (p_input->>'member_id')::uuid;
      if target=p_user_id and (p_input->>'role'<>'admin' or p_input->>'status'<>'active') then perform public._err('invalid_contract','Cannot remove your own admin access'); end if;
      begin
        return public.admin_set_member(p_user_id,p_workspace_id,target,p_input->>'role',p_input->>'status');
      exception when foreign_key_violation then
        perform public._err('not_found','Invite the user in Supabase Auth first');
      end;
    when 'register_worker' then
      return public.admin_register_worker(p_user_id,p_workspace_id,p_input->>'name',p_token_hash);
    when 'rotate_worker' then
      target := (p_input->>'worker_id')::uuid;
      if not exists(select from public.worker_nodes where id=target and workspace_id=p_workspace_id) then perform public._err('not_found'); end if;
      return public.admin_rotate_worker_token(p_user_id,target,p_token_hash);
    else perform public._err('invalid_contract');
  end case;
end $$;

do $$
declare f text;
begin
  foreach f in array array['submit_research(uuid,uuid,jsonb)','request_draft(uuid,uuid,jsonb)','worker_claim(uuid)',
    'analyst_mutate(uuid,uuid,jsonb)','scoped_cancel(uuid,uuid,uuid)','manage_membership(uuid,uuid,jsonb,text)'] loop
    execute format('revoke all on function public.%s from public,anon,authenticated',f);
    execute format('grant execute on function public.%s to service_role',f);
  end loop;
end $$;
