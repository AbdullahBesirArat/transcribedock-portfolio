-- Validate the original RPC contract before duplicate, unresolved-user, stale
-- and account-deletion early returns. Keep all existing locks and grants.
create or replace function public.apply_paddle_subscription_event(
 p_event_id text,p_event_type text,p_occurred_at timestamptz,p_subscription_id text,
 p_customer_id text,p_status text,p_product_id text,p_price_id text,
 p_billing_interval text default null,p_current_period_start timestamptz default null,
 p_current_period_end timestamptz default null,p_canceled_at timestamptz default null,
 p_scheduled_change_action text default null,p_scheduled_change_effective_at timestamptz default null,
 p_intent_token text default null,p_resource_updated_at timestamptz default null)
returns text language plpgsql security definer set search_path='' as $$
declare uid uuid; intent_owner uuid; customer_owner uuid; historic_owner uuid; historic_owners integer; intent_sub text; intent_price text;
 old public.billing_subscriptions; result text; version timestamptz;
begin
 if p_event_id is null or length(p_event_id)=0
    or p_event_type is null or length(p_event_type)=0
    or p_subscription_id is null or p_customer_id is null or p_status is null
    or p_occurred_at is null then raise exception 'invalid_request' using errcode='P0001'; end if;
 perform pg_advisory_xact_lock(hashtextextended('billing-customer:'||p_customer_id,0));
 perform pg_advisory_xact_lock(hashtextextended('billing-subscription:'||p_subscription_id,0));
 -- Early duplicate is only an optimization; the base writer still owns the
 -- atomic event PK claim after the user lock.
 if exists(select 1 from private.paddle_webhook_events where event_id=p_event_id) then return 'duplicate'; end if;
 select * into old from public.billing_subscriptions where paddle_subscription_id=p_subscription_id;
 if p_intent_token is not null then
   select user_id,paddle_subscription_id,paddle_price_id into intent_owner,intent_sub,intent_price
    from private.billing_checkout_intents where token=p_intent_token
      and (expires_at>clock_timestamp() or paddle_subscription_id=p_subscription_id);
 end if;
 select user_id into customer_owner from public.billing_customers where paddle_customer_id=p_customer_id;
 select count(distinct user_id),min(user_id::text)::uuid into historic_owners,historic_owner
   from public.billing_subscriptions where paddle_customer_id=p_customer_id;
 if historic_owners>1 or (customer_owner is not null and historic_owner is not null and customer_owner<>historic_owner) then
   raise exception 'billing_binding_conflict' using errcode='P0001'; end if;
 customer_owner:=coalesce(customer_owner,historic_owner);
 uid:=coalesce(old.user_id,intent_owner,customer_owner);
 if uid is null then return 'unresolved_user'; end if;
 -- Profile first, matching the existing account-billing fence. No job lock
 -- is ever acquired after the shared paid-state mutex.
 perform 1 from public.profiles where id=uid for update;
 if not found then return 'unresolved_user'; end if;
 perform private.lock_billing_user(uid);
 if exists(select 1 from public.account_deletion_requests where user_id=uid) then
   perform public.record_paddle_event(p_event_id,p_event_type,p_occurred_at,p_subscription_id);
   return 'account_unavailable';
 end if;
 if exists(select 1 from private.paddle_webhook_events where event_id=p_event_id) then return 'duplicate'; end if;
 select * into old from public.billing_subscriptions where paddle_subscription_id=p_subscription_id for update;
 if (old.user_id is not null and old.user_id<>uid)
   or (intent_owner is not null and intent_owner<>uid)
   or (customer_owner is not null and customer_owner<>uid)
   or (intent_sub is not null and intent_sub<>p_subscription_id)
   or (old.user_id is null and intent_owner is not null and intent_price<>p_price_id)
   or (old.user_id is not null and old.paddle_customer_id<>p_customer_id) then
   raise exception 'billing_binding_conflict' using errcode='P0001';
 end if;
 version:=coalesce(p_resource_updated_at,p_occurred_at);
 if old.user_id is not null then
   if version<coalesce(old.resource_updated_at,old.last_event_occurred_at)
      or p_occurred_at<old.last_event_occurred_at then
     perform public.record_paddle_event(p_event_id,p_event_type,p_occurred_at,p_subscription_id);return 'stale';
   end if;
   if version=coalesce(old.resource_updated_at,old.last_event_occurred_at) then
     perform public.record_paddle_event(p_event_id,p_event_type,p_occurred_at,p_subscription_id);
     if (old.status,old.paddle_product_id,old.paddle_price_id,old.billing_interval,
         old.current_period_start,old.current_period_end,old.canceled_at,
         old.scheduled_change_action,old.scheduled_change_effective_at)
        is distinct from (p_status,p_product_id,p_price_id,p_billing_interval,
         p_current_period_start,p_current_period_end,p_canceled_at,
         p_scheduled_change_action,p_scheduled_change_effective_at) then
       update public.billing_subscriptions set entitlement_conflict=true where paddle_subscription_id=p_subscription_id;
       return 'conflict';
     end if;
     return 'stale';
   end if;
 end if;
 result:=private.apply_paddle_subscription_event_base(p_event_id,p_event_type,p_occurred_at,p_subscription_id,
   p_customer_id,p_status,p_product_id,p_price_id,p_billing_interval,p_current_period_start,p_current_period_end,
   p_canceled_at,p_scheduled_change_action,p_scheduled_change_effective_at,p_intent_token);
 if result='applied' then
   update public.billing_subscriptions set resource_updated_at=version,entitlement_conflict=false
    where paddle_subscription_id=p_subscription_id;
 end if;
 return result;
end $$;

