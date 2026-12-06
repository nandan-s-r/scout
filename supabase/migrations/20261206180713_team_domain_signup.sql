-- Company-domain signup: verified work emails can join without a manual invitation.
create table public.workspace_signup_domains (
  workspace_id uuid not null references public.workspaces(id) on delete cascade,
  domain text not null check(domain=lower(domain) and domain ~ '^[a-z0-9][a-z0-9.-]*\.[a-z]{2,}$'),
  default_role text not null default 'analyst' check(default_role in ('analyst','viewer')),
  enabled boolean not null default false,
  primary key (workspace_id,domain)
);
alter table public.workspace_signup_domains enable row level security;
alter table public.workspace_signup_domains force row level security;
revoke all on public.workspace_signup_domains from public,anon,authenticated,service_role;

insert into public.workspace_signup_domains(workspace_id,domain,default_role,enabled)
  select id,'247vc.in','analyst',true from public.workspaces where name='247VC';

create function public.join_verified_team(p_user_id uuid)
returns integer language plpgsql security definer set search_path='' as $$
declare account auth.users; signup public.workspace_signup_domains; added integer; total integer:=0;
begin
  select * into account from auth.users where id=p_user_id and deleted_at is null and not coalesce(is_anonymous,false);
  if not found or account.email_confirmed_at is null then
    raise exception 'SCOUT:Verify your work email before joining Scout.';
  end if;
  if account.email is null or account.email !~ '^[^[:space:]@]+@[^[:space:]@]+$' then return 0; end if;
  for signup in select * from public.workspace_signup_domains
    where enabled and domain=lower(split_part(account.email,'@',2)) loop
    -- Never overwrite an existing role or reactivate revoked access through self-signup.
    insert into public.workspace_members(workspace_id,user_id,role,status)
      values(signup.workspace_id,p_user_id,signup.default_role,'active')
      on conflict(workspace_id,user_id) do nothing;
    get diagnostics added=row_count;
    total:=total+added;
  end loop;
  return total;
end $$;
revoke all on function public.join_verified_team(uuid) from public,anon,authenticated,service_role;


create or replace function public.team_access_control(p_user_id uuid,p_workspace_id uuid,p_op text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare inv public.team_invitations; account auth.users; count_accepted integer:=0; address text; existing_id uuid; needs_setup boolean;
begin
  select * into account from auth.users where id=p_user_id and not coalesce(is_anonymous,false) and deleted_at is null;
  if not found then raise exception 'SCOUT:Sign in to Scout.'; end if;
  if p_op='accept' then
    if account.email_confirmed_at is null then raise exception 'SCOUT:Verify your email before joining the workspace.'; end if;
    perform public.join_verified_team(p_user_id);
    for inv in select i.* from public.team_invitations i where i.auth_user_id=p_user_id and lower(i.email)=lower(account.email)
      and i.state='pending' and i.expires_at>now() order by i.created_at for update loop
      if not exists(select from public.workspace_members where workspace_id=inv.workspace_id and user_id=inv.invited_by and role='admin' and status='active') then continue; end if;
      insert into public.workspace_members(workspace_id,user_id,role,status) values(inv.workspace_id,p_user_id,inv.role,'active')
        on conflict(workspace_id,user_id) do update set role=excluded.role,status='active',revoked_at=null
          where public.workspace_members.status='revoked';
      update public.team_invitations set state='accepted',accepted_at=now() where id=inv.id;
      count_accepted:=count_accepted+1;
    end loop;
    return jsonb_build_object('accepted',count_accepted);
  end if;
  if p_workspace_id is null or not exists(select from public.workspace_members where workspace_id=p_workspace_id and user_id=p_user_id and status='active' and role='admin') then
    raise exception 'SCOUT:Workspace administrator access is required.'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text,1924));
  if p_op='status' then
    return jsonb_build_object('members',coalesce((select jsonb_agg(jsonb_build_object('user_id',m.user_id,'email',u.email,'role',m.role,'status',m.status))
      from public.workspace_members m join auth.users u on u.id=m.user_id where m.workspace_id=p_workspace_id),'[]'),
      'invitations',coalesce((select jsonb_agg(to_jsonb(x)-'auth_user_id') from
        (select * from public.team_invitations where workspace_id=p_workspace_id order by created_at desc limit 50) x),'[]'));
  end if;
  if p_op='reserve' then
    address:=lower(trim(p_input->>'email'));
    if address is null or length(address)>254 or address !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' or
      p_input->>'role' not in ('analyst','viewer') or p_input->>'role' is null then raise exception 'SCOUT:Enter a valid work email and role.'; end if;
    if (select count(*) from public.team_invitations where workspace_id=p_workspace_id and created_at>=date_trunc('day',now() at time zone 'UTC') at time zone 'UTC')>=20 then
      raise exception 'SCOUT:Daily invitation limit reached. Try again tomorrow.'; end if;
    select id,email_confirmed_at is null into existing_id,needs_setup from auth.users where lower(email)=address and deleted_at is null and not coalesce(is_anonymous,false);
    if existing_id is not null and exists(select from public.workspace_members where workspace_id=p_workspace_id and user_id=existing_id and status='active') then
      raise exception 'SCOUT:This colleague already has workspace access. They can sign in or use password recovery.'; end if;
    update public.team_invitations set state='revoked' where workspace_id=p_workspace_id and email=address and state='pending';
    insert into public.team_invitations(id,workspace_id,email,role,invited_by,auth_user_id)
      values((p_input->>'request_id')::uuid,p_workspace_id,address,p_input->>'role',p_user_id,existing_id) returning * into inv;
    return jsonb_build_object('invitation_id',inv.id,'needs_setup',coalesce(needs_setup,true));
  end if;
  select * into inv from public.team_invitations where id=(p_input->>'invitation_id')::uuid and workspace_id=p_workspace_id for update;
  if not found then raise exception 'SCOUT:Invitation unavailable.'; end if;
  if p_op='revoke' then
    update public.team_invitations set state='revoked' where id=inv.id and state='pending';
    return '{"revoked":true}'::jsonb;
  end if;
  if p_op='failed' then
    update public.team_invitations set state='failed' where id=inv.id and state='pending';
    return '{"updated":true}'::jsonb;
  end if;
  if p_op='issued' and inv.state='pending' and inv.expires_at>now() then
    if not exists(select from auth.users where id=(p_input->>'auth_user_id')::uuid and lower(email)=inv.email and email_confirmed_at is null and deleted_at is null) then
      raise exception 'SCOUT:Invitation account mismatch.'; end if;
    update public.team_invitations set auth_user_id=(p_input->>'auth_user_id')::uuid where id=inv.id;
    return '{"issued":true}'::jsonb;
  end if;
  raise exception 'SCOUT:Unknown team operation.';
end $$;
revoke all on function public.team_access_control(uuid,uuid,text,jsonb) from public,anon,authenticated;
grant execute on function public.team_access_control(uuid,uuid,text,jsonb) to service_role;
