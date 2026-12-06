-- Authorize the download at click time. Keep draft text and citation contents out of the audit log.
create or replace function public.research_export(p_user_id uuid,p_workspace_id uuid,p_input jsonb)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare
  mode text := p_input->>'kind';
  target uuid;
  ids uuid[];
  result jsonb;
  company jsonb;
begin
  if public._member_role(p_user_id,p_workspace_id) is null then perform public._err('forbidden'); end if;
  case mode
  when 'draft' then
    target := (p_input->>'draft_id')::uuid;
    select jsonb_build_object('body',r.body,'revision',r.revision,'state',d.state) into result
      from public.drafts d join public.draft_revisions r on r.draft_id=d.id and r.workspace_id=d.workspace_id
      where d.id=target and d.workspace_id=p_workspace_id and d.owner_id=p_user_id
        and r.revision=(p_input->>'revision')::int;
  when 'companies' then
    ids := array(select jsonb_array_elements_text(p_input->'company_ids')::uuid);
    if cardinality(ids) not between 1 and 100 then perform public._err('invalid_contract'); end if;
    select jsonb_agg(jsonb_build_object('name',c.display_name,'domain',c.primary_domain,'company_id',c.id,
      'status',c.bucket,'assessment_date',c.research_as_of,'updated_at',c.updated_at) order by picked.ord) into result
      from unnest(ids) with ordinality picked(id,ord) join public.company_screening_results c on c.id=picked.id
      where c.workspace_id=p_workspace_id;
    if jsonb_array_length(coalesce(result,'[]'))<>cardinality(ids) then perform public._err('not_found'); end if;
  when 'profile' then
    target := (p_input->>'company_id')::uuid;
    select jsonb_build_object('id',id,'name',display_name,'domain',primary_domain) into company
      from public.companies where id=target and workspace_id=p_workspace_id;
    if company is null then perform public._err('not_found'); end if;
    with selected as (
      select c.* from public.company_evidence_links l join public.claims c on c.id=l.claim_id
        and c.workspace_id=l.workspace_id where l.company_id=target and l.workspace_id=p_workspace_id
      order by c.created_at desc,c.id limit 201
    ), facts as (
      select c.id,c.created_at,jsonb_build_object('claim_id',c.id,'field',c.field_path,'status',c.status,
        'source_role',c.source_role,'subject_type',c.subject_type,'subject_id',c.subject_id,
        'event_date',case when s.can_export_text then c.event_date end,
        'valid_from',case when s.can_export_text then c.valid_from end,
        'value',case when s.can_export_text then c.value end,
        'grounding_checked_by',c.grounding_checked_by,'citations',coalesce(s.citations,'[]')) fact
      from (select * from selected order by created_at desc,id limit 200) c left join lateral (
        select bool_and(coalesce(src.config->>'permitted_retention','') in ('body_allowed','listing_fields_only')) as can_export_text,
          jsonb_agg(jsonb_build_object('source_id',sn.source_id,'url',sn.canonical_url,
            'published_at',sn.published_at,'retrieved_at',sn.retrieved_at,'content_hash',sn.content_hash,
            'retention',coalesce(src.config->>'permitted_retention','link_only'),
            'terms',coalesce(src.terms_notes,'Consult the original source for reuse terms.'),
            'quote',case when src.config->>'permitted_retention' in ('body_allowed','listing_fields_only') then cs.quote end)
            order by cs.id) as citations
        from public.claim_support cs join public.source_snapshots sn on sn.id=cs.snapshot_id and sn.workspace_id=cs.workspace_id
          left join public.sources src on src.id=sn.source_id and src.workspace_id=sn.workspace_id
        where cs.claim_id=c.id and cs.workspace_id=p_workspace_id
      ) s on true
    )
    select jsonb_build_object('exported_at',now(),'company',company,'claims',
      coalesce((select jsonb_agg(fact order by created_at desc,id) from facts),'[]'),
      'additional_claims_available',(select count(*)>200 from selected),
      'latest_assessment',(select jsonb_build_object('assessed_at',a.assessed_at,'dimensions',a.dimensions)
        from public.qualification_assessments a where a.workspace_id=p_workspace_id and a.company_id=target
        order by a.assessed_at desc,a.id limit 1)) into result;
  else perform public._err('invalid_contract');
  end case;
  if result is null then perform public._err('not_found'); end if;
  insert into public.audit_events(workspace_id,actor_user_id,action,subject_type,subject_id)
    values(p_workspace_id,p_user_id,'research_export',mode,target);
  return result;
end $$;
revoke all on function public.research_export(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.research_export(uuid,uuid,jsonb) to service_role;
