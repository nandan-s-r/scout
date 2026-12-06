-- Keep previous authored text and citations available when an analyst disputes the evidence.
create index draft_citation_ids on public.draft_revisions using gin(evidence_claim_ids);
create function public._refresh_draft_review() returns trigger
language plpgsql security invoker set search_path = '' as $$
declare affected uuid;
begin
  for affected in
    select d.id from public.drafts d
      join public.draft_revisions r on r.draft_id=d.id and r.revision=d.current_revision
      where d.workspace_id=new.workspace_id and r.evidence_claim_ids @> array[new.id]
      order by d.id for update of d
  loop
    update public.drafts set state='review_required' where id=affected and state='reviewed';
  end loop;
  return new;
end $$;
revoke all on function public._refresh_draft_review() from public,anon,authenticated;
create trigger recheck_cited_drafts after update of status on public.claims
  for each row when (old.status is distinct from new.status and new.status in ('disputed','rejected'))
  execute function public._refresh_draft_review();
