-- Owner-approved commercial plan allowances (approved 2026-11-06).
--
-- These quantities are the only customer-facing allowance promise the product
-- makes, so the server owns them rather than a UI constant. Real Paddle price
-- and product identifiers are deliberately absent: they are not known yet and
-- must never be invented. An operator supplies them later to
-- private.configure_billing_plan_contract, which reads these rows — so the
-- identifiers are the only values a human types, and an approved allowance
-- cannot be mistyped into a contract.
--
-- Nothing here activates billing. private.billing_credit_settings.enabled
-- stays false and private.billing_credit_prices stays empty until a separate,
-- explicitly approved operator step inserts a contract.
--
-- Keyed by (plan, interval) on purpose. An annual right is whatever is
-- explicitly configured for the whole annual billing period; there is no
-- automatic 12x assumption. Only the approved monthly rows exist below, so
-- configuring an annual contract fails closed until an annual allowance is
-- approved in its own migration.
create table private.billing_plan_allowances (
 plan_key text not null check(plan_key in ('starter','pro')),
 billing_interval text not null check(billing_interval in ('month','year')),
 transcription_seconds_per_period integer not null
  check(transcription_seconds_per_period between 1 and 31536000),
 -- Already a single shared counter across AI Notes and AI Chat in
 -- private.reserve_billing_ai_usage, which is exactly the approved "combined"
 -- rule. No new AI accounting is introduced here.
 ai_jobs_per_period integer not null check(ai_jobs_per_period between 1 and 10000),
 -- The approved list price, recorded for the audit trail and for publishing.
 -- Paddle remains authoritative for what is actually charged; this value only
 -- has to agree with the configured Paddle price, and a test pins it.
 approved_amount_minor integer not null check(approved_amount_minor between 1 and 100000000),
 approved_currency text not null check(approved_currency = 'USD'),
 approved_on date not null,
 primary key (plan_key, billing_interval)
);
revoke all on private.billing_plan_allowances from public, anon, authenticated, service_role;

-- STARTER 10 USD/month: 300 transcription minutes and 20 combined AI
-- Notes/Chat operations per billing period.
-- PRO 30 USD/month: 900 transcription minutes and 100 combined operations.
insert into private.billing_plan_allowances values
 ('starter', 'month', 300 * 60, 20, 1000, 'USD', date '2026-11-06'),
 ('pro', 'month', 900 * 60, 100, 3000, 'USD', date '2026-11-06');

-- Published commercial allowances. Content-free: no customer identity, no
-- Paddle identifier and no provider cost. Readable before any contract exists,
-- so the pricing page publishes the approved figures instead of guessing them,
-- and an interval with no approved allowance is simply absent.
create function public.read_billing_plan_allowances() returns jsonb
language sql stable security definer set search_path = '' as $$
 select coalesce(jsonb_agg(jsonb_build_object(
   'plan', a.plan_key,
   'interval', a.billing_interval,
   'transcription_seconds_per_period', a.transcription_seconds_per_period,
   'ai_jobs_per_period', a.ai_jobs_per_period,
   'amount_minor', a.approved_amount_minor,
   'currency', a.approved_currency)
   order by a.approved_amount_minor, a.billing_interval), '[]'::jsonb)
 from private.billing_plan_allowances a
$$;
revoke all on function public.read_billing_plan_allowances() from public, service_role;
grant execute on function public.read_billing_plan_allowances() to anon, authenticated;

-- Approved operator step. Takes the real Paddle identifiers and writes the
-- contract from the approved allowance row. It never enables enforcement:
-- flipping private.billing_credit_settings.enabled stays a separate approved
-- action, so configuring a contract cannot start charging anyone by itself.
create function private.configure_billing_plan_contract(
 p_price_id text,
 p_product_id text,
 p_plan_key text,
 p_billing_interval text,
 p_contract_version text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare a private.billing_plan_allowances; per_job bigint; budget bigint;
begin
 select * into a from private.billing_plan_allowances
  where plan_key = p_plan_key and billing_interval = p_billing_interval;
 if not found then
   raise exception 'billing_allowance_unapproved' using errcode = 'P0001'; end if;
 -- private.billing_credit_prices blocks UPDATE and DELETE, so a second
 -- contract for one price could never be corrected. Refuse it by name instead
 -- of surfacing a primary key violation.
 if exists(select 1 from private.billing_credit_prices where price_id = p_price_id) then
   raise exception 'billing_contract_exists' using errcode = '42501'; end if;
 -- Worst case one AI job can reserve, taken from the AI platform's own hard
 -- caps rather than from today's model rates: attempt_cost_ceiling is refused
 -- outside 1..50000 micro-USD, max_attempts is capped at 3, and the reservation
 -- private.reserve_billing_ai_usage sees is ceiling * attempts. Budgeting the
 -- approved job count at that bound keeps the published operation count the
 -- only customer-facing AI limit whatever model policy is activated later,
 -- while still fencing period spend (3.00 USD Starter, 15.00 USD Pro).
 per_job := 50000 * 3;
 budget := a.ai_jobs_per_period::bigint * per_job;
 if budget < 1 or budget > 1000000000 then
   raise exception 'billing_budget_unrepresentable' using errcode = 'P0001'; end if;
 insert into private.billing_credit_prices(
   price_id, product_id, plan_key, billing_interval, seconds_per_period,
   ai_notes, ai_chat, contract_version, ai_jobs_per_period, ai_budget_micros_per_period)
 values(
   p_price_id, p_product_id, a.plan_key, a.billing_interval,
   a.transcription_seconds_per_period, true, true, p_contract_version,
   a.ai_jobs_per_period, budget);
 return jsonb_build_object(
   'plan', a.plan_key, 'interval', a.billing_interval,
   'seconds_per_period', a.transcription_seconds_per_period,
   'ai_jobs_per_period', a.ai_jobs_per_period,
   'ai_budget_micros_per_period', budget,
   'amount_minor', a.approved_amount_minor,
   'version', p_contract_version);
end $$;
revoke all on function private.configure_billing_plan_contract(text, text, text, text, text)
 from public, anon, authenticated, service_role;
