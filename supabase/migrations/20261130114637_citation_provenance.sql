-- A server-checked claim requires every cited quotation to be present in its stored excerpt.
-- Longer pages may have quotes outside the retained excerpt. Their full-text check belongs to the worker.
create index claim_support_by_claim on public.claim_support(claim_id,workspace_id);
create function public._quotes_in_excerpts(claim uuid, workspace uuid) returns boolean
language sql stable security invoker set search_path = '' as $$
  select coalesce(bool_and(s.fetch_status='ok' and nullif(public._norm_ws(q.quote),'') is not null
    and strpos(public._norm_ws(s.excerpt),public._norm_ws(q.quote))>0),false)
  from public.claim_support q join public.source_snapshots s on s.id=q.snapshot_id and s.workspace_id=q.workspace_id
  where q.claim_id=claim and q.workspace_id=workspace;
$$;
create function public._update_quote_grounding() returns trigger
language plpgsql security invoker set search_path = '' as $$
begin
  update public.claims set grounding_checked_by=
    case when public._quotes_in_excerpts(new.claim_id,new.workspace_id) then 'server' else 'worker' end
    where id=new.claim_id and workspace_id=new.workspace_id and grounding_checked_by<>'analyst';
  return new;
end $$;
revoke all on function public._quotes_in_excerpts(uuid,uuid),public._update_quote_grounding() from public,anon,authenticated;
grant execute on function public._quotes_in_excerpts(uuid,uuid) to service_role;
create trigger update_quote_grounding after insert on public.claim_support
  for each row execute function public._update_quote_grounding();
update public.claims c set grounding_checked_by='worker'
  where c.grounding_checked_by='server' and not public._quotes_in_excerpts(c.id,c.workspace_id);
