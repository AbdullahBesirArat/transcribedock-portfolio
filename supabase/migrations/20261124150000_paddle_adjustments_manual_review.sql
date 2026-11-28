-- NOT APPLIED — requires explicit human approval
-- Keep the old reversal columns and audit table for compatibility, with writes disabled.
alter table private.paddle_credit_transactions
  add constraint paddle_credit_transactions_no_reversals check (reversed_seconds = 0 and not fully_reversed);
alter table private.paddle_adjustment_reversals
  add constraint paddle_adjustment_reversals_disabled check (false);

create table private.paddle_adjustment_reviews (
  adjustment_id text primary key references private.paddle_adjustments(adjustment_id),
  transaction_id text not null references private.paddle_credit_transactions(transaction_id),
  user_id uuid not null,
  reason text not null check (reason in ('effective_adjustment', 'reversal', 'chargeback_warning', 'partial', 'conflict')),
  status text not null default 'open' check (status in ('open', 'resolved')),
  opened_at timestamptz not null default now(),
  resolved_at timestamptz,
  resolved_note text
);
alter table private.paddle_adjustment_reviews enable row level security;
revoke all on private.paddle_adjustment_reviews from public, anon, authenticated, service_role;

create function public.list_open_paddle_adjustment_reviews(p_limit int)
returns setof private.paddle_adjustment_reviews
language sql stable security definer set search_path = '' as $$
  select * from private.paddle_adjustment_reviews
  where status = 'open'
  order by opened_at, adjustment_id
  limit greatest(1, least(coalesce(p_limit, 50), 200));
$$;

create function public.resolve_paddle_adjustment_review(p_adjustment_id text, p_note text)
returns text language plpgsql security definer set search_path = '' as $$
begin
  if p_adjustment_id is null or length(p_adjustment_id) not between 1 and 200
    or p_note is null or length(p_note) > 1000 or p_note !~ '[^[:space:]]' then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;
  update private.paddle_adjustment_reviews
    set status = 'resolved', resolved_at = now(), resolved_note = btrim(p_note)
    where adjustment_id = p_adjustment_id and status = 'open';
  if found then return 'resolved'; end if;
  if exists (select 1 from private.paddle_adjustment_reviews where adjustment_id = p_adjustment_id) then
    return 'already_resolved';
  end if;
  return 'not_found';
end;
$$;

revoke all on function public.list_open_paddle_adjustment_reviews(int),
  public.resolve_paddle_adjustment_review(text,text) from public, anon, authenticated, service_role;
grant execute on function public.list_open_paddle_adjustment_reviews(int),
  public.resolve_paddle_adjustment_review(text,text) to service_role;

create or replace function private.resolve_billing_entitlement(p_user uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare s public.billing_subscriptions; p private.billing_credit_prices; n integer;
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
 return jsonb_build_object('eligible',true,'subscription_id',s.paddle_subscription_id,
   'plan',p.plan_key,'period_start',s.current_period_start,'period_end',s.current_period_end,
   'seconds',p.seconds_per_period,'version',p.contract_version,'ai_notes',p.ai_notes,'ai_chat',p.ai_chat,
   'ai_jobs',p.ai_jobs_per_period,'ai_budget',p.ai_budget_micros_per_period);
end $$;

create or replace function private.apply_paddle_adjustment(
  p_event_id text, p_event_type text, p_occurred_at timestamptz, p_version timestamptz,
  p_adjustment_id text, p_transaction_id text, p_action text, p_status text,
  p_adjustment_type text, p_currency text, p_total_minor text
) returns text language plpgsql security definer set search_path = '' as $$
declare
  txn private.paddle_credit_transactions;
  previous private.paddle_adjustments;
  owner_id uuid;
  effective boolean;
  reason text;
  amount bigint := p_total_minor::bigint;
begin
  perform pg_advisory_xact_lock(hashtextextended('billing-adjustment:' || p_adjustment_id, 0));
  if exists(select 1 from private.paddle_adjustment_quarantine q where q.event_id = p_event_id and q.reason <> 'unresolved_user') then
    return 'conflict';
  end if;
  if exists(select 1 from private.paddle_webhook_events where event_id = p_event_id) then
    return 'duplicate';
  end if;

  select * into txn from private.paddle_credit_transactions where transaction_id = p_transaction_id;
  if txn.transaction_id is not null then
    select user_id into owner_id from public.billing_subscriptions
      where paddle_subscription_id = txn.subscription_id;
    if owner_id is not null then
      perform 1 from public.profiles where id = owner_id for update;
      if found then
        perform private.lock_billing_user(owner_id);
        if not exists(select 1 from public.billing_subscriptions
          where paddle_subscription_id = txn.subscription_id and user_id = owner_id) then
          owner_id := null;
        end if;
      else
        owner_id := null;
      end if;
    end if;
  end if;
  if owner_id is null then
    insert into private.paddle_adjustment_quarantine(event_id, transaction_id, adjustment_id, reason)
    values (p_event_id, p_transaction_id, p_adjustment_id, 'unresolved_user')
    on conflict (event_id) do nothing;
    return 'unresolved_user';
  end if;
  delete from private.paddle_adjustment_quarantine q
    where q.event_id = p_event_id and q.reason = 'unresolved_user';
  if public.record_paddle_event(p_event_id, p_event_type, p_occurred_at, txn.subscription_id) = 'duplicate' then
    return 'duplicate';
  end if;
  update private.paddle_webhook_events set paddle_transaction_id = p_transaction_id where event_id = p_event_id;
  if exists(select 1 from public.account_deletion_requests where user_id = owner_id) then
    return 'account_unavailable';
  end if;

  select * into previous from private.paddle_adjustments where adjustment_id = p_adjustment_id;
  effective := p_action in ('refund', 'chargeback') and p_status in ('approved', 'credited');

  if previous.adjustment_id is not null and (previous.transaction_id, previous.action, previous.adjustment_type, previous.currency)
    is distinct from (p_transaction_id, p_action, p_adjustment_type, p_currency) then
    reason := 'adjustment_binding_conflict';
  elsif previous.adjustment_id is not null and p_version < previous.version then
    return 'stale';
  elsif p_currency <> txn.currency then
    reason := 'currency_mismatch';
  elsif previous.adjustment_id is not null and p_version = previous.version then
    if (previous.status, previous.total_minor) is not distinct from (p_status, amount) then
      return 'stale';
    end if;
    reason := 'adjustment_version_conflict';
  end if;

  if reason is not null then
    insert into private.paddle_adjustment_quarantine(event_id, transaction_id, adjustment_id, reason)
    values (p_event_id, p_transaction_id, p_adjustment_id, reason);
    -- Never attach a contradictory transaction to someone else's review.
    if previous.transaction_id = p_transaction_id then
      insert into private.paddle_adjustment_reviews(adjustment_id, transaction_id, user_id, reason)
      values (p_adjustment_id, p_transaction_id, owner_id, 'conflict')
      on conflict (adjustment_id) do update set reason = 'conflict', status = 'open',
        opened_at = case when paddle_adjustment_reviews.status = 'resolved' then now()
          else paddle_adjustment_reviews.opened_at end,
        resolved_at = null, resolved_note = null;
    end if;
    return 'conflict';
  end if;

  insert into private.paddle_adjustments(
    adjustment_id, transaction_id, version, action, status, adjustment_type, currency, total_minor, effective
  ) values (
    p_adjustment_id, p_transaction_id, p_version, p_action, p_status, p_adjustment_type, p_currency, amount, effective
  ) on conflict (adjustment_id) do update
    set version = excluded.version, status = excluded.status, total_minor = excluded.total_minor, effective = excluded.effective;

  reason := case
    when p_status = 'reversed' or p_action in ('chargeback_reverse', 'credit_reverse', 'chargeback_warning_reverse')
      then 'reversal'
    when p_action = 'chargeback_warning' then 'chargeback_warning'
    when p_adjustment_type = 'partial' then 'partial'
    when p_status in ('approved', 'credited') then 'effective_adjustment'
    when previous.status in ('approved', 'credited', 'rejected') and previous.status <> p_status
      then 'conflict'
  end;

  if reason is not null or exists (
    select 1 from private.paddle_adjustment_reviews r
    where r.adjustment_id = p_adjustment_id
      and (previous.status, previous.total_minor) is distinct from (p_status, amount)
  ) then
    insert into private.paddle_adjustment_reviews(adjustment_id, transaction_id, user_id, reason)
    values (p_adjustment_id, p_transaction_id, owner_id, coalesce(reason, 'conflict'))
    on conflict (adjustment_id) do update set reason = excluded.reason, status = 'open',
      opened_at = case when paddle_adjustment_reviews.status = 'resolved' then now()
        else paddle_adjustment_reviews.opened_at end,
      resolved_at = null, resolved_note = null
    where paddle_adjustment_reviews.status = 'open'
       or (previous.status, previous.total_minor) is distinct from (p_status, amount);
    return 'review_required';
  end if;
  return 'recorded';
end;
$$;
