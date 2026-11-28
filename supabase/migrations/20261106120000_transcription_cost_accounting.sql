-- Sprint 1: provider expense, never customer billing or transcription quota.
-- No historical rows are rewritten. Unknown/legacy sends are not zero-cost.
create table private.transcription_cost_prices (
  version text primary key check (length(version) between 1 and 100),
  provider text not null,
  model text not null,
  currency text not null default 'USD' check (currency = 'USD'),
  micros_per_minute bigint not null check (micros_per_minute between 1 and 1000000000),
  source_url text not null check (source_url like 'https://%'),
  verified_at timestamptz not null,
  valid_from timestamptz not null,
  valid_until timestamptz not null check (valid_until > valid_from)
);
insert into private.transcription_cost_prices values
 ('openai-whisper-1-20261106','openai','whisper-1','USD',6000,
  'https://developers.openai.com/api/docs/models/whisper-1',
  '2026-11-06 UTC','2026-11-06 UTC','2027-02-26 UTC');

create table private.transcription_cost_settings (
  singleton boolean primary key default true check (singleton),
  max_job_micros bigint not null default 10000000 check (max_job_micros between 1 and 1000000000000),
  max_user_day_micros bigint not null default 25000000 check (max_user_day_micros between 1 and 1000000000000),
  max_global_day_micros bigint not null default 100000000 check (max_global_day_micros between 1 and 1000000000000)
);
insert into private.transcription_cost_settings default values;

create table private.transcription_cost_sends (
  id uuid primary key default gen_random_uuid(),
  provider_request_id uuid not null references private.job_attempt_provider_requests(id) on delete cascade,
  job_attempt_id uuid not null references public.job_attempts(id) on delete cascade,
  job_id uuid not null references public.transcription_jobs(id) on delete cascade,
  user_id uuid not null,
  send_index integer not null check (send_index between 0 and 10),
  price_version text not null references private.transcription_cost_prices(version),
  audio_ms integer not null check (audio_ms between 1 and 43200000),
  estimated_micros bigint not null check (estimated_micros >= 0),
  reserved_micros bigint not null check (reserved_micros >= estimated_micros),
  budget_micros bigint not null check (budget_micros >= 0),
  day_utc date not null default (now() at time zone 'UTC')::date,
  created_at timestamptz not null default now(),
  outcome text not null default 'RESERVED' check (outcome in ('RESERVED','SUCCEEDED','REFUSED','UNCERTAIN','NOT_SENT')),
  reported_audio_ms integer check (reported_audio_ms between 0 and 43200000),
  usage_state text not null default 'MISSING' check (usage_state in ('MISSING','INVALID','VALID','MISMATCH')),
  usage_cost_estimate_micros bigint check (usage_cost_estimate_micros >= 0),
  http_status integer check (http_status between 100 and 599),
  external_request_id text check (external_request_id ~ '^[A-Za-z0-9_-]{1,128}$'),
  ended_at timestamptz,
  unique (provider_request_id,send_index),
  check ((outcome='RESERVED') = (ended_at is null))
);
create index transcription_cost_sends_job on private.transcription_cost_sends(job_id);
create index transcription_cost_sends_day on private.transcription_cost_sends(day_utc,user_id);
create index transcription_cost_sends_attempt on private.transcription_cost_sends(job_attempt_id);

-- Only an operator with independent provider billing evidence can populate this.
-- Numeric usage or a worker's claim is not invoice reconciliation.
create table private.transcription_cost_invoice (
  send_id uuid primary key references private.transcription_cost_sends(id) on delete cascade,
  actual_usd_micros bigint not null check (actual_usd_micros between 0 and 1000000000000),
  evidence_sha256 text not null check (evidence_sha256 ~ '^[0-9a-f]{64}$'),
  recorded_at timestamptz not null default now()
);
create view private.transcription_cost_budget as
 select s.job_id,s.user_id,s.day_utc,
   greatest(s.budget_micros,coalesce(i.actual_usd_micros,0)) as committed_micros
 from private.transcription_cost_sends s left join private.transcription_cost_invoice i on i.send_id=s.id;

alter table public.job_attempts add column provider_actual_cost_micros bigint
  check (provider_actual_cost_micros >= 0);

create function private.guard_cost_immutable() returns trigger
language plpgsql set search_path='' as $$
begin
  -- Only invoice children of an already-authorized account-erasure cascade.
  -- Prices remain immutable; an operator cannot directly delete invoice rows.
  if tg_op='DELETE' and tg_table_name='transcription_cost_invoice' and pg_trigger_depth()>1 then
    if not exists(select 1 from private.transcription_cost_sends where id=old.send_id) then return old; end if;
  end if;
  raise exception 'cost_record_immutable' using errcode='42501';
end $$;
create trigger cost_price_immutable before update or delete on private.transcription_cost_prices
 for each row execute function private.guard_cost_immutable();
create trigger cost_invoice_immutable before update or delete on private.transcription_cost_invoice
 for each row execute function private.guard_cost_immutable();

create function private.guard_cost_send() returns trigger
language plpgsql set search_path='' as $$
begin
  if tg_op='DELETE' then
    -- Match the existing account-finalization contract, never ordinary deletion.
    if pg_trigger_depth()>1
       and not exists(select 1 from public.transcription_jobs where id=old.job_id)
       and exists(select 1 from public.account_deletion_requests where user_id=old.user_id and state='FINALIZING_AUTH') then
      return old;
    end if;
    raise exception 'cost_record_immutable' using errcode='42501';
  end if;
  if old.outcome<>'RESERVED' or new.outcome='RESERVED' or (to_jsonb(new)-array['outcome','reported_audio_ms','usage_state',
       'usage_cost_estimate_micros','http_status','external_request_id','ended_at','budget_micros'])
     is distinct from (to_jsonb(old)-array['outcome','reported_audio_ms','usage_state',
       'usage_cost_estimate_micros','http_status','external_request_id','ended_at','budget_micros']) then
    raise exception 'cost_record_immutable' using errcode='42501';
  end if;
  return new;
end $$;
create trigger cost_send_guard before update or delete on private.transcription_cost_sends
 for each row execute function private.guard_cost_send();

create function private.transcription_cost_totals(p_attempt uuid)
returns table(estimate bigint,actual bigint,basis text)
language plpgsql security definer set search_path='' as $$
declare v_est bigint; v_actual bigint; v_unpriced boolean; v_uncertain boolean;
begin
  -- A logical request without metering may be an old worker or an unsupported
  -- provider. Do not publish a partial sum as the complete execution expense.
  select exists(select 1 from private.job_attempt_provider_requests r
    where r.job_attempt_id=p_attempt and not exists
     (select 1 from private.transcription_cost_sends s where s.provider_request_id=r.id)) into v_unpriced;
  select sum(case when s.outcome in ('REFUSED','NOT_SENT') then 0
             when s.usage_state='VALID' then s.usage_cost_estimate_micros
             else s.estimated_micros end),
    case when count(*)=count(i.send_id) then sum(i.actual_usd_micros) else null end
    into v_est,v_actual from private.transcription_cost_sends s
    left join private.transcription_cost_invoice i on i.send_id=s.id where s.job_attempt_id=p_attempt;
  select exists(select 1 from private.transcription_cost_sends where job_attempt_id=p_attempt
     and outcome in ('RESERVED','UNCERTAIN')) into v_uncertain;
  return query select case when v_unpriced then null else v_est end,
    case when v_unpriced then null else v_actual end,
    case when v_unpriced then 'UNMETERED_ACTIVITY_V1'
      when v_uncertain then 'USD_DURATION_TARIFF_V1_ESTIMATE_NOT_INVOICE_UNCERTAIN'
      else 'USD_DURATION_TARIFF_V1_ESTIMATE_NOT_INVOICE' end;
end $$;
create function private.refresh_transcription_cost(p_attempt uuid) returns void
language plpgsql security definer set search_path='' as $$
begin
  update public.job_attempts a set cost_estimate_micros=t.estimate,
    provider_actual_cost_micros=t.actual,cost_basis=t.basis
    from private.transcription_cost_totals(p_attempt) t where a.id=p_attempt;
end $$;
create function private.guard_attempt_cost_summary() returns trigger
language plpgsql security definer set search_path='' as $$
declare t record;
begin
  if tg_op='INSERT' then
    if new.cost_estimate_micros is not null or new.provider_actual_cost_micros is not null or new.cost_basis is not null then
      raise exception 'cost_summary_must_match_ledger' using errcode='42501';
    end if;
    return new;
  end if;
  if (new.cost_estimate_micros,new.provider_actual_cost_micros,new.cost_basis)
     is distinct from (old.cost_estimate_micros,old.provider_actual_cost_micros,old.cost_basis) then
    select * into t from private.transcription_cost_totals(old.id);
    if (new.cost_estimate_micros,new.provider_actual_cost_micros,new.cost_basis)
       is distinct from (t.estimate,t.actual,t.basis) then
      raise exception 'cost_summary_must_match_ledger' using errcode='42501';
    end if;
  end if;return new;
end $$;
create trigger attempt_cost_summary_guard before insert or update on public.job_attempts
 for each row execute function private.guard_attempt_cost_summary();
create function private.refresh_cost_trigger() returns trigger
language plpgsql security definer set search_path='' as $$
declare a uuid;
begin
  if tg_table_name='transcription_cost_invoice' then
    select job_attempt_id into a from private.transcription_cost_sends where id=new.send_id;
  else a:=new.job_attempt_id; end if;
  perform private.refresh_transcription_cost(a); return new;
end $$;
create trigger cost_send_rollup after insert or update on private.transcription_cost_sends
 for each row execute function private.refresh_cost_trigger();
create trigger cost_invoice_rollup after insert on private.transcription_cost_invoice
 for each row execute function private.refresh_cost_trigger();
create trigger cost_logical_request_rollup after insert or update on private.job_attempt_provider_requests
 for each row execute function private.refresh_cost_trigger();

create function public.authorize_transcription_cost_send(
 p_job_id uuid,p_claim_token uuid,p_acquisition_id uuid,p_request_index integer,
 p_send_index integer,p_audio_ms integer,p_gate_key text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a public.job_attempts; r private.job_attempt_provider_requests;
 p private.transcription_cost_prices; cfg private.transcription_cost_settings;
 s private.transcription_cost_sends; e bigint; reserve bigint; uid uuid; ex uuid;
begin
  if p_send_index is null or p_send_index not between 0 and 10 or
     p_audio_ms is null or p_audio_ms not between 1 and 43200000 then
    raise exception 'invalid_cost_request' using errcode='P0001'; end if;
  select user_id into uid from public.transcription_jobs where id=p_job_id for update;
  ex:=private.assert_job_claim(p_job_id,p_claim_token);
  if not exists(select 1 from private.transcription_job_claims c where c.job_id=p_job_id
     and c.claim_expires_at>now() and c.neutralized_at is null) then
    raise exception 'cost_claim_expired' using errcode='P0001'; end if;
  select * into a from public.job_attempts where job_id=p_job_id and acquisition_id=p_acquisition_id;
  if a.id is null or a.execution_id<>ex or a.outcome<>'RUNNING' or
     not exists(select 1 from public.transcription_jobs where id=p_job_id and status='TRANSCRIBING') then
    raise exception 'cost_claim_mismatch' using errcode='P0001'; end if;
  select * into r from private.job_attempt_provider_requests
    where job_attempt_id=a.id and request_index=p_request_index for update;
  if r.id is null or r.outcome<>'RUNNING' then
    raise exception 'cost_request_not_open' using errcode='P0001'; end if;
  -- Replays (including a lost RPC response) never authorize another HTTP send.
  if exists(select 1 from private.transcription_cost_sends where provider_request_id=r.id and send_index=p_send_index) then
    return jsonb_build_object('send_authorized',false,'reason','cost_send_already_reserved'); end if;
  if not private.gate_admits(p_gate_key,ex) then
    return jsonb_build_object('send_authorized',false,'reason','provider_gate_blocked'); end if;
  select * into p from private.transcription_cost_prices where provider=r.provider and model=r.provider_model
    and now()>=valid_from and now()<valid_until order by valid_from desc,version desc limit 1;
  if p.version is null then return jsonb_build_object('send_authorized',false,'reason','cost_price_unavailable'); end if;
  e:=ceil(p_audio_ms::numeric*p.micros_per_minute/60000);
  reserve:=ceil((ceil(p_audio_ms::numeric*1.1)+1000)*p.micros_per_minute/60000);
  -- The singleton serializes cross-job/global admission, not network requests.
  select * into cfg from private.transcription_cost_settings where singleton for update;
  if cfg.singleton is null or
    coalesce((select sum(committed_micros) from private.transcription_cost_budget where job_id=p_job_id),0)+reserve>cfg.max_job_micros or
    coalesce((select sum(committed_micros) from private.transcription_cost_budget where user_id=uid and day_utc=(now() at time zone 'UTC')::date),0)+reserve>cfg.max_user_day_micros or
    coalesce((select sum(committed_micros) from private.transcription_cost_budget where day_utc=(now() at time zone 'UTC')::date),0)+reserve>cfg.max_global_day_micros then
    return jsonb_build_object('send_authorized',false,'reason','cost_budget_exhausted'); end if;
  insert into private.transcription_cost_sends(provider_request_id,job_attempt_id,job_id,user_id,
    send_index,price_version,audio_ms,estimated_micros,reserved_micros,budget_micros)
   values(r.id,a.id,p_job_id,uid,p_send_index,p.version,p_audio_ms,e,reserve,reserve) returning * into s;
  return jsonb_build_object('send_authorized',true,'send_id',s.id,'estimated_micros',e,'reserved_micros',reserve,'price_version',p.version);
end $$;

create function public.settle_transcription_cost_send(
 p_job_id uuid,p_claim_token uuid,p_acquisition_id uuid,p_send_id uuid,
 p_outcome text,p_reported_audio_ms integer default null,p_usage_invalid boolean default false,
 p_http_status integer default null,p_external_request_id text default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare s private.transcription_cost_sends; a public.job_attempts; ex uuid; rate bigint; usage_cost bigint; state text;
begin
  -- Same job->row order as admission. Claim-scoped closes may arrive just after
  -- cancellation/lease expiry; they record expense, never authorize new work.
  perform 1 from public.transcription_jobs where id=p_job_id for update;
  ex:=private.assert_job_claim(p_job_id,p_claim_token);
  select * into a from public.job_attempts where job_id=p_job_id and acquisition_id=p_acquisition_id;
  if a.id is null or a.execution_id<>ex then raise exception 'cost_claim_mismatch' using errcode='P0001'; end if;
  select * into s from private.transcription_cost_sends where id=p_send_id and job_attempt_id=a.id for update;
  if s.id is null then raise exception 'cost_send_missing' using errcode='P0001'; end if;
  if s.outcome<>'RESERVED' then return jsonb_build_object('settled',false,'replayed',true); end if;
  if p_outcome is null or p_outcome not in ('SUCCEEDED','REFUSED','UNCERTAIN','NOT_SENT') or
    (p_outcome='REFUSED' and (p_http_status is null or p_http_status not between 400 and 499)) or
    (p_outcome='SUCCEEDED' and (p_http_status is null or p_http_status not between 200 and 299)) then
    raise exception 'invalid_cost_outcome' using errcode='P0001'; end if;
  if p_reported_audio_ms is not null and p_reported_audio_ms not between 0 and 43200000 then
    raise exception 'invalid_cost_usage' using errcode='P0001'; end if;
  select micros_per_minute into rate from private.transcription_cost_prices where version=s.price_version;
  state:=case when p_usage_invalid then 'INVALID' when p_reported_audio_ms is null then 'MISSING'
    when p_reported_audio_ms=0 or abs(p_reported_audio_ms::bigint-s.audio_ms)>ceil(s.audio_ms::numeric*.1)+1000 then 'MISMATCH' else 'VALID' end;
  usage_cost:=case when p_reported_audio_ms is null then null else ceil(p_reported_audio_ms::numeric*rate/60000) end;
  update private.transcription_cost_sends set outcome=p_outcome,reported_audio_ms=p_reported_audio_ms,
    usage_state=state,usage_cost_estimate_micros=usage_cost,http_status=p_http_status,
    external_request_id=p_external_request_id,ended_at=now(),
    budget_micros=case when p_outcome in ('REFUSED','NOT_SENT') then 0 else greatest(reserved_micros,coalesce(usage_cost,0)) end where id=s.id;
  return jsonb_build_object('settled',true,'replayed',false);
end $$;

create view private.transcription_cost_audit as
 select s.*,p.provider,p.model,p.source_url,p.currency,p.micros_per_minute,
   i.actual_usd_micros,i.evidence_sha256,a.outcome as execution_outcome,j.status as job_status
 from private.transcription_cost_sends s join private.transcription_cost_prices p on p.version=s.price_version
 join public.job_attempts a on a.id=s.job_attempt_id join public.transcription_jobs j on j.id=s.job_id
 left join private.transcription_cost_invoice i on i.send_id=s.id;
create view private.transcription_job_costs as
 select job_id,user_id,count(*) as execution_count,
   sum(cost_estimate_micros) as known_estimate_micros,
   case when count(*)=count(cost_estimate_micros) then sum(cost_estimate_micros) else null end as complete_estimate_micros,
   case when count(*)=count(provider_actual_cost_micros) then sum(provider_actual_cost_micros) else null end as verified_actual_micros,
   count(*) filter(where cost_estimate_micros is null) as unpriced_execution_count,
   bool_or(cost_basis like '%UNCERTAIN%') as has_uncertain_expense
 from public.job_attempts group by job_id,user_id;

-- All expense internals are owner/operator-only. Existing owner RLS on attempts
-- exposes only the derived estimate and a complete, reconciled actual sum.
alter table private.transcription_cost_prices enable row level security;
alter table private.transcription_cost_settings enable row level security;
alter table private.transcription_cost_sends enable row level security;
alter table private.transcription_cost_invoice enable row level security;
revoke all on private.transcription_cost_prices,private.transcription_cost_settings,
 private.transcription_cost_sends,private.transcription_cost_invoice,private.transcription_cost_audit,
 private.transcription_cost_budget,private.transcription_job_costs
 from public,anon,authenticated,service_role;
revoke all on function private.guard_cost_immutable(),private.guard_cost_send(),
 private.transcription_cost_totals(uuid),private.guard_attempt_cost_summary(),
 private.refresh_transcription_cost(uuid),private.refresh_cost_trigger() from public,anon,authenticated,service_role;
revoke all on function public.authorize_transcription_cost_send(uuid,uuid,uuid,integer,integer,integer,text),
 public.settle_transcription_cost_send(uuid,uuid,uuid,uuid,text,integer,boolean,integer,text) from public,anon,authenticated;
grant execute on function public.authorize_transcription_cost_send(uuid,uuid,uuid,integer,integer,integer,text),
 public.settle_transcription_cost_send(uuid,uuid,uuid,uuid,text,integer,boolean,integer,text) to service_role;
