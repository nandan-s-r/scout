-- Administrative operations only. Private research, decision and outreach activity
-- stays outside this projection, including its identifiers and free-form detail.
create function public.workspace_audit_summary(p_user_id uuid, p_workspace_id uuid, p_before bigint default null)
returns jsonb language plpgsql stable security invoker set search_path = '' as $$
declare events jsonb;
begin
  if public._member_role(p_user_id,p_workspace_id) is distinct from 'admin' then
    perform public._err('forbidden');
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('cursor',e.id::text,'action',e.action,'created_at',e.created_at)
                            order by e.id desc),'[]'::jsonb) into events
    from (select id,action,created_at from public.audit_events
           where workspace_id=p_workspace_id and action in ('member_set','worker_registered','worker_token_rotated')
             and (p_before is null or id < p_before)
           order by id desc limit 21) e;
  return jsonb_build_object('events',events);
end $$;
revoke all on function public.workspace_audit_summary(uuid,uuid,bigint) from public,anon,authenticated;
grant execute on function public.workspace_audit_summary(uuid,uuid,bigint) to service_role;
