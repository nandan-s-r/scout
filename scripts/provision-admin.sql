-- Run with psql -v workspace_id=UUID -v admin_id=UUID -v workspace_name=NAME.
-- A retry accepts only the original active admin. Existing workspaces with a
-- different admin must use their membership administration endpoint.
\set ON_ERROR_STOP on
begin;
select set_config('scout.workspace_id', :'workspace_id', true),
       set_config('scout.admin_id', :'admin_id', true),
       set_config('scout.workspace_name', :'workspace_name', true) \g /dev/null
do $$
declare
  workspace uuid := current_setting('scout.workspace_id')::uuid;
  actor uuid := current_setting('scout.admin_id')::uuid;
  label text := btrim(current_setting('scout.workspace_name'));
begin
  if length(label) not between 1 and 150 then raise exception 'Enter a workspace name (1–150 characters)'; end if;
  perform pg_advisory_xact_lock(hashtextextended(workspace::text, 0));
  if not exists (select from auth.users where id=actor and email_confirmed_at is not null
      and nullif(email,'') is not null and nullif(encrypted_password,'') is not null
      and not coalesce(is_anonymous,false) and not coalesce(is_sso_user,false)
      and deleted_at is null and (banned_until is null or banned_until<=now())) then
    raise exception 'Choose an active, confirmed email/password account';
  end if;
  if exists (select from public.workspaces where id=workspace) then
    if exists(select from public.workspace_members where workspace_id=workspace and user_id=actor
        and status='active' and role='admin') then return; end if;
    raise exception 'Workspace already exists. Use its current administrator.';
  end if;
  insert into public.workspaces(id,name) values(workspace,label);
  insert into public.workspace_members(workspace_id,user_id,role) values(workspace,actor,'admin');
  insert into public.mandate_versions(workspace_id,is_current,created_by) values(workspace,true,actor);
  insert into public.audit_events(workspace_id,actor_user_id,action,subject_type,subject_id)
    values(workspace,actor,'member_set','user',actor);
end $$;
commit;
