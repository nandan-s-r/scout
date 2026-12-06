-- Freeze the selected company's evidence at first lease so a resumed assessment sees
-- identical inputs, including when an earlier attempt has already committed new claims.
alter table public.research_jobs add column company_context jsonb;

create function public._freeze_company_context() returns trigger
language plpgsql set search_path = '' as $$
begin
  if new.kind <> 'company_research' or new.state <> 'leased' or new.company_context is not null then
    return new;
  end if;
  select jsonb_build_object(
      'display_name', c.display_name, 'primary_domain', c.primary_domain, 'inputs_as_of', now(),
      'evidence_truncated', count(e.id) > 50,
      'evidence', coalesce(jsonb_agg(e.payload order by e.rank) filter (where e.rank <= 50), '[]'::jsonb))
    into new.company_context
    from public.companies c left join lateral (
      select claim.id, row_number() over (order by claim.created_at desc, claim.id) as rank,
        jsonb_build_object('claim_id', claim.id, 'field_path', claim.field_path, 'value', claim.value,
          'subject_type', claim.subject_type, 'subject_id', claim.subject_id, 'valid_from', claim.valid_from,
          'status', claim.status, 'snapshot_id', s.snapshot_id) as payload
      from public.claims claim
      join lateral (select support.snapshot_id from public.claim_support support
        where support.claim_id = claim.id and support.workspace_id = c.workspace_id
        order by support.id limit 1) s on true
      where claim.workspace_id = c.workspace_id and claim.status <> 'rejected' and (
         (claim.subject_type = 'company' and claim.subject_id = c.id) or
         (claim.subject_type = 'legal_entity' and exists (
           select 1 from public.legal_entities le where le.id = claim.subject_id
             and le.workspace_id = c.workspace_id and le.company_id = c.id)))
      order by claim.created_at desc, claim.id limit 51
    ) e on true
    where c.id = new.company_id and c.workspace_id = new.workspace_id
    group by c.id;
  return new;
end $$;
revoke all on function public._freeze_company_context() from public, anon, authenticated;
create trigger freeze_company_research_context before update of state on public.research_jobs
for each row execute function public._freeze_company_context();

alter function public._job_payload(public.research_jobs) rename to _base_job_payload;
create function public._job_payload(j public.research_jobs) returns jsonb
language sql stable security invoker set search_path = '' as $$
  select public._base_job_payload(j) || case when j.company_context is null then '{}'
    else jsonb_build_object('company_context', j.company_context) end;
$$;
revoke all on function public._job_payload(public.research_jobs) from public, anon, authenticated;
