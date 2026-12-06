-- Private R2 assumptions and immutable revisions. The R1 claim and job tables
-- neither consume these results nor provide defaults to the model.
create table public.investment_scenarios (
  workspace_id uuid not null,
  owner_id uuid not null references auth.users(id),
  id uuid not null,
  company_id uuid not null,
  current_version integer not null check(current_version > 0),
  title text not null check(length(title) between 1 and 100),
  updated_at timestamptz not null default statement_timestamp(),
  primary key(workspace_id,owner_id,id),
  foreign key(company_id,workspace_id) references public.companies(id,workspace_id)
);
create index investment_scenarios_company on public.investment_scenarios(workspace_id,owner_id,company_id,updated_at desc);
create table public.investment_scenario_revisions (
  workspace_id uuid not null,
  owner_id uuid not null,
  scenario_id uuid not null,
  version integer not null check(version > 0),
  request_id uuid not null,
  title text not null check(length(title) between 1 and 100),
  assumptions jsonb not null,
  result jsonb not null,
  created_at timestamptz not null default statement_timestamp(),
  primary key(workspace_id,owner_id,scenario_id,version),
  unique(workspace_id,owner_id,request_id),
  foreign key(workspace_id,owner_id,scenario_id) references public.investment_scenarios(workspace_id,owner_id,id)
);
alter table public.investment_scenarios enable row level security;
alter table public.investment_scenarios force row level security;
alter table public.investment_scenario_revisions enable row level security;
alter table public.investment_scenario_revisions force row level security;
revoke all on public.investment_scenarios,public.investment_scenario_revisions from public,anon,authenticated,service_role;
grant select on public.investment_scenarios,public.investment_scenario_revisions to authenticated;
create policy own_scenario on public.investment_scenarios for select to authenticated
  using(owner_id=(select auth.uid()) and public.is_member(workspace_id));
create policy own_revision on public.investment_scenario_revisions for select to authenticated
  using(owner_id=(select auth.uid()) and public.is_member(workspace_id));

-- Represent monetary inputs as integer millionths; a sequence of ratios can
-- then be multiplied exactly, including dilution that is tiny at report scale.
create function scout_internal.scenario_micros(obj jsonb,k text) returns numeric
language plpgsql immutable set search_path='' as $$
begin
  if jsonb_typeof(obj->k) is distinct from 'string' or (obj->>k) !~ '^(0|[1-9][0-9]{0,17})([.][0-9]{1,6})?$' then
    perform public._err('invalid_contract','Enter '||k||' as an unsigned decimal amount with up to 18 integer and 6 decimal places.');
  end if;
  return trunc((obj->>k)::numeric * 1000000);
end $$;
create function scout_internal.scenario_date(obj jsonb) returns date
language plpgsql immutable set search_path='' as $$
declare v text := obj->>'date';
begin
  if v is null then return null; end if;
  if v !~ '^(19|20|21)[0-9]{2}-[0-9]{2}-[0-9]{2}$' or not pg_input_is_valid(v,'date') then
    perform public._err('invalid_contract','Use a valid YYYY-MM-DD date between 1900 and 2199.');
  end if;
  return v::date;
end $$;
-- n/d is a nonnegative rational. Round half up exactly at the output boundary.
create function scout_internal.scenario_decimal(n numeric,d numeric,places int) returns text
language sql immutable strict set search_path='' as $$
  select trim_scale(div(2*n*('1e'||places)::numeric+d,2*d)*('1e-'||places)::numeric)::text
$$;

-- Negative contributions and a single terminal distribution imply a unique
-- dated return when the net terminal distribution and earlier investment are positive.
create function scout_internal.scenario_irr(cash numeric[],dates date[],exit_day date,proceeds_n numeric,proceeds_d numeric)
returns jsonb language plpgsql immutable set search_path='' as $$
declare
  reason text := 'calculated'; rate text; terminal_n numeric := proceeds_n;
  log_amounts numeric[] := '{}'; years numeric[] := '{}'; i int; iteration int;
  low numeric(60,40) := 0.000000000001; high numeric(60,40) := 1000000000000;
  factor numeric(60,40); log_factor numeric; term numeric; balance numeric;
begin
  if proceeds_n=0 then reason:='no_positive_terminal_flow';
  elsif exit_day is null or array_position(dates,null) is not null then reason:='missing_cash_flow_dates';
  else
    for i in 1..cardinality(cash) loop
      if dates[i]=exit_day then terminal_n:=terminal_n-cash[i]*proceeds_d; end if;
    end loop;
    if terminal_n<=0 then reason:='no_positive_terminal_flow';
    elsif not exists(select from unnest(dates) day where day<exit_day) then reason:='no_elapsed_investment';
    else
      for i in 1..cardinality(cash) loop
        if dates[i]<exit_day then
          log_amounts:=array_append(log_amounts,ln(round(cash[i]*proceeds_d,50))-ln(round(terminal_n,50)));
          years:=array_append(years,round((exit_day-dates[i])::numeric,50)/365);
        end if;
      end loop;
      -- Solve sum(C_i / net_proceeds * factor ^ elapsed_years) = 1.
      -- Log-normalization avoids overflow. Tiny terms cannot affect a
      -- 12-place reported rate over the supported bracket, even for one day.
      for iteration in 0..114 loop
        factor:=case iteration when 0 then low when 1 then high else (low+high)/2 end;
        log_factor:=ln(factor);
        balance:=0;
        for i in 1..cardinality(years) loop
          term:=log_amounts[i]+log_factor*years[i];
          if term>1 then balance:=2; exit; end if;
          if term > -120 then balance:=balance+exp(round(term,50)); end if;
          exit when balance>1.1;
        end loop;
        if (iteration=0 and balance>1+1e-35) or (iteration=1 and balance<1-1e-35) then
          reason:='outside_precision'; exit;
        elsif iteration>1 then
          if balance<1 then low:=factor; else high:=factor; end if;
        end if;
      end loop;
      if reason='calculated' then rate:=trim_scale(round((low+high)/2-1,12))::text; end if;
    end if;
  end if;
  return jsonb_build_object('dated_irr',rate,'irr_status',reason);
end $$;

create function scout_internal.priced_equity_scenario(a jsonb) returns jsonb
language plpgsql immutable set search_path='' as $$
declare
  currency text:=a->>'currency'; exit_row jsonb:=a->'exit'; step jsonb; idx int:=0;
  day date; previous_day date; exit_day date; basis text; valuation numeric; raised numeric;
  invested numeric; pre numeric; post numeric; numerator numeric:=0; denominator numeric:=1;
  total numeric:=0; exit_value numeric; cash numeric[]:='{}'; dates date[]:='{}';
  entry_result jsonb; rounds_result jsonb:='[]'; item jsonb;
begin
  if a is null or octet_length(a::text)>16384 or jsonb_typeof(a) is distinct from 'object'
    or (a-array['instrument','currency','entry','rounds','exit'])<>'{}'
    or a->>'instrument' is distinct from 'fully_diluted_priced_equity'
    or jsonb_typeof(a->'entry') is distinct from 'object' or jsonb_typeof(a->'rounds') is distinct from 'array'
    or jsonb_typeof(exit_row) is distinct from 'object' then
    perform public._err('invalid_contract','Enter the fully diluted priced equity model with an entry, rounds and exit.');
  end if;
  -- Ordinary ISO 4217 currencies in SIX List One, published 2026-09-17.
  if currency is null or currency<>all(string_to_array(
    'AED AFN ALL AMD AOA ARS AUD AWG AZN BAM BBD BDT BHD BIF BMD BND BOB BRL BSD BTN BWP BYN BZD CAD CDF CHF CLP CNY COP CRC CUP CVE CZK DJF DKK DOP DZD EGP ERN ETB EUR FJD FKP GBP GEL GHS GIP GMD GNF GTQ GYD HKD HNL HTG HUF IDR ILS INR IQD IRR ISK JMD JOD JPY KES KGS KHR KMF KPW KRW KWD KYD KZT LAK LBP LKR LRD LSL LYD MAD MDL MGA MKD MMK MNT MOP MRU MUR MVR MWK MXN MYR MZN NAD NGN NIO NOK NPR NZD OMR PAB PEN PGK PHP PKR PLN PYG QAR RON RSD RUB RWF SAR SBD SCR SDG SEK SGD SHP SLE SOS SRD SSP STN SVC SYP SZL THB TJS TMT TND TOP TRY TTD TWD TZS UAH UGX USD UYU UZS VED VES VND VUV WST XAF XCD XCG XOF XPF YER ZAR ZMW ZWG',' ')) then
    perform public._err('invalid_contract','Choose one supported ISO 4217 currency for all amounts.');
  end if;
  if jsonb_array_length(a->'rounds')>12 or (exit_row-array['date','equity_value'])<>'{}' then
    perform public._err('invalid_contract','Use at most 12 later rounds and one terminal company equity value.');
  end if;
  exit_value:=scout_internal.scenario_micros(exit_row,'equity_value');
  exit_day:=scout_internal.scenario_date(exit_row);
  for step in select value from jsonb_array_elements(jsonb_build_array(a->'entry')||(a->'rounds')) loop
    if jsonb_typeof(step) is distinct from 'object' or (step-array['date','valuation_basis','valuation','round_total','investment'])<>'{}' then
      perform public._err('invalid_contract','Each financing must be a plain priced equity round.'); end if;
    day:=scout_internal.scenario_date(step);
    if day<previous_day or day>exit_day then perform public._err('invalid_contract','Financings and exit must be in chronological order.'); end if;
    previous_day:=coalesce(day,previous_day);
    basis:=step->>'valuation_basis';
    valuation:=scout_internal.scenario_micros(step,'valuation');
    raised:=scout_internal.scenario_micros(step,'round_total');
    invested:=scout_internal.scenario_micros(step,'investment');
    if basis is null or basis not in ('pre_money','post_money') or raised=0 or invested>raised or (idx=0 and invested=0) then
      perform public._err('invalid_contract','Choose a valuation basis, positive round total and valid investor contribution.'); end if;
    pre:=case basis when 'pre_money' then valuation else valuation-raised end;
    if pre<=0 then perform public._err('invalid_contract','Implied pre-money valuation must be positive.'); end if;
    post:=pre+raised;
    item:=jsonb_build_object('pre_money',scout_internal.scenario_decimal(pre,1000000,6),
      'post_money',scout_internal.scenario_decimal(post,1000000,6));
    if idx>0 then
      item:=item||jsonb_build_object('ownership_before',scout_internal.scenario_decimal(numerator,denominator,12),
        'retained_ownership',scout_internal.scenario_decimal(numerator*pre,denominator*post,12));
    end if;
    numerator:=numerator*pre+invested*denominator;
    denominator:=denominator*post;
    total:=total+invested;
    if invested>0 then cash:=array_append(cash,invested); dates:=array_append(dates,day); end if;
    item:=item||jsonb_build_object('ownership',scout_internal.scenario_decimal(numerator,denominator,12));
    if idx=0 then entry_result:=item; else rounds_result:=rounds_result||jsonb_build_array(item); end if;
    idx:=idx+1;
  end loop;
  return jsonb_build_object('model_version',1,'currency',currency,'entry',entry_result,'rounds',rounds_result,
    'total_invested',scout_internal.scenario_decimal(total,1000000,6),'exit_ownership',scout_internal.scenario_decimal(numerator,denominator,12),
    'gross_proceeds',scout_internal.scenario_decimal(exit_value*numerator,denominator*1000000,6),
    'gross_moic',scout_internal.scenario_decimal(exit_value*numerator,denominator*total,12))
    ||scout_internal.scenario_irr(cash,dates,exit_day,exit_value*numerator,denominator);
end $$;

revoke all on function scout_internal.scenario_micros(jsonb,text),scout_internal.scenario_date(jsonb),
  scout_internal.scenario_decimal(numeric,numeric,int),scout_internal.scenario_irr(numeric[],date[],date,numeric,numeric),
  scout_internal.priced_equity_scenario(jsonb) from public,anon,authenticated,service_role;

-- These signed-in RPCs take their user identity exclusively from the caller's JWT.
create function public.calculate_investment_scenario(p_workspace_id uuid,p_company_id uuid,p_assumptions jsonb)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if coalesce(public._member_role(auth.uid(),p_workspace_id),'') not in ('admin','analyst') then perform public._err('forbidden'); end if;
  if not exists(select from public.companies where workspace_id=p_workspace_id and id=p_company_id) then perform public._err('not_found'); end if;
  return scout_internal.priced_equity_scenario(p_assumptions);
end $$;
create function public.save_investment_scenario(p_workspace_id uuid,p_company_id uuid,p_scenario_id uuid,p_expected_version int,
  p_request_id uuid,p_title text,p_assumptions jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=auth.uid(); label text:=btrim(p_title); parent public.investment_scenarios; prior public.investment_scenario_revisions;
  calculated jsonb; next_version int;
begin
  perform 1 from public.workspace_members where workspace_id=p_workspace_id and user_id=actor and status='active'
    and role in ('admin','analyst') for share;
  if not found then perform public._err('forbidden'); end if;
  if not exists(select from public.companies where workspace_id=p_workspace_id and id=p_company_id) then perform public._err('not_found'); end if;
  if p_scenario_id is null or p_request_id is null or p_expected_version is null or p_expected_version<0 or
    label is null or length(label) not between 1 and 100 then perform public._err('invalid_contract','Supply a title, revision and save IDs.'); end if;
  perform pg_advisory_xact_lock(hashtextextended('scenario-request/'||p_workspace_id||actor||p_request_id,0));
  perform pg_advisory_xact_lock(hashtextextended('scenario-record/'||p_workspace_id||actor||p_scenario_id,0));
  select * into parent from public.investment_scenarios where workspace_id=p_workspace_id and owner_id=actor and id=p_scenario_id;
  select * into prior from public.investment_scenario_revisions where workspace_id=p_workspace_id and owner_id=actor and request_id=p_request_id;
  if found then
    if prior.scenario_id<>p_scenario_id or parent.company_id is distinct from p_company_id or prior.version-1<>p_expected_version
      or prior.title<>label or prior.assumptions is distinct from p_assumptions then
      perform public._err('idempotency_conflict','Save request already used with different input.'); end if;
    return jsonb_build_object('scenario_id',p_scenario_id,'version',prior.version,'result',prior.result);
  end if;
  if parent.id is not null and parent.company_id<>p_company_id then perform public._err('not_found'); end if;
  if coalesce(parent.current_version,0)<>p_expected_version then
    perform public._err('idempotency_conflict','Scenario changed. Reload before saving.'); end if;
  calculated:=scout_internal.priced_equity_scenario(p_assumptions);
  next_version:=p_expected_version+1;
  if parent.id is null then
    insert into public.investment_scenarios(workspace_id,owner_id,id,company_id,current_version,title)
      values(p_workspace_id,actor,p_scenario_id,p_company_id,next_version,label);
  else
    update public.investment_scenarios set title=label,current_version=next_version,updated_at=statement_timestamp()
      where workspace_id=p_workspace_id and owner_id=actor and id=p_scenario_id;
  end if;
  insert into public.investment_scenario_revisions(workspace_id,owner_id,scenario_id,version,request_id,title,assumptions,result)
    values(p_workspace_id,actor,p_scenario_id,next_version,p_request_id,label,p_assumptions,calculated);
  return jsonb_build_object('scenario_id',p_scenario_id,'version',next_version,'result',calculated);
end $$;
revoke all on function public.calculate_investment_scenario(uuid,uuid,jsonb),
  public.save_investment_scenario(uuid,uuid,uuid,int,uuid,text,jsonb) from public,anon,authenticated,service_role;
grant execute on function public.calculate_investment_scenario(uuid,uuid,jsonb),
  public.save_investment_scenario(uuid,uuid,uuid,int,uuid,text,jsonb) to authenticated;
