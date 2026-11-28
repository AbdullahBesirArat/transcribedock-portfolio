-- NOT APPLIED — requires explicit human approval
-- Transaction evidence is recorded independently of subscription delivery order.
alter table private.paddle_webhook_events add column paddle_transaction_id text;

create table private.paddle_credit_transactions (
  transaction_id text primary key,
  subscription_id text not null,
  price_id text not null,
  period_start timestamptz not null,
  period_end timestamptz not null check (period_end > period_start),
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  total_minor bigint not null check (total_minor >= 0),
  granted_seconds integer check (granted_seconds > 0),
  reversed_seconds integer not null default 0 check (reversed_seconds >= 0),
  fully_reversed boolean not null default false,
  check (reversed_seconds <= coalesce(granted_seconds, 0))
);
create index paddle_credit_transactions_period
  on private.paddle_credit_transactions(subscription_id, period_start);

create table private.paddle_adjustments (
  adjustment_id text primary key,
  transaction_id text not null references private.paddle_credit_transactions(transaction_id),
  version timestamptz not null,
  action text not null,
  status text not null,
  adjustment_type text not null,
  currency text not null,
  total_minor bigint not null check (total_minor >= 0),
  effective boolean not null
);
create index paddle_adjustments_transaction on private.paddle_adjustments(transaction_id);

create table private.paddle_adjustment_reversals (
  event_id text primary key,
  adjustment_id text not null references private.paddle_adjustments(adjustment_id),
  intended_reversal_seconds bigint not null,
  deficit_seconds bigint not null,
  reserved_seconds bigint not null,
  recorded_at timestamptz not null default now()
);

create table private.paddle_adjustment_quarantine (
  event_id text primary key,
  transaction_id text not null,
  adjustment_id text,
  reason text not null,
  recorded_at timestamptz not null default now()
);

alter table private.paddle_credit_transactions enable row level security;
alter table private.paddle_adjustments enable row level security;
alter table private.paddle_adjustment_reversals enable row level security;
alter table private.paddle_adjustment_quarantine enable row level security;
revoke all on private.paddle_credit_transactions, private.paddle_adjustments,
  private.paddle_adjustment_reversals, private.paddle_adjustment_quarantine
  from public, anon, authenticated, service_role;

create function public.record_paddle_credit_transaction(
  p_event_id text, p_occurred_at timestamptz, p_transaction_id text, p_subscription_id text,
  p_price_id text, p_period_start timestamptz, p_period_end timestamptz,
  p_currency text, p_total_minor text
) returns text language plpgsql security definer set search_path = '' as $$
declare
  result text;
  txn private.paddle_credit_transactions;
  ledger private.paddle_webhook_events;
begin
  if length(p_transaction_id) not between 1 and 200
    or length(p_subscription_id) not between 1 and 200
    or length(p_price_id) not between 1 and 200
    or p_transaction_id is null or p_subscription_id is null or p_price_id is null
    or p_period_start is null or p_period_end is null or p_period_end <= p_period_start
    or p_currency is null or p_currency !~ '^[A-Z]{3}$'
    or p_total_minor is null or p_total_minor !~ '^[0-9]{1,18}$' then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  if exists(select 1 from private.paddle_adjustment_quarantine where event_id = p_event_id) then
    return 'conflict';
  end if;
  result := public.record_paddle_event(p_event_id, 'transaction.completed', p_occurred_at, p_subscription_id);
  -- A replay can supply evidence for a transaction logged before this migration.
  select * into ledger from private.paddle_webhook_events where event_id = p_event_id for update;
  if (ledger.event_type, ledger.occurred_at, ledger.paddle_subscription_id)
    is distinct from ('transaction.completed'::text, p_occurred_at, p_subscription_id)
    or (ledger.paddle_transaction_id is not null and ledger.paddle_transaction_id <> p_transaction_id) then
    return 'conflict';
  end if;

  insert into private.paddle_credit_transactions(
    transaction_id, subscription_id, price_id, period_start, period_end, currency, total_minor, granted_seconds
  ) values (
    p_transaction_id, p_subscription_id, p_price_id, p_period_start, p_period_end, p_currency,
    p_total_minor::bigint, (select seconds_per_period from private.billing_credit_prices where price_id = p_price_id)
  ) on conflict (transaction_id) do nothing;

  select * into txn from private.paddle_credit_transactions where transaction_id = p_transaction_id;
  if (txn.subscription_id, txn.price_id, txn.period_start, txn.period_end, txn.currency, txn.total_minor)
    is distinct from (p_subscription_id, p_price_id, p_period_start, p_period_end, p_currency, p_total_minor::bigint) then
    insert into private.paddle_adjustment_quarantine(event_id, transaction_id, reason)
    values (p_event_id, p_transaction_id, 'transaction_binding_conflict') on conflict (event_id) do nothing;
    return 'conflict';
  end if;
  update private.paddle_webhook_events set paddle_transaction_id = p_transaction_id
    where event_id = p_event_id and paddle_transaction_id is null;
  return result;
end;
$$;

create function private.apply_paddle_adjustment(
  p_event_id text, p_event_type text, p_occurred_at timestamptz, p_version timestamptz,
  p_adjustment_id text, p_transaction_id text, p_action text, p_status text,
  p_adjustment_type text, p_currency text, p_total_minor text
) returns text language plpgsql security definer set search_path = '' as $$
declare
  txn private.paddle_credit_transactions;
  previous private.paddle_adjustments;
  owner_id uuid;
  effective boolean;
  terminal_status text;
  reason text;
  intended bigint;
  period_allowance integer;
  unused_ceiling bigint;
  spent bigint;
  held bigint;
  cumulative_minor numeric;
  full_reversal boolean;
  amount bigint := p_total_minor::bigint;
begin
  perform pg_advisory_xact_lock(hashtextextended('billing-adjustment:' || p_adjustment_id, 0));
  if exists(select 1 from private.paddle_adjustment_quarantine where event_id = p_event_id) then
    return 'conflict';
  end if;
  if exists(select 1 from private.paddle_webhook_events where event_id = p_event_id) then
    return 'duplicate';
  end if;

  select * into txn from private.paddle_credit_transactions where transaction_id = p_transaction_id;
  if not found then return 'unresolved_user'; end if;
  select user_id into owner_id from public.billing_subscriptions where paddle_subscription_id = txn.subscription_id;
  if owner_id is null then return 'unresolved_user'; end if;
  perform 1 from public.profiles where id = owner_id for update;
  if not found then return 'unresolved_user'; end if;
  perform private.lock_billing_user(owner_id);
  if not exists(select 1 from public.billing_subscriptions
    where paddle_subscription_id = txn.subscription_id and user_id = owner_id) then
    return 'unresolved_user';
  end if;
  if public.record_paddle_event(p_event_id, p_event_type, p_occurred_at, txn.subscription_id) = 'duplicate' then
    return 'duplicate';
  end if;
  update private.paddle_webhook_events set paddle_transaction_id = p_transaction_id where event_id = p_event_id;
  if exists(select 1 from public.account_deletion_requests where user_id = owner_id) then
    return 'account_unavailable';
  end if;

  select * into previous from private.paddle_adjustments where adjustment_id = p_adjustment_id;
  terminal_status := case when p_status = 'credited' then 'approved' else p_status end;
  effective := p_action in ('refund', 'chargeback') and terminal_status = 'approved';

  if previous.adjustment_id is not null and (previous.transaction_id, previous.action, previous.adjustment_type, previous.currency)
    is distinct from (p_transaction_id, p_action, p_adjustment_type, p_currency) then
    reason := 'adjustment_binding_conflict';
  elsif previous.adjustment_id is not null and p_version < previous.version then
    return 'stale';
  elsif p_currency <> txn.currency then
    reason := 'currency_mismatch';
  elsif previous.adjustment_id is not null and p_version = previous.version then
    if (previous.status, previous.total_minor) is not distinct from (terminal_status, amount) then
      return 'stale';
    end if;
    reason := 'adjustment_version_conflict';
  elsif p_status = 'reversed' or p_action in ('chargeback_reverse', 'credit_reverse') then
    reason := 'manual_reversal_required';
  elsif previous.status in ('approved', 'rejected')
    and (previous.status <> terminal_status or (previous.effective and previous.total_minor <> amount)) then
    reason := 'terminal_adjustment_changed';
  elsif effective and p_adjustment_type = 'partial' and (amount <= 0 or amount > txn.total_minor) then
    reason := 'invalid_partial_amount';
  end if;

  if reason is not null then
    insert into private.paddle_adjustment_quarantine(event_id, transaction_id, adjustment_id, reason)
    values (p_event_id, p_transaction_id, p_adjustment_id, reason);
    return 'conflict';
  end if;

  insert into private.paddle_adjustments(
    adjustment_id, transaction_id, version, action, status, adjustment_type, currency, total_minor, effective
  ) values (
    p_adjustment_id, p_transaction_id, p_version, p_action, terminal_status, p_adjustment_type, p_currency, amount, effective
  ) on conflict (adjustment_id) do update
    set version = excluded.version, status = excluded.status, total_minor = excluded.total_minor, effective = excluded.effective;

  if not effective or previous.effective or txn.granted_seconds is null then
    return 'recorded';
  end if;

  select coalesce(sum(total_minor), 0), coalesce(bool_or(adjustment_type = 'full'), false)
    into cumulative_minor, full_reversal
  from private.paddle_adjustments where transaction_id = p_transaction_id and paddle_adjustments.effective;
  update private.paddle_credit_transactions
  set fully_reversed = full_reversal,
      reversed_seconds = case when full_reversal then granted_seconds else
        floor(granted_seconds * least(cumulative_minor, total_minor) / total_minor)::integer end
  where transaction_id = p_transaction_id;

  -- The user's mutex also serializes reservation, release and consumption.
  select coalesce(sum(c.seconds) filter (where c.state = 'CONSUMED'), 0),
         coalesce(sum(c.seconds) filter (where c.state = 'RESERVED'), 0)
    into spent, held
  from private.billing_credit_periods p join private.billing_job_credits c on c.period_id = p.id
  where p.user_id = owner_id and p.subscription_id = txn.subscription_id and p.period_start = txn.period_start;

  select p.seconds_per_period into period_allowance
  from public.billing_subscriptions s join private.billing_credit_prices p on p.price_id = s.paddle_price_id
  where s.paddle_subscription_id = txn.subscription_id and s.current_period_start = txn.period_start;
  period_allowance := coalesce(period_allowance, txn.granted_seconds);
  select case when bool_or(fully_reversed) then period_allowance
              else least(period_allowance, sum(reversed_seconds)) end
    into intended
  from private.paddle_credit_transactions
  where subscription_id = txn.subscription_id and period_start = txn.period_start;
  unused_ceiling := period_allowance - intended;
  insert into private.paddle_adjustment_reversals(
    event_id, adjustment_id, intended_reversal_seconds, deficit_seconds, reserved_seconds
  ) values (p_event_id, p_adjustment_id, intended, greatest(0, spent - unused_ceiling), held);

  return 'applied';
end;
$$;

create function public.apply_paddle_adjustment_event(
  p_event_id text, p_event_type text, p_occurred_at timestamptz, p_version timestamptz,
  p_adjustment_id text, p_transaction_id text, p_action text, p_status text,
  p_adjustment_type text, p_currency text, p_total_minor text
) returns text language plpgsql security definer set search_path = '' as $$
begin
  if p_event_type is null or p_event_type not in ('adjustment.created', 'adjustment.updated')
    or p_version is null or p_occurred_at is null
    or p_adjustment_id is null or length(p_adjustment_id) not between 1 and 200
    or p_transaction_id is null or length(p_transaction_id) not between 1 and 200
    or p_action is null or p_action not in ('refund', 'chargeback', 'credit', 'credit_reverse',
      'chargeback_reverse', 'chargeback_warning', 'chargeback_warning_reverse')
    or p_status is null or p_status not in ('pending_approval', 'approved', 'credited', 'rejected', 'reversed')
    or p_adjustment_type is null or p_adjustment_type not in ('full', 'partial')
    or p_currency is null or p_currency !~ '^[A-Z]{3}$'
    or p_total_minor is null or p_total_minor !~ '^[0-9]{1,18}$' then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;
  return private.apply_paddle_adjustment(p_event_id, p_event_type, p_occurred_at, p_version,
    p_adjustment_id, p_transaction_id, p_action, p_status, p_adjustment_type, p_currency, p_total_minor);
end;
$$;

revoke all on function private.apply_paddle_adjustment(text,text,timestamptz,timestamptz,text,text,text,text,text,text,text)
  from public, anon, authenticated, service_role;
revoke all on function public.apply_paddle_adjustment_event(text,text,timestamptz,timestamptz,text,text,text,text,text,text,text)
  from public, anon, authenticated, service_role;
grant execute on function public.apply_paddle_adjustment_event(text,text,timestamptz,timestamptz,text,text,text,text,text,text,text)
  to service_role;
revoke all on function public.record_paddle_credit_transaction(text,timestamptz,text,text,text,timestamptz,timestamptz,text,text)
  from public, anon, authenticated, service_role;
grant execute on function public.record_paddle_credit_transaction(text,timestamptz,text,text,text,timestamptz,timestamptz,text,text)
  to service_role;

create or replace function private.resolve_billing_entitlement(p_user uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare s public.billing_subscriptions; p private.billing_credit_prices; n integer;
 reversed bigint; fully_reversed boolean; spent bigint; effective_seconds bigint;
begin
 if not private.billing_account_eligible(p_user) then
   return jsonb_build_object('eligible',false,'reason','account_unavailable'); end if;
 select count(*) into n from public.billing_subscriptions where user_id=p_user and status='active';
 if n<>1 then return jsonb_build_object('eligible',false,'reason',case when n>1 then 'subscription_ambiguous' else 'subscription_inactive' end); end if;
 select * into s from public.billing_subscriptions where user_id=p_user and status='active';
 if s.entitlement_conflict then return jsonb_build_object('eligible',false,'reason','subscription_conflict'); end if;
 if s.current_period_start is null or s.current_period_end is null
    or now()<s.current_period_start or now()>=s.current_period_end
    or (s.scheduled_change_action in ('cancel','pause') and s.scheduled_change_effective_at<=now()) then
   return jsonb_build_object('eligible',false,'reason','period_unavailable'); end if;
 select * into p from private.billing_credit_prices where price_id=s.paddle_price_id
    and product_id=s.paddle_product_id and billing_interval=s.billing_interval;
 if p.price_id is null then return jsonb_build_object('eligible',false,'reason','plan_unconfigured'); end if;
  select coalesce(sum(t.reversed_seconds), 0), coalesce(bool_or(t.fully_reversed), false)
    into reversed, fully_reversed
  from private.paddle_credit_transactions t
  where t.subscription_id = s.paddle_subscription_id
    and t.period_start = s.current_period_start;
  effective_seconds := p.seconds_per_period;
  if reversed > 0 or fully_reversed then
    select coalesce(sum(c.seconds), 0) into spent
    from private.billing_credit_periods bucket join private.billing_job_credits c on c.period_id = bucket.id
    where bucket.user_id = p_user and bucket.subscription_id = s.paddle_subscription_id
      and bucket.period_start = s.current_period_start and c.state = 'CONSUMED';
    effective_seconds := greatest(spent, case when fully_reversed then 0 else effective_seconds - reversed end);
  end if;
 return jsonb_build_object('eligible',true,'subscription_id',s.paddle_subscription_id,
   'plan',p.plan_key,'period_start',s.current_period_start,'period_end',s.current_period_end,
   'seconds',effective_seconds,'version',p.contract_version,'ai_notes',p.ai_notes,'ai_chat',p.ai_chat,
   'ai_jobs',p.ai_jobs_per_period,'ai_budget',p.ai_budget_micros_per_period);
end $$;
