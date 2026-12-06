create table public.workspace_backup_status (
  workspace_id uuid primary key references public.workspaces(id),
  completed_at timestamptz not null,
  archive_sha256 text not null check (archive_sha256 ~ '^[a-f0-9]{64}$')
);
alter table public.workspace_backup_status enable row level security;
alter table public.workspace_backup_status force row level security;
revoke all on public.workspace_backup_status from public,anon,authenticated;
grant select on public.workspace_backup_status to authenticated;
create policy admin_read on public.workspace_backup_status for select to authenticated
using (public.is_member(workspace_id,array['admin']));
