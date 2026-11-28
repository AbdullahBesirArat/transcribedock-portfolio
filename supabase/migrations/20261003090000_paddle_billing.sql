-- Phase 9 — Paddle billing, Phase 1 (SANDBOX). Durable billing state.
--
-- What this adds, and why it is shaped this way:
--
--   * public.billing_customers      user → Paddle customer mapping, owner-readable.
--   * public.billing_subscriptions  the subscription mirror the billing UI reads.
--   * private.paddle_webhook_events the idempotency ledger (event_id = dedup key).
--   * private.billing_checkout_intents  opaque server-issued tokens that let a
--     webhook attribute a Paddle subscription to an application user without
--     the browser ever handling a user ID.
--
-- Security model, consistent with the rest of this schema:
--
--   * The browser can read its own billing rows and can write NONE of them.
--     There is no INSERT/UPDATE/DELETE policy on either public table, and the
--     write privileges are revoked from `authenticated` outright, so a client
--     cannot self-upgrade by crafting a request. Paid status is only ever set
--     by a verified webhook.
--   * Elevated writes go through SECURITY DEFINER functions granted to
--     `service_role` only — the same contract the transcription worker uses —
--     rather than by handing the webhook direct table access.
--   * Customer email is deliberately NOT mirrored. It already exists in
--     auth.users; copying it into a billing table would duplicate personal data
--     for no read this product performs.
--   * No webhook payload is stored. The ledger keeps identifiers and times,
--     which is all idempotency and ordering need.
--
-- Paddle ID checks use a prefix plus a length range rather than the exact
-- 26-character shape the API documents today. An exact length would turn a
-- future Paddle ID format change into a permanently failing webhook (the retry
-- would re-fail for three days); a prefix still rejects empty strings and
-- values pasted into the wrong column.

-- ---------------------------------------------------------------------------
-- public.billing_customers
-- ---------------------------------------------------------------------------
create table public.billing_customers (
  user_id uuid primary key references auth.users (id) on delete cascade,
  paddle_customer_id text not null unique
    check (paddle_customer_id ~ '^ctm_[a-z0-9]{20,40}$'),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

comment on table public.billing_customers is
  'Maps an application user to their Paddle customer. Written only by public.apply_paddle_subscription_event. Owner-only SELECT.';

create trigger billing_customers_set_updated_at
before update on public.billing_customers
for each row execute function public.set_updated_at();

-- ---------------------------------------------------------------------------
-- public.billing_subscriptions
-- ---------------------------------------------------------------------------
create table public.billing_subscriptions (
  paddle_subscription_id text primary key
    check (paddle_subscription_id ~ '^sub_[a-z0-9]{20,40}$'),
  user_id uuid not null references auth.users (id) on delete cascade,
  paddle_customer_id text not null check (paddle_customer_id ~ '^ctm_[a-z0-9]{20,40}$'),
  paddle_product_id text not null check (paddle_product_id ~ '^pro_[a-z0-9]{20,40}$'),
  paddle_price_id text not null check (paddle_price_id ~ '^pri_[a-z0-9]{20,40}$'),

  -- Paddle's subscription status vocabulary, verified against the current API
  -- (and @paddle/paddle-node-sdk's SubscriptionStatus union).
  status text not null
    check (status in ('active', 'canceled', 'past_due', 'paused', 'trialing')),

  -- The interval Paddle bills on. Nullable because a subscription item can in
  -- principle carry a non-recurring price; day/week are accepted even though
  -- this catalog only sells month/year, so an interval change does not need a
  -- migration before the webhook can record it.
  billing_interval text check (billing_interval in ('day', 'week', 'month', 'year')),

  current_period_start timestamptz,
  current_period_end timestamptz,
  canceled_at timestamptz,

  -- A pending cancel/pause/resume. Non-null means the subscription keeps its
  -- current status until the effective date, which is what the UI must say.
  scheduled_change_action text check (scheduled_change_action in ('cancel', 'pause', 'resume')),
  scheduled_change_effective_at timestamptz,

  -- Which event produced this row's state. last_event_occurred_at is the
  -- ordering guard: an event older than the stored state is not applied, so
  -- out-of-order delivery converges on the newest state rather than the
  -- last-arriving one.
  last_event_id text not null,
  last_event_type text not null,
  last_event_occurred_at timestamptz not null,

  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),

  constraint billing_subscriptions_period_order
    check (
      current_period_start is null
      or current_period_end is null
      or current_period_end >= current_period_start
    ),
  constraint billing_subscriptions_scheduled_change_complete
    check ((scheduled_change_action is null) = (scheduled_change_effective_at is null))
);

comment on table public.billing_subscriptions is
  'Mirror of Paddle subscription state, written only by verified webhooks via public.apply_paddle_subscription_event. Owner-only SELECT.';

create index billing_subscriptions_user_id_idx
  on public.billing_subscriptions (user_id);

create index billing_subscriptions_customer_id_idx
  on public.billing_subscriptions (paddle_customer_id);

create trigger billing_subscriptions_set_updated_at
before update on public.billing_subscriptions
for each row execute function public.set_updated_at();

-- ---------------------------------------------------------------------------
-- private.paddle_webhook_events — idempotency ledger
-- ---------------------------------------------------------------------------
create table private.paddle_webhook_events (
  event_id text primary key check (length(event_id) between 1 and 200),
  event_type text not null check (length(event_type) between 1 and 100),
  occurred_at timestamptz not null,
  paddle_subscription_id text,
  received_at timestamptz not null default now()
);

comment on table private.paddle_webhook_events is
  'One row per processed Paddle event. Paddle re-sends the same event_id on every retry, so the primary key is the dedup key. No payload is stored.';

create index paddle_webhook_events_received_at_idx
  on private.paddle_webhook_events (received_at);

alter table private.paddle_webhook_events enable row level security;
revoke all on table private.paddle_webhook_events from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- private.billing_checkout_intents — opaque user↔checkout binding
-- ---------------------------------------------------------------------------
--
-- The browser receives only `token` and hands it to Paddle as
-- custom_data.intent. The webhook trades it back for a user. Consequences:
--
--   * No application user ID is ever present in client JavaScript, in a
--     Paddle checkout payload, or in a webhook body.
--   * An attacker cannot bind someone else's subscription to their own
--     account, because there is no user identifier in the protocol to forge —
--     only a random token that the server issued to an authenticated session.
create table private.billing_checkout_intents (
  token text primary key check (token ~ '^[0-9a-f]{64}$'),
  user_id uuid not null references auth.users (id) on delete cascade,
  paddle_price_id text not null check (paddle_price_id ~ '^pri_[a-z0-9]{20,40}$'),
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  -- Kept (not deleted) after use so a retried webhook resolves identically.
  consumed_at timestamptz,
  paddle_subscription_id text
);

comment on table private.billing_checkout_intents is
  'Single-purpose opaque tokens binding an authenticated user to a pending checkout. Keeps application user IDs out of the browser and out of Paddle payloads.';

create index billing_checkout_intents_user_id_idx
  on private.billing_checkout_intents (user_id);

create index billing_checkout_intents_expires_at_idx
  on private.billing_checkout_intents (expires_at);

alter table private.billing_checkout_intents enable row level security;
revoke all on table private.billing_checkout_intents from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Tunables, as functions so they are visible in one place
-- ---------------------------------------------------------------------------

-- 24 hours: long enough that a customer who opens checkout, walks away and
-- returns still resolves; short enough that an unused token does not linger.
create function private.billing_checkout_intent_ttl()
returns interval language sql immutable set search_path = '' as $$
  select interval '24 hours';
$$;
revoke execute on function private.billing_checkout_intent_ttl() from public, anon, authenticated, service_role;

-- Cap on live intents per user. A checkout that is opened and abandoned
-- repeatedly must not become an unbounded insert path for an authenticated
-- caller; 20 is far above any honest use of the pricing page.
create function private.billing_checkout_intent_limit()
returns integer language sql immutable set search_path = '' as $$
  select 20;
$$;
revoke execute on function private.billing_checkout_intent_limit() from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- public.create_billing_checkout_intent — called by an authenticated session
-- ---------------------------------------------------------------------------
create function public.create_billing_checkout_intent(p_price_id text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_token text;
  v_live integer;
begin
  if v_user_id is null then
    raise exception 'not_authenticated' using errcode = 'P0001';
  end if;

  -- The caller is the server, which resolves the price ID from its own
  -- allowlist; this check is the database refusing to store a value of the
  -- wrong shape, not a substitute for that allowlist.
  if p_price_id is null or p_price_id !~ '^pri_[a-z0-9]{20,40}$' then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  delete from private.billing_checkout_intents
   where user_id = v_user_id
     and consumed_at is null
     and expires_at <= clock_timestamp();

  select count(*) into v_live
    from private.billing_checkout_intents
   where user_id = v_user_id
     and consumed_at is null;

  if v_live >= private.billing_checkout_intent_limit() then
    raise exception 'checkout_intent_limit' using errcode = 'P0001';
  end if;

  -- 64 hex characters from two UUIDv4 draws: 256 bits of randomness from the
  -- same generator the rest of this schema relies on, with no extension
  -- dependency.
  v_token := replace(gen_random_uuid()::text, '-', '')
          || replace(gen_random_uuid()::text, '-', '');

  insert into private.billing_checkout_intents (token, user_id, paddle_price_id, expires_at)
  values (
    v_token,
    v_user_id,
    p_price_id,
    clock_timestamp() + private.billing_checkout_intent_ttl()
  );

  return v_token;
end;
$$;

revoke execute on function public.create_billing_checkout_intent(text)
  from public, anon, authenticated, service_role;
grant execute on function public.create_billing_checkout_intent(text) to authenticated;

-- ---------------------------------------------------------------------------
-- public.record_paddle_event — ledger-only events
-- ---------------------------------------------------------------------------
-- For verified events that carry no subscription state we need to apply
-- (transaction.completed, customer.*): they are recorded so a retry is a
-- no-op, and nothing else happens.
create function public.record_paddle_event(
  p_event_id text,
  p_event_type text,
  p_occurred_at timestamptz,
  p_subscription_id text default null
)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_inserted text;
begin
  if p_event_id is null or length(p_event_id) = 0
     or p_event_type is null or length(p_event_type) = 0
     or p_occurred_at is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  insert into private.paddle_webhook_events (event_id, event_type, occurred_at, paddle_subscription_id)
  values (p_event_id, p_event_type, p_occurred_at, p_subscription_id)
  on conflict (event_id) do nothing
  returning event_id into v_inserted;

  if v_inserted is null then
    return 'duplicate';
  end if;

  return 'recorded';
end;
$$;

revoke execute on function public.record_paddle_event(text, text, timestamptz, text)
  from public, anon, authenticated, service_role;
grant execute on function public.record_paddle_event(text, text, timestamptz, text) to service_role;

-- ---------------------------------------------------------------------------
-- public.apply_paddle_subscription_event — the only writer of billing state
-- ---------------------------------------------------------------------------
-- Returns one of:
--   'applied'          state was written
--   'duplicate'        this event_id was already processed; nothing done
--   'stale'            an older event than the stored state; nothing applied
--   'unresolved_user'  could not attribute the subscription to a user
--
-- 'unresolved_user' deliberately removes its own ledger row before returning,
-- so the caller can answer non-2xx and let Paddle retry. Dropping a paid
-- subscription that merely arrived before its binding would be the worse
-- failure; the route logs the case so it cannot pass unnoticed.
create function public.apply_paddle_subscription_event(
  p_event_id text,
  p_event_type text,
  p_occurred_at timestamptz,
  p_subscription_id text,
  p_customer_id text,
  p_status text,
  p_product_id text,
  p_price_id text,
  p_billing_interval text default null,
  p_current_period_start timestamptz default null,
  p_current_period_end timestamptz default null,
  p_canceled_at timestamptz default null,
  p_scheduled_change_action text default null,
  p_scheduled_change_effective_at timestamptz default null,
  p_intent_token text default null
)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_inserted text;
  v_user_id uuid;
  v_applied text;
begin
  if p_event_id is null or length(p_event_id) = 0
     or p_event_type is null or length(p_event_type) = 0
     or p_occurred_at is null
     or p_subscription_id is null
     or p_customer_id is null
     or p_status is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  -- Claim the event first: two concurrent deliveries of the same event_id
  -- cannot both proceed past this point.
  insert into private.paddle_webhook_events (event_id, event_type, occurred_at, paddle_subscription_id)
  values (p_event_id, p_event_type, p_occurred_at, p_subscription_id)
  on conflict (event_id) do nothing
  returning event_id into v_inserted;

  if v_inserted is null then
    return 'duplicate';
  end if;

  -- Resolve the owner, most specific binding first.
  if p_intent_token is not null then
    select user_id into v_user_id
      from private.billing_checkout_intents
     where token = p_intent_token
       and expires_at > clock_timestamp();

    if v_user_id is not null then
      update private.billing_checkout_intents
         set consumed_at = coalesce(consumed_at, clock_timestamp()),
             paddle_subscription_id = coalesce(paddle_subscription_id, p_subscription_id)
       where token = p_intent_token;
    end if;
  end if;

  if v_user_id is null then
    select user_id into v_user_id
      from public.billing_subscriptions
     where paddle_subscription_id = p_subscription_id;
  end if;

  if v_user_id is null then
    select user_id into v_user_id
      from public.billing_customers
     where paddle_customer_id = p_customer_id;
  end if;

  if v_user_id is null then
    delete from private.paddle_webhook_events where event_id = p_event_id;
    return 'unresolved_user';
  end if;

  -- paddle_customer_id is UNIQUE: one Paddle customer belongs to one user.
  -- Paddle reuses a customer record per email, so two application accounts
  -- sharing an email address can collide here. That is a data problem worth
  -- keeping the constraint for, but it must not abort the transaction and have
  -- Paddle retry the delivery for days — the subscription row below carries
  -- the owner regardless. So the collision is swallowed and the mapping is
  -- left as it stands.
  begin
    insert into public.billing_customers (user_id, paddle_customer_id)
    values (v_user_id, p_customer_id)
    on conflict (user_id) do update
       set paddle_customer_id = excluded.paddle_customer_id
     where public.billing_customers.paddle_customer_id <> excluded.paddle_customer_id;
  exception when unique_violation then
    null;
  end;

  insert into public.billing_subscriptions (
    paddle_subscription_id, user_id, paddle_customer_id, paddle_product_id, paddle_price_id,
    status, billing_interval, current_period_start, current_period_end, canceled_at,
    scheduled_change_action, scheduled_change_effective_at,
    last_event_id, last_event_type, last_event_occurred_at
  )
  values (
    p_subscription_id, v_user_id, p_customer_id, p_product_id, p_price_id,
    p_status, p_billing_interval, p_current_period_start, p_current_period_end, p_canceled_at,
    p_scheduled_change_action, p_scheduled_change_effective_at,
    p_event_id, p_event_type, p_occurred_at
  )
  on conflict (paddle_subscription_id) do update
     set user_id = excluded.user_id,
         paddle_customer_id = excluded.paddle_customer_id,
         paddle_product_id = excluded.paddle_product_id,
         paddle_price_id = excluded.paddle_price_id,
         status = excluded.status,
         billing_interval = excluded.billing_interval,
         current_period_start = excluded.current_period_start,
         current_period_end = excluded.current_period_end,
         canceled_at = excluded.canceled_at,
         scheduled_change_action = excluded.scheduled_change_action,
         scheduled_change_effective_at = excluded.scheduled_change_effective_at,
         last_event_id = excluded.last_event_id,
         last_event_type = excluded.last_event_type,
         last_event_occurred_at = excluded.last_event_occurred_at
   -- Ordering guard. `<=` rather than `<` so two events stamped at the same
   -- instant still converge instead of the first one winning arbitrarily.
   where public.billing_subscriptions.last_event_occurred_at <= excluded.last_event_occurred_at
  returning paddle_subscription_id into v_applied;

  if v_applied is null then
    -- The event was genuinely processed (it is in the ledger, and a retry must
    -- not reconsider it); it simply described an older state than we hold.
    return 'stale';
  end if;

  return 'applied';
end;
$$;

revoke execute on function public.apply_paddle_subscription_event(
  text, text, timestamptz, text, text, text, text, text, text,
  timestamptz, timestamptz, timestamptz, text, timestamptz, text
) from public, anon, authenticated, service_role;

grant execute on function public.apply_paddle_subscription_event(
  text, text, timestamptz, text, text, text, text, text, text,
  timestamptz, timestamptz, timestamptz, text, timestamptz, text
) to service_role;

-- ---------------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------------
alter table public.billing_customers enable row level security;
alter table public.billing_subscriptions enable row level security;

create policy "billing_customers_select_own"
on public.billing_customers
for select
to authenticated
using ((select auth.uid()) = user_id);

create policy "billing_subscriptions_select_own"
on public.billing_subscriptions
for select
to authenticated
using ((select auth.uid()) = user_id);

-- No INSERT / UPDATE / DELETE policy on either table, and none for anon.
-- Billing state is written only by apply_paddle_subscription_event.

-- ---------------------------------------------------------------------------
-- Table privileges
-- ---------------------------------------------------------------------------
revoke all on table public.billing_customers, public.billing_subscriptions from anon;
revoke all on table public.billing_customers, public.billing_subscriptions from authenticated;
grant select on table public.billing_customers, public.billing_subscriptions to authenticated;

-- service_role reaches these tables only through the definer functions above,
-- so direct writes (and reads) are revoked: a mistake in server code cannot
-- bypass the ordering and idempotency logic.
revoke all on table public.billing_customers, public.billing_subscriptions from service_role;
