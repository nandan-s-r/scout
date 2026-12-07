-- The final access flow is password sign-in, with no verification email step.
-- Close any browser-only memberships from the superseded open-workspace attempt.
update public.workspace_members m set status='revoked', revoked_at=now()
from auth.users u where m.user_id=u.id and coalesce(u.is_anonymous,false)
  and m.workspace_id='05ba53bc-0788-4375-b8e6-8480727cf20a'::uuid;
revoke insert on public.workspace_members from service_role;
-- manage_membership locks the workspace row before checking an admin operation.
-- SELECT FOR UPDATE requires UPDATE privilege on at least one column.
grant update(id) on public.workspaces to service_role;
