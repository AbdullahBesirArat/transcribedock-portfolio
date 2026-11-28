-- Seven-day private beta; migration grants nobody access and opens no gates.
alter table private.ai_pilot_control
  add column beta_starts_at timestamptz,
  add column beta_expires_at timestamptz,
  add column beta_approvals_used integer not null default 0 check(beta_approvals_used between 0 and 5),
  add constraint ai_beta_window check (
    (beta_starts_at is null and beta_expires_at is null) or
    (beta_starts_at is not null and beta_expires_at is not null
      and beta_expires_at=beta_starts_at+interval '168 hours'));
alter table private.ai_pilot_users
  add column beta_approved_at timestamptz,
  add column beta_consented_at timestamptz,
  add column beta_consent_version text,
  add constraint ai_beta_consent check (
    (beta_consented_at is null and beta_consent_version is null) or
    (beta_approved_at is not null and beta_consent_version is not null and beta_consented_at>=beta_approved_at
      and beta_consent_version='ai-beta-openai-v1'));

-- A non-identifying count survives account deletion: deleting an account must
-- not silently free a sixth invitation. Consent can never create an approval.
create function private.ai_beta_approval_guard() returns trigger
language plpgsql set search_path='' as $$
begin
  if tg_op='UPDATE' and old.beta_approved_at is not null
    and new.beta_approved_at is distinct from old.beta_approved_at then
    raise exception 'ai_disabled';
  end if;
  if new.beta_approved_at is not null and
    (tg_op='INSERT' or old.beta_approved_at is null) then
    if new.beta_approved_at>now() then raise exception 'invalid_request';end if;
    update private.ai_pilot_control set beta_approvals_used=beta_approvals_used+1
      where singleton and beta_approvals_used<5;
    if not found then raise exception 'ai_beta_full';end if;
  end if;
  return new;
end $$;
revoke all on function private.ai_beta_approval_guard() from public,anon,authenticated,service_role;
create trigger ai_beta_approval_guard before insert or update on private.ai_pilot_users
  for each row execute function private.ai_beta_approval_guard();

create function private.ai_beta_eligible(p_user_id uuid) returns boolean
language sql stable set search_path='' as $$
  select exists(select 1 from private.ai_pilot_users u cross join private.ai_pilot_control c
    where u.user_id=p_user_id and u.beta_approved_at<=now() and c.singleton
      and c.beta_starts_at<=now() and now()<c.beta_expires_at)
$$;
revoke all on function private.ai_beta_eligible(uuid) from public,anon,authenticated,service_role;
create or replace function private.ai_pilot_allowed(p_user_id uuid) returns boolean
language sql stable set search_path='' as $$
  select private.ai_beta_eligible(p_user_id) and exists(
    select 1 from private.ai_pilot_users u cross join private.ai_pilot_control c
      where u.user_id=p_user_id and u.beta_consented_at>=c.beta_starts_at
        and u.beta_consented_at<=now() and u.beta_consent_version='ai-beta-openai-v1')
$$;

-- Eligibility exposes only the caller's state, so an approved person can see
-- the notice before consenting. It confers no queue/read/dispatch authority.
create function public.ai_beta_status() returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_build_object('eligible',private.ai_beta_eligible(auth.uid()),
    'consented',private.ai_pilot_allowed(auth.uid()),'expires_at',
    case when private.ai_beta_eligible(auth.uid()) then
      (select beta_expires_at from private.ai_pilot_control where singleton) else null end)
$$;
create function public.set_ai_beta_consent(p_accept boolean,p_version text) returns jsonb
language plpgsql security definer set search_path='' as $$
begin
  if auth.uid() is null then raise exception 'not_authenticated';end if;
  if p_accept is null or p_version is distinct from 'ai-beta-openai-v1' then
    raise exception 'invalid_request';end if;
  if p_accept and not private.ai_beta_eligible(auth.uid()) then raise exception 'ai_disabled';end if;
  update private.ai_pilot_users set beta_consented_at=case when p_accept then now() else null end,
    beta_consent_version=case when p_accept then p_version else null end
    where user_id=auth.uid() and beta_approved_at is not null;
  if not found then raise exception 'ai_disabled';end if;
  return public.ai_beta_status();
end $$;
revoke all on function public.ai_beta_status(),public.set_ai_beta_consent(boolean,text)
  from public,anon,authenticated,service_role;
grant execute on function public.ai_beta_status(),public.set_ai_beta_consent(boolean,text) to authenticated;

-- Preserve the existing day ledger and all settlement/deletion paths. A small
-- trigger records their deltas under one independent lock, avoiding inversion
-- with profile/transcript/settings/job/day locks in the existing queue.
alter table private.ai_settings add column global_monthly_micro_usd bigint not null default 4000000
  check(global_monthly_micro_usd between 1 and 4000000);
create table private.ai_monthly_guard(singleton boolean primary key default true check(singleton));
insert into private.ai_monthly_guard values(true);
create table private.ai_global_usage_months (
  month date primary key check(extract(day from month)=1),
  reserved_micro_usd bigint not null default 0 check(reserved_micro_usd>=0),
  spent_micro_usd bigint not null default 0 check(spent_micro_usd>=0)
);
insert into private.ai_global_usage_months(month,reserved_micro_usd,spent_micro_usd)
  select date_trunc('month',day)::date,sum(reserved_micro_usd),sum(spent_micro_usd)
    from private.ai_global_usage_days group by 1;
alter table private.ai_monthly_guard enable row level security;
alter table private.ai_global_usage_months enable row level security;
revoke all on private.ai_monthly_guard,private.ai_global_usage_months
  from public,anon,authenticated,service_role;

create function private.ai_monthly_accounting() returns trigger
language plpgsql set search_path='' as $$
declare r bigint; s bigint; origin_month date; settled_month date; cap bigint;
begin
  if tg_op='DELETE' then raise exception 'ai_accounting_error';end if;
  if tg_op='UPDATE' and new.day<>old.day then raise exception 'ai_accounting_error';end if;
  r:=new.reserved_micro_usd-case when tg_op='INSERT' then 0 else old.reserved_micro_usd end;
  s:=new.spent_micro_usd-case when tg_op='INSERT' then 0 else old.spent_micro_usd end;
  if s<0 or (r>=0 and s>0) or (r<0 and s> -r) then raise exception 'ai_accounting_error';end if;
  perform 1 from private.ai_monthly_guard where singleton for update;
  if not found then raise exception 'ai_accounting_error';end if;
  select global_monthly_micro_usd into cap from private.ai_settings where singleton;
  if cap is null then raise exception 'ai_accounting_error';end if;
  origin_month:=date_trunc('month',new.day)::date;
  settled_month:=date_trunc('month',now() at time zone 'UTC')::date;
  insert into private.ai_global_usage_months(month) values(origin_month),(settled_month) on conflict do nothing;
  update private.ai_global_usage_months set reserved_micro_usd=reserved_micro_usd+r where month=origin_month;
  -- A call settling across midnight cannot disappear from the new month's
  -- exposure: charge settlement month, and carry ALL outstanding reservations.
  update private.ai_global_usage_months set spent_micro_usd=spent_micro_usd+s where month=settled_month;
  if r>0 and (select spent_micro_usd from private.ai_global_usage_months where month=settled_month)
    +(select sum(reserved_micro_usd) from private.ai_global_usage_months)
      >cap
    then raise exception 'ai_budget_limit';end if;
  return new;
end $$;
revoke all on function private.ai_monthly_accounting() from public,anon,authenticated,service_role;
create trigger ai_monthly_accounting after insert or update or delete on private.ai_global_usage_days
  for each row execute function private.ai_monthly_accounting();
