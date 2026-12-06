-- A coordinator releases its lease in the same transaction that enqueues bounded company screens.
create unique index child_per_candidate on public.research_jobs(request_id, company_id, depth)
  where parent_job_id is not null;
create index discovery_company_claims on public.claims(job_id, subject_id)
  where subject_type = 'company' and field_path = 'name';

create function public._enqueue_company_screens() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  candidate uuid;
  cycle_id uuid;
  requested_max integer;
  child_count integer := 0;
begin
  select target_results into requested_max from public.research_requests where id = new.request_id;
  for candidate in
    select c.subject_id from public.claims c
    join public.companies co on co.id = c.subject_id and co.workspace_id = c.workspace_id
    where c.job_id = new.id and c.workspace_id = new.workspace_id and c.subject_type = 'company'
      and c.field_path = 'name' and c.status in ('excerpt_grounded','analyst_confirmed')
      and exists (select 1 from public.claim_support s where s.claim_id = c.id and s.workspace_id = c.workspace_id)
    group by c.subject_id order by min(c.created_at), c.subject_id
    limit requested_max
  loop
    perform 1 from public.companies where id = candidate for update;
    select id into cycle_id from public.research_cycles where workspace_id = new.workspace_id
      and company_id = candidate order by created_at desc, id limit 1;
    if cycle_id is null then
      insert into public.research_cycles (workspace_id, company_id, depth, opened_by, reason)
        values (new.workspace_id, candidate, new.depth, new.owner_id, 'discovery screen')
        returning id into cycle_id;
    elsif new.depth = 'researched_profile' then
      update public.research_cycles set depth = new.depth where id = cycle_id;
    end if;
    insert into public.research_jobs (workspace_id, request_id, parent_job_id, kind, visibility,
        owner_id, depth, company_id, research_cycle_id, limits)
      values (new.workspace_id, new.request_id, new.id, 'company_research', new.visibility,
        new.owner_id, new.depth, candidate, cycle_id, public._limits_for('company_research', new.depth));
    child_count := child_count + 1;
  end loop;
  insert into public.job_events(workspace_id,job_id,event,detail)
    values(new.workspace_id,new.id,'company_screens_queued',jsonb_build_object('count',child_count));
  return new;
end $$;
revoke all on function public._enqueue_company_screens() from public,anon,authenticated;
create trigger enqueue_company_screens after update of state on public.research_jobs
  for each row when (new.kind = 'discovery' and not new.cancel_requested and old.state in ('leased','running')
    and new.state in ('partial','completed')) execute function public._enqueue_company_screens();

-- A parent may have released its lease while its children are still queued or running.
alter function public.cancel_research(uuid,uuid) rename to _cancel_research;
revoke execute on function public._cancel_research(uuid,uuid) from service_role;
create function public.cancel_research(p_user_id uuid,p_job_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare result jsonb; child uuid;
begin
  result := public._cancel_research(p_user_id,p_job_id);
  if result->>'state' in ('completed','partial') then
    for child in select id from public.research_jobs where parent_job_id = p_job_id
      and state not in ('completed','partial','failed','cancelled') order by id
    loop
      perform public._cancel_research(p_user_id, child);
    end loop;
  end if;
  return result;
end $$;
revoke all on function public.cancel_research(uuid,uuid) from public,anon,authenticated;
grant execute on function public.cancel_research(uuid,uuid) to service_role;

create or replace function public._job_payload(j public.research_jobs) returns jsonb
language sql stable security invoker set search_path = '' as $$
  select public._base_job_payload(j) || jsonb_build_object('target_results', r.target_results)
    || case when j.company_context is null then '{}' else jsonb_build_object('company_context', j.company_context) end
    from public.research_requests r where r.id=j.request_id and r.workspace_id=j.workspace_id;
$$;
