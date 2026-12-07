-- Direct browser entry still uses membership RLS and per-session key ownership.
-- Only the server function may enroll a verified session as a fixed-workspace analyst.
grant select on public.workspaces, public.workspace_members to service_role;
grant insert on public.workspace_members to service_role;
