-- Paid rights are independent of provider expense and S18-B abuse ceilings.
-- Default OFF, no real catalog IDs or commercial allowances are invented.
create table private.billing_credit_settings (
 singleton boolean primary key default true check(singleton),
 enabled boolean not null default false
);
insert into private.billing_credit_settings default values;
create table private.billing_credit_prices (
 price_id text primary key check(price_id ~ '^pri_[a-z0-9]{20,40}$'),
 product_id text not null check(product_id ~ '^pro_[a-z0-9]{20,40}$'),
 plan_key text not null check(plan_key in ('starter','pro')),
 billing_interval text not null check(billing_interval in ('month','year')),
 seconds_per_period integer not null check(seconds_per_period between 1 and 31536000),
 ai_notes boolean not null default false,
 ai_chat boolean not null default false,
 contract_version text not null check(length(contract_version) between 1 and 100),
 ai_jobs_per_period integer not null default 0 check(ai_jobs_per_period between 0 and 10000),
 ai_budget_micros_per_period bigint not null default 0 check(ai_budget_micros_per_period between 0 and 1000000000),
 check ((not ai_notes and not ai_chat) or (ai_jobs_per_period>0 and ai_budget_micros_per_period>0))
);
-- A bucket is a provider billing period, not a provider HTTP attempt. Plan
-- changes within it replace the ceiling, never refill spent/held credits.
create table private.billing_credit_periods (
 id uuid primary key default gen_random_uuid(),
 user_id uuid not null references auth.users(id) on delete cascade,
 subscription_id text not null,
 period_start timestamptz not null,
 period_end timestamptz not null check(period_end>period_start),
 unique(user_id,subscription_id,period_start)
);
create table private.billing_job_credits (
 job_id uuid primary key references public.transcription_jobs(id) on delete cascade,
 user_id uuid not null references auth.users(id) on delete cascade,
 period_id uuid not null references private.billing_credit_periods(id) on delete cascade,
 seconds integer not null check(seconds between 1 and 43200),
 state text not null check(state in ('RESERVED','CONSUMED','RELEASED')),
 contract_version text not null,
 updated_at timestamptz not null default now()
);
create index billing_job_credits_period on private.billing_job_credits(period_id,state);
create table private.billing_credit_events (
 id bigint generated always as identity primary key,
 job_id uuid not null,
 user_id uuid references auth.users(id) on delete set null,
 period_id uuid not null,
 seconds integer not null,
 state text not null check(state in ('RESERVED','CONSUMED','RELEASED')),
 contract_version text not null,
 created_at timestamptz not null default now()
);
create table private.billing_portal_usage (
 user_id uuid primary key references auth.users(id) on delete cascade,
 requested_at timestamptz not null
);
-- Financial/usage record survives deleting an AI result/conversation. Removing
-- content must not refill consumed customer quota or erase incurred spend.
create table private.billing_ai_usage (
 job_id uuid primary key,
 user_id uuid references auth.users(id) on delete set null,
 subscription_id text not null,
 period_start timestamptz not null,
 reserved_micros bigint not null check(reserved_micros>=0),
 remaining_micros bigint not null check(remaining_micros>=0),
 spent_micros bigint not null check(spent_micros>=0),
 customer_state text not null check(customer_state in ('RESERVED','CONSUMED','RELEASED')),
 check(remaining_micros+spent_micros<=reserved_micros)
);
create index billing_ai_usage_period on private.billing_ai_usage(user_id,subscription_id,period_start);

-- Do not take auth.users row locks from a child job trigger: Auth erasure
-- cascades parent->child. Existing account/billing fences lock profiles first.
-- A separate reentrant transaction mutex serializes paid state without adding
-- an auth-parent/job-child or mutex/profile lock inversion.
create function private.lock_billing_user(p_user uuid) returns void
language sql volatile set search_path='' as $$
 select pg_advisory_xact_lock(hashtextextended('billing-user:'||p_user::text,0))
$$;

alter table public.billing_subscriptions add column resource_updated_at timestamptz;
alter table public.billing_subscriptions add column entitlement_conflict boolean not null default false;

-- Reuse the original mirror writer behind a stricter serialized boundary.
alter function public.apply_paddle_subscription_event(text,text,timestamptz,text,text,text,text,text,text,timestamptz,timestamptz,timestamptz,text,timestamptz,text) set schema private;
alter function private.apply_paddle_subscription_event(text,text,timestamptz,text,text,text,text,text,text,timestamptz,timestamptz,timestamptz,text,timestamptz,text) rename to apply_paddle_subscription_event_base;
revoke all on function private.apply_paddle_subscription_event_base(text,text,timestamptz,text,text,text,text,text,text,timestamptz,timestamptz,timestamptz,text,timestamptz,text) from public,anon,authenticated,service_role;

create function public.apply_paddle_subscription_event(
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
 if p_occurred_at is null then raise exception 'invalid_request' using errcode='P0001'; end if;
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

create function private.billing_account_eligible(p_user uuid) returns boolean
language sql stable security definer set search_path='' as $$
 select exists(select 1 from auth.users where id=p_user and email_confirmed_at is not null
   and (banned_until is null or banned_until<=now()))
   and exists(select 1 from public.profiles where id=p_user)
   and not exists(select 1 from public.account_deletion_requests where user_id=p_user)
$$;

create function private.resolve_billing_entitlement(p_user uuid) returns jsonb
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

create function private.reserve_billing_job_credit(p_job uuid) returns void
language plpgsql security definer set search_path='' as $$
declare j public.transcription_jobs; c private.billing_job_credits; e jsonb; pid uuid;
 duration integer; used bigint; enabled boolean;
begin
 select s.enabled into enabled from private.billing_credit_settings s where singleton;
 if enabled=false then return; end if;
 if enabled is null then raise exception 'usage_unavailable' using errcode='P0001'; end if;
 select * into j from public.transcription_jobs where id=p_job for update;
 perform private.lock_billing_user(j.user_id);
 if not private.billing_account_eligible(j.user_id) then
   raise exception 'usage_unavailable' using errcode='P0001'; end if;
 select * into c from private.billing_job_credits where job_id=p_job for update;
 select ceil(a.duration_ms::numeric/1000) into duration from public.media_assets a where a.job_id=p_job;
 if duration is null or duration not between 1 and 43200 then raise exception 'media_not_probed' using errcode='P0001'; end if;
 if c.job_id is not null and c.state in ('RESERVED','CONSUMED') then
   if c.seconds<>duration then raise exception 'billing_duration_changed' using errcode='P0001'; end if;
   return;
 end if;
 e:=private.resolve_billing_entitlement(j.user_id);
 if not (e->>'eligible')::boolean then raise exception 'usage_unavailable' using errcode='P0001'; end if;
 insert into private.billing_credit_periods(user_id,subscription_id,period_start,period_end)
 values(j.user_id,e->>'subscription_id',(e->>'period_start')::timestamptz,(e->>'period_end')::timestamptz)
 on conflict(user_id,subscription_id,period_start) do update set period_end=excluded.period_end
 returning id into pid;
 select coalesce(sum(seconds),0) into used from private.billing_job_credits where period_id=pid and state<>'RELEASED';
 if used+duration>(e->>'seconds')::integer then raise exception 'usage_limit' using errcode='P0001'; end if;
 insert into private.billing_job_credits(job_id,user_id,period_id,seconds,state,contract_version)
 values(p_job,j.user_id,pid,duration,'RESERVED',e->>'version')
 on conflict(job_id) do update set period_id=excluded.period_id,seconds=excluded.seconds,state='RESERVED',
   contract_version=excluded.contract_version,updated_at=now();
end $$;

create function private.billing_credit_transition() returns trigger
language plpgsql security definer set search_path='' as $$
declare uid uuid;
begin
 if new.status in ('TRANSCRIBING','FINALIZING','COMPLETED') then
   perform private.reserve_billing_job_credit(new.id);
 end if;
 if new.status in ('COMPLETED','FAILED','FAILED_RETRYABLE') then
   select user_id into uid from private.billing_job_credits where job_id=new.id;
   if uid is not null then
     perform private.lock_billing_user(uid);
     if new.status='COMPLETED' and not exists(select 1 from public.transcripts where job_id=new.id) then
       raise exception 'invalid_transcript' using errcode='P0001'; end if;
     update private.billing_job_credits set state=case when new.status='COMPLETED' then 'CONSUMED' else 'RELEASED' end,
       updated_at=now() where job_id=new.id and state='RESERVED';
   end if;
 end if;
 return null;
end $$;
-- AFTER sees the actual job state, and a raised error rolls back the entire
-- existing transition/finalize transaction, including transcript rows.
create trigger billing_credit_job_transition after update of status on public.transcription_jobs
 for each row when(old.status is distinct from new.status) execute function private.billing_credit_transition();

create function private.billing_credit_provider_admission() returns trigger
language plpgsql security definer set search_path='' as $$
declare jid uuid;
begin
 if tg_table_name='transcription_cost_sends' then jid:=new.job_id;
 else
   select j.id into jid from public.transcription_jobs j join public.job_attempts a on a.job_id=j.id
    where a.id=new.job_attempt_id and j.status='TRANSCRIBING';
 end if;
 if jid is not null then perform private.reserve_billing_job_credit(jid); end if;
 return new;
end $$;
create trigger billing_credit_before_provider before insert on private.job_attempt_provider_requests
 for each row execute function private.billing_credit_provider_admission();
-- Also covers a previously-open logical request after a worker/config change.
-- Sprint 1 remains immutable; its per-send durable authorization gets this
-- additional atomic paid-credit fence before any physical HTTP request.
create trigger billing_credit_before_physical_send before insert on private.transcription_cost_sends
 for each row execute function private.billing_credit_provider_admission();

create function private.billing_credit_audit() returns trigger
language plpgsql security definer set search_path='' as $$
begin
 insert into private.billing_credit_events(job_id,user_id,period_id,seconds,state,contract_version)
 values(new.job_id,new.user_id,new.period_id,new.seconds,new.state,new.contract_version);
 return null;
end $$;
create trigger billing_credit_record after insert or update on private.billing_job_credits
 for each row execute function private.billing_credit_audit();

create function private.billing_credit_guard() returns trigger
language plpgsql set search_path='' as $$
begin
 if tg_table_name='billing_credit_prices' then raise exception 'billing_credit_immutable' using errcode='42501'; end if;
 if tg_table_name='billing_credit_events' then
   -- Keep content-free audit totals after the existing account erasure saga.
   if tg_op='UPDATE' and pg_trigger_depth()>1 and new.user_id is null
      and not exists(select 1 from auth.users where id=old.user_id)
      and (to_jsonb(new)-'user_id')=(to_jsonb(old)-'user_id') then return new; end if;
   raise exception 'billing_credit_immutable' using errcode='42501';
 end if;
 if tg_op='DELETE' then
   if pg_trigger_depth()>1
      and (not exists(select 1 from auth.users where id=old.user_id)
           or not exists(select 1 from public.transcription_jobs where id=old.job_id))
      and exists(select 1 from public.account_deletion_requests where user_id=old.user_id and state='FINALIZING_AUTH') then return old; end if;
   raise exception 'billing_credit_immutable' using errcode='42501';
 end if;
 if (new.job_id,new.user_id) is distinct from (old.job_id,old.user_id)
    or not ((old.state='RESERVED' and new.state in ('CONSUMED','RELEASED')
       and (new.period_id,new.seconds,new.contract_version)=(old.period_id,old.seconds,old.contract_version))
     or (old.state='RELEASED' and new.state='RESERVED')) then
   raise exception 'billing_credit_immutable' using errcode='42501'; end if;
 return new;
end $$;
create trigger billing_credit_price_immutable before update or delete on private.billing_credit_prices
 for each row execute function private.billing_credit_guard();
create trigger billing_credit_event_immutable before update or delete on private.billing_credit_events
 for each row execute function private.billing_credit_guard();
create trigger billing_credit_state_guard before update or delete on private.billing_job_credits
 for each row execute function private.billing_credit_guard();

create function private.billing_credit_job_admission() returns trigger
language plpgsql security definer set search_path='' as $$
declare enabled boolean; e jsonb;
begin
 select s.enabled into enabled from private.billing_credit_settings s where singleton;
 if enabled=false then return new; end if;
 if enabled is null then raise exception 'usage_unavailable' using errcode='P0001'; end if;
 -- Eligibility only; the existing INSERT fences later lock S18-B settings.
 -- Taking the paid mutex here would invert settings->mutex in provider open.
 -- Actual measured credit reservation at execution is serialized separately.
 e:=private.resolve_billing_entitlement(new.user_id);
 if not (e->>'eligible')::boolean then raise exception 'billing_subscription_required' using errcode='P0001'; end if;
 return new;
end $$;
create trigger billing_credit_job_admission before insert on public.transcription_jobs
 for each row execute function private.billing_credit_job_admission();

create function private.require_billing_ai_right(p_user uuid,p_task text) returns void
language plpgsql security definer set search_path='' as $$
declare enabled boolean; e jsonb;
begin
 select s.enabled into enabled from private.billing_credit_settings s where singleton;
 if enabled=false then return; end if;
 perform private.lock_billing_user(p_user);
 e:=private.resolve_billing_entitlement(p_user);
 if enabled is null or not coalesce((e->>'eligible')::boolean,false)
   or not coalesce((e->>case when p_task='ai_chat' then 'ai_chat'
      when p_task in ('ai_notes','evidence_extract') then 'ai_notes' else 'unsupported' end)::boolean,false) then
   raise exception 'ai_quota_limit' using errcode='P0001'; end if;
end $$;
create function private.billing_ai_admission() returns trigger
language plpgsql security definer set search_path='' as $$
declare u uuid; task text;
begin
 if tg_table_name='ai_jobs' then
   perform private.require_billing_ai_right(new.user_id,new.task);
   perform private.reserve_billing_ai_usage(new.id,new.user_id,new.reserved_remaining,new.spent_micro_usd);
 elsif new.dispatched then
   if tg_op='INSERT' or not old.dispatched then
     select j.user_id,j.task into u,task from public.ai_jobs j where id=new.job_id;
     begin
       perform private.require_billing_ai_right(u,task);
       perform private.reserve_billing_ai_usage(j.id,j.user_id,j.reserved_remaining,j.spent_micro_usd)
         from public.ai_jobs j where j.id=new.job_id;
     exception when raise_exception then
       -- Existing open_ai_dispatch returns false when this UPDATE touches no
       -- row. A legal paid-right refusal must never look like a paid send.
       if sqlerrm='ai_quota_limit' then return null; end if;
       raise;
     end;
   end if;
 end if;
 return new;
end $$;
create function private.reserve_billing_ai_usage(p_job uuid,p_user uuid,p_remaining bigint,p_spent bigint) returns void
language plpgsql security definer set search_path='' as $$
declare e jsonb; used bigint; jobs bigint; enabled boolean;
begin
 select s.enabled into enabled from private.billing_credit_settings s where singleton;
 if enabled=false then return; end if;
 if enabled is null then raise exception 'ai_quota_limit' using errcode='P0001'; end if;
 perform private.lock_billing_user(p_user);
 if exists(select 1 from private.billing_ai_usage where job_id=p_job) then return; end if;
 e:=private.resolve_billing_entitlement(p_user);
 if not coalesce((e->>'eligible')::boolean,false) or p_remaining is null or p_spent is null
    or p_remaining<0 or p_spent<0 or p_remaining+p_spent=0 then raise exception 'ai_quota_limit' using errcode='P0001'; end if;
 select coalesce(sum(remaining_micros+spent_micros),0),count(*) filter(where customer_state<>'RELEASED')
   into used,jobs from private.billing_ai_usage where user_id=p_user
    and subscription_id=e->>'subscription_id' and period_start=(e->>'period_start')::timestamptz;
 if jobs+1>(e->>'ai_jobs')::integer or used+p_remaining+p_spent>(e->>'ai_budget')::bigint then
   raise exception 'ai_quota_limit' using errcode='P0001'; end if;
 insert into private.billing_ai_usage values(p_job,p_user,e->>'subscription_id',(e->>'period_start')::timestamptz,
   p_remaining+p_spent,p_remaining,p_spent,'RESERVED');
end $$;
create function private.settle_billing_ai_usage() returns trigger
language plpgsql security definer set search_path='' as $$
begin
 -- Existing AI code owns token-cost arithmetic and conservative UNKNOWN cost.
 -- This trigger mirrors its bounded result, never accepts a browser amount.
 if tg_op='DELETE' then
   update private.billing_ai_usage set customer_state='RELEASED' where job_id=old.id and customer_state='RESERVED';
   return old;
 end if;
 perform private.lock_billing_user(new.user_id);
 update private.billing_ai_usage set remaining_micros=new.reserved_remaining,spent_micros=new.spent_micro_usd,
   customer_state=case when new.status='SUCCEEDED' then 'CONSUMED'
      when new.status in ('FAILED','CANCELLED','STALE') then 'RELEASED' else 'RESERVED' end where job_id=new.id;
 return new;
end $$;
create trigger billing_ai_usage_settle after update of status,reserved_remaining,spent_micro_usd on public.ai_jobs
 for each row execute function private.settle_billing_ai_usage();
create trigger billing_ai_usage_retain before delete on public.ai_jobs
 for each row execute function private.settle_billing_ai_usage();
-- Existing feature gates, consent, revision fences and AI spend quotas still
-- apply. Recheck rights at actual dispatch after all existing AI locks; do not
-- introduce an auth->profile/job lock inversion in the worker's RPC wrapper.
create trigger billing_ai_enqueue before insert on public.ai_jobs
 for each row execute function private.billing_ai_admission();
create trigger billing_ai_dispatch before insert or update of dispatched on private.ai_leases
 for each row execute function private.billing_ai_admission();

create function public.billing_credit_status() returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare uid uuid:=auth.uid(); e jsonb; enabled boolean; held bigint; spent bigint; ai_used bigint;
begin
 if uid is null then raise exception 'not_authenticated' using errcode='P0001'; end if;
 select s.enabled into enabled from private.billing_credit_settings s where singleton;
 if enabled is null then return jsonb_build_object('available',false); end if;
 if not enabled then return jsonb_build_object('available',true,'enforced',false); end if;
 e:=private.resolve_billing_entitlement(uid);
 if not (e->>'eligible')::boolean then
   return jsonb_build_object('available',true,'enforced',true,'eligible',false,'reason',e->>'reason'); end if;
 select coalesce(sum(c.seconds) filter(where c.state='RESERVED'),0),
        coalesce(sum(c.seconds) filter(where c.state='CONSUMED'),0) into held,spent
  from private.billing_job_credits c join private.billing_credit_periods p on p.id=c.period_id
  where p.user_id=uid and p.subscription_id=e->>'subscription_id' and p.period_start=(e->>'period_start')::timestamptz;
 select count(*) into ai_used from private.billing_ai_usage where user_id=uid
   and subscription_id=e->>'subscription_id' and period_start=(e->>'period_start')::timestamptz and customer_state<>'RELEASED';
 return jsonb_build_object('available',true,'enforced',true,'eligible',true,'plan',e->>'plan',
   'period_end',e->>'period_end','allowance_seconds',(e->>'seconds')::integer,
   'reserved_seconds',held,'consumed_seconds',spent,
   'remaining_seconds',greatest(0,(e->>'seconds')::bigint-held-spent),
   'ai_notes',(e->>'ai_notes')::boolean,'ai_chat',(e->>'ai_chat')::boolean,
   'ai_jobs_per_period',(e->>'ai_jobs')::integer,'ai_jobs_remaining',greatest(0,(e->>'ai_jobs')::bigint-ai_used));
end $$;

-- Published commercial contract: no customer identity or private provider cost.
create function public.read_billing_plan_contract(p_price_id text) returns jsonb
language sql stable security definer set search_path='' as $$
 select coalesce((select jsonb_build_object('available',true,'plan',p.plan_key,
   'interval',p.billing_interval,'seconds_per_period',p.seconds_per_period,
   'ai_notes',p.ai_notes,'ai_chat',p.ai_chat,'version',p.contract_version,'ai_jobs_per_period',p.ai_jobs_per_period)
   from private.billing_credit_prices p where p.price_id=p_price_id
     and exists(select 1 from private.billing_credit_settings where enabled)),
   jsonb_build_object('available',false))
$$;

alter function public.create_billing_checkout_intent(text) set schema private;
alter function private.create_billing_checkout_intent(text) rename to create_billing_checkout_intent_base;
revoke all on function private.create_billing_checkout_intent_base(text) from public,anon,authenticated,service_role;
create function public.create_billing_checkout_intent(p_price_id text) returns text
language plpgsql security definer set search_path='' as $$
declare uid uuid:=auth.uid(); enabled boolean;
begin
 if uid is null then raise exception 'not_authenticated' using errcode='P0001'; end if;
 perform 1 from public.profiles where id=uid for update;
 perform private.lock_billing_user(uid);
 if not private.billing_account_eligible(uid) then
   raise exception 'billing_unavailable' using errcode='P0001'; end if;
 select s.enabled into enabled from private.billing_credit_settings s where singleton;
 if enabled is null then raise exception 'billing_unavailable' using errcode='P0001'; end if;
 if enabled then
   if not exists(select 1 from private.billing_credit_prices where price_id=p_price_id) then
     raise exception 'invalid_plan' using errcode='P0001'; end if;
   if exists(select 1 from public.billing_subscriptions where user_id=uid and status<>'canceled') then
     raise exception 'billing_subscription_exists' using errcode='P0001'; end if;
 end if;
 return private.create_billing_checkout_intent_base(p_price_id);
end $$;

-- Session-scoped, rate-limited portal identity. The browser never supplies a
-- customer ID and the API credential remains in the server action.
create function public.claim_billing_portal_session() returns jsonb
language plpgsql security definer set search_path='' as $$
declare uid uuid:=auth.uid(); customer text; last_at timestamptz;
begin
 if uid is null then raise exception 'not_authenticated' using errcode='P0001'; end if;
 perform private.lock_billing_user(uid);
 if not private.billing_account_eligible(uid) then
   return jsonb_build_object('allowed',false); end if;
 select paddle_customer_id into customer from public.billing_customers where user_id=uid;
 if customer is null then return jsonb_build_object('allowed',false); end if;
 if exists(select 1 from public.billing_subscriptions where paddle_customer_id=customer and user_id<>uid) then
   return jsonb_build_object('allowed',false); end if;
 select requested_at into last_at from private.billing_portal_usage where user_id=uid;
 if last_at>clock_timestamp()-interval '30 seconds' then return jsonb_build_object('allowed',false); end if;
 insert into private.billing_portal_usage values(uid,clock_timestamp())
 on conflict(user_id) do update set requested_at=excluded.requested_at;
 return jsonb_build_object('allowed',true,'customer_id',customer);
end $$;

alter table private.billing_credit_settings enable row level security;
alter table private.billing_credit_prices enable row level security;
alter table private.billing_credit_periods enable row level security;
alter table private.billing_job_credits enable row level security;
alter table private.billing_credit_events enable row level security;
alter table private.billing_portal_usage enable row level security;
alter table private.billing_ai_usage enable row level security;
revoke all on private.billing_credit_settings,private.billing_credit_prices,private.billing_credit_periods,
 private.billing_job_credits,private.billing_credit_events from public,anon,authenticated,service_role;
revoke all on private.billing_portal_usage from public,anon,authenticated,service_role;
revoke all on private.billing_ai_usage from public,anon,authenticated,service_role;
revoke all on function private.lock_billing_user(uuid),private.billing_account_eligible(uuid),private.resolve_billing_entitlement(uuid),private.reserve_billing_job_credit(uuid),
 private.billing_credit_transition(),private.billing_credit_provider_admission(),private.billing_credit_audit()
 ,private.billing_credit_guard(),private.billing_credit_job_admission(),private.require_billing_ai_right(uuid,text),private.billing_ai_admission()
 ,private.reserve_billing_ai_usage(uuid,uuid,bigint,bigint),private.settle_billing_ai_usage()
 from public,anon,authenticated,service_role;
revoke all on function public.billing_credit_status() from public,anon,service_role;
grant execute on function public.billing_credit_status() to authenticated;
revoke all on function public.claim_billing_portal_session() from public,anon,service_role;
grant execute on function public.claim_billing_portal_session() to authenticated;
revoke all on function public.read_billing_plan_contract(text) from public,service_role;
grant execute on function public.read_billing_plan_contract(text) to anon,authenticated;
revoke all on function public.create_billing_checkout_intent(text) from public,anon,service_role;
grant execute on function public.create_billing_checkout_intent(text) to authenticated;
revoke all on function public.apply_paddle_subscription_event(text,text,timestamptz,text,text,text,text,text,text,timestamptz,timestamptz,timestamptz,text,timestamptz,text,timestamptz) from public,anon,authenticated;
grant execute on function public.apply_paddle_subscription_event(text,text,timestamptz,text,text,text,text,text,text,timestamptz,timestamptz,timestamptz,text,timestamptz,text,timestamptz) to service_role;
