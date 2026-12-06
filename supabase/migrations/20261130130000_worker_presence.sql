-- Idle polling backs off to five minutes. Allow another minute before flagging a missed check-in.
create or replace view public.worker_presence with (security_invoker=true) as
select id, workspace_id, name, status, created_at, last_heartbeat_at, last_success_at,
       case when status='disabled' then 'Disabled'
            when last_heartbeat_at is null then 'Never connected'
            when last_heartbeat_at < statement_timestamp() - interval '6 minutes' then 'Heartbeat overdue'
            else 'Recent heartbeat' end as presence
from public.worker_nodes;

revoke all on public.worker_presence from public, anon, authenticated;
grant select on public.worker_presence to authenticated;
