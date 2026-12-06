-- Exercises the deployed domain-join RPC without sending emails or retaining test accounts.
begin;
do $test$
declare
  ws uuid;
  verified uuid:=gen_random_uuid();
  unverified uuid:=gen_random_uuid();
  outside uuid:=gen_random_uuid();
  disabled_user uuid:=gen_random_uuid();
begin
  select workspace_id into strict ws from public.workspace_signup_domains where domain='247vc.in' and enabled;
  insert into auth.users(id,email,email_confirmed_at,raw_user_meta_data)
  values
    (verified,verified::text||'@247vc.in',now(),'{"role":"admin"}'),
    (unverified,unverified::text||'@247vc.in',null,'{}'),
    (outside,outside::text||'@247vc.in.attacker.test',now(),'{"role":"admin","email":"someone@247vc.in"}'),
    (disabled_user,disabled_user::text||'@247vc.in',now(),'{}');

  begin
    perform public.team_access_control(unverified,null,'accept','{}');
    raise exception 'TEST:Unverified user was allowed to join';
  exception when others then
    if sqlerrm not like 'SCOUT:Verify your email%' then raise; end if;
  end;
  if exists(select from public.workspace_members where user_id=unverified) then raise exception 'TEST:Unverified membership'; end if;

  perform public.team_access_control(outside,null,'accept','{}');
  if exists(select from public.workspace_members where user_id=outside) then raise exception 'TEST:Suffix domain or user metadata bypass'; end if;

  perform public.team_access_control(verified,null,'accept','{}');
  if not exists(select from public.workspace_members where workspace_id=ws and user_id=verified and role='analyst' and status='active') then
    raise exception 'TEST:Verified colleague did not join as an analyst';
  end if;
  perform public.team_access_control(verified,null,'accept','{}');
  if (select count(*) from public.workspace_members where workspace_id=ws and user_id=verified)<>1 then raise exception 'TEST:Duplicate membership'; end if;

  update public.workspace_members set role='admin' where workspace_id=ws and user_id=verified;
  perform public.team_access_control(verified,null,'accept','{}');
  if not exists(select from public.workspace_members where workspace_id=ws and user_id=verified and role='admin') then raise exception 'TEST:Existing role changed'; end if;

  update public.workspace_members set status='revoked',revoked_at=now() where workspace_id=ws and user_id=verified;
  perform public.team_access_control(verified,null,'accept','{}');
  if exists(select from public.workspace_members where workspace_id=ws and user_id=verified and status='active') then raise exception 'TEST:Revoked member reactivated'; end if;

  update public.workspace_signup_domains set enabled=false where workspace_id=ws and domain='247vc.in';
  perform public.team_access_control(disabled_user,null,'accept','{}');
  if exists(select from public.workspace_members where user_id=disabled_user) then raise exception 'TEST:Disabled signup policy ignored'; end if;

  if has_function_privilege('anon','public.join_verified_team(uuid)','execute')
    or has_function_privilege('authenticated','public.join_verified_team(uuid)','execute')
    or has_table_privilege('authenticated','public.workspace_signup_domains','select') then
    raise exception 'TEST:Private signup policy exposed';
  end if;
end $test$;
rollback;
select 'passed: verified-domain join, unverified rejection, suffix rejection, metadata rejection, idempotency, roles, revocation, disabled policy, private permissions; all test data rolled back' as result;
