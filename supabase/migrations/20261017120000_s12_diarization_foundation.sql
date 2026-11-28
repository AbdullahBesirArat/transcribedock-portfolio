-- S12: private, default-off authorization and cost state. No existing job or
-- transcript row changes. The old upload RPC and worker remain valid.
-- ICU level 2 retains accents while comparing case-insensitively. Terms are
-- NFC-normalized first, so equivalent Unicode spellings cannot bypass the
-- duplicate check through a different byte sequence.
create collation private.s12_term_case_insensitive
  (provider = icu, locale = 'und-u-ks-level2', deterministic = false);

create table private.s12_control (
  singleton boolean primary key default true check (singleton),
  admission_enabled boolean not null default false,
  dispatch_enabled boolean not null default false,
  max_duration_ms integer not null default 3600000 check (max_duration_ms between 1 and 3600000),
  max_job_micro_usd integer not null default 250000 check (max_job_micro_usd between 1 and 250000),
  user_day_micro_usd integer not null default 500000 check (user_day_micro_usd between 1 and 500000),
  global_day_micro_usd integer not null default 1000000 check (global_day_micro_usd between 1 and 1000000),
  global_month_micro_usd integer not null default 5000000 check (global_month_micro_usd between 1 and 5000000),
  max_concurrent integer not null default 1 check (max_concurrent = 1)
);
insert into private.s12_control(singleton) values (true);
revoke all on private.s12_control from public, anon, authenticated, service_role;

create table private.s12_beta_users (
  user_id uuid primary key references auth.users(id) on delete cascade,
  approved_at timestamptz not null default now()
);
alter table private.s12_beta_users enable row level security;
revoke all on private.s12_beta_users from public, anon, authenticated, service_role;

create table private.s12_job_options (
  job_id uuid primary key,
  user_id uuid not null,
  keyterms text[] not null default '{}',
  consent_version text not null check (consent_version = 's12-assemblyai-eu-v1'),
  consented_at timestamptz not null default now(),
  provider text not null default 'assemblyai' check (provider = 'assemblyai'),
  model text not null default 'universal-2' check (model = 'universal-2'),
  region text not null default 'eu' check (region = 'eu'),
  created_at timestamptz not null default now(),
  foreign key (job_id,user_id) references public.transcription_jobs(id,user_id) on delete cascade
);
create index s12_job_options_user_idx on private.s12_job_options(user_id,created_at);
alter table private.s12_job_options enable row level security;
revoke all on private.s12_job_options from public, anon, authenticated, service_role;

create table private.s12_provider_runs (
  job_id uuid primary key,
  user_id uuid not null,
  state text not null default 'RESERVED' check (state in ('RESERVED','SUBMITTING','POLLING','COMPLETED','FAILED','UNCERTAIN')),
  remote_id text unique check (remote_id is null or remote_id ~ '^[A-Za-z0-9_-]{8,128}$'),
  submit_attempted_at timestamptz,
  remote_id_recorded_at timestamptz,
  last_polled_at timestamptz,
  deletion_requested_at timestamptz,
  created_at timestamptz not null default now(),
  foreign key (job_id,user_id) references public.transcription_jobs(id,user_id) on delete cascade,
  check ((state in ('POLLING','COMPLETED') and remote_id is not null) or state not in ('POLLING','COMPLETED'))
);
alter table private.s12_provider_runs enable row level security;
revoke all on private.s12_provider_runs from public, anon, authenticated, service_role;

-- Financial evidence contains no media, keyterms or provider response. A
-- deleted owner/job is nulled, rather than losing uncertain exposure history.
create table private.s12_usage (
  id bigint generated always as identity primary key,
  job_id uuid unique references public.transcription_jobs(id) on delete set null,
  user_id uuid references auth.users(id) on delete set null,
  day_utc date not null,
  month_utc date not null,
  reserved_micro_usd integer not null check (reserved_micro_usd between 1 and 250000),
  actual_micro_usd integer check (actual_micro_usd between 0 and 250000),
  state text not null default 'RESERVED' check (state in ('RESERVED','SETTLED','UNCERTAIN')),
  created_at timestamptz not null default now(),
  settled_at timestamptz,
  check ((state = 'SETTLED') = (actual_micro_usd is not null))
);
create index s12_usage_user_day_idx on private.s12_usage(user_id,day_utc);
create index s12_usage_global_day_idx on private.s12_usage(day_utc);
create index s12_usage_global_month_idx on private.s12_usage(month_utc);
alter table private.s12_usage enable row level security;
revoke all on private.s12_usage from public, anon, authenticated, service_role;

-- A deletion tombstone retains only an opaque provider ID. Job/account
-- deletion removes all transcript, term and owner data while leaving enough
-- information for an authorized cleanup worker to delete the remote copy.
create table private.s12_deletion_queue (
  remote_id text primary key check (remote_id ~ '^[A-Za-z0-9_-]{8,128}$'),
  queued_at timestamptz not null default now(),
  attempts integer not null default 0 check (attempts >= 0),
  completed_at timestamptz
);
alter table private.s12_deletion_queue enable row level security;
revoke all on private.s12_deletion_queue from public,anon,authenticated,service_role;

create function private.s12_enqueue_remote_deletion() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if old.remote_id is not null then
    insert into private.s12_deletion_queue(remote_id) values(old.remote_id)
      on conflict(remote_id) do nothing;
  end if;
  return old;
end;
$$;
revoke execute on function private.s12_enqueue_remote_deletion() from public,anon,authenticated,service_role;
create trigger s12_remote_deletion before delete on private.s12_provider_runs
  for each row execute function private.s12_enqueue_remote_deletion();

create function private.s12_mark_uncertain_on_job_delete() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if exists(select 1 from private.s12_provider_runs r where r.job_id=old.id
      and r.submit_attempted_at is not null and r.remote_id is null) then
    -- This precedes FK SET NULL on the financial row. It preserves the fact
    -- that an unknown provider artifact may still exist after account delete.
    update private.s12_usage set state='UNCERTAIN'
      where job_id=old.id and state='RESERVED';
  end if;
  return old;
end;
$$;
revoke execute on function private.s12_mark_uncertain_on_job_delete() from public,anon,authenticated,service_role;
create trigger s12_job_uncertain_delete before delete on public.transcription_jobs
  for each row execute function private.s12_mark_uncertain_on_job_delete();

create function public.s12_pending_deletions(p_limit integer default 10) returns jsonb
language plpgsql security definer set search_path='' as $$
begin
  if p_limit is null or p_limit not between 1 and 10 then
    raise exception 'invalid_request' using errcode='P0001'; end if;
  return coalesce((select jsonb_agg(remote_id order by queued_at)
    from (select remote_id,queued_at from private.s12_deletion_queue
      where completed_at is null order by queued_at limit p_limit) q),'[]'::jsonb);
end;
$$;
revoke execute on function public.s12_pending_deletions(integer) from public,anon,authenticated;
grant execute on function public.s12_pending_deletions(integer) to service_role;

create function public.s12_mark_remote_deleted(p_remote_id text) returns boolean
language plpgsql security definer set search_path='' as $$
begin
  update private.s12_deletion_queue set completed_at=now(),attempts=attempts+1
    where remote_id=p_remote_id and completed_at is null;
  return found;
end;
$$;
revoke execute on function public.s12_mark_remote_deleted(text) from public,anon,authenticated;
grant execute on function public.s12_mark_remote_deleted(text) to service_role;

-- Public RPC reveals only the caller's availability, never other beta users.
create function public.s12_upload_available() returns boolean
language sql security definer set search_path = '' as $$
  select auth.uid() is not null
     and exists (select 1 from private.s12_control c where c.singleton and c.admission_enabled)
     and exists (select 1 from private.s12_beta_users b where b.user_id = auth.uid());
$$;
revoke execute on function public.s12_upload_available() from public,anon,service_role;
grant execute on function public.s12_upload_available() to authenticated;

-- The legacy four-argument RPC is called in the same transaction, so an
-- exception here rolls its reservation back. Idempotent replay compares the
-- exact normalized options and consent version.
create function public.create_s12_upload_intent(
  p_client_request_id uuid, p_original_filename text,
  p_declared_mime_type text, p_declared_size_bytes bigint,
  p_keyterms text[], p_consent_version text
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_user uuid := auth.uid();
  v_terms text[] := '{}';
  v_term text;
  v_normalized text;
  v_result jsonb;
  v_existing private.s12_job_options;
  v_job_row public.transcription_jobs;
  v_asset public.media_assets;
  v_job uuid;
begin
  if v_user is null then raise exception 'not_authenticated' using errcode='P0001'; end if;
  if not public.s12_upload_available() then raise exception 's12_unavailable' using errcode='P0001'; end if;
  if p_consent_version is distinct from 's12-assemblyai-eu-v1' then
    raise exception 's12_consent_required' using errcode='P0001';
  end if;
  if p_keyterms is null or array_ndims(p_keyterms) > 1 or cardinality(p_keyterms) > 20 then
    raise exception 's12_invalid_keyterms' using errcode='P0001';
  end if;
  foreach v_term in array p_keyterms loop
    if v_term is null then raise exception 's12_invalid_keyterms' using errcode='P0001'; end if;
    v_normalized := pg_catalog.normalize(btrim(v_term));
    if char_length(v_normalized) not between 1 and 50
       or v_normalized ~ '[[:cntrl:]]'
       or v_normalized ~* '(://|www\.|([a-z0-9-]+\.)+[a-z]{2,}(/|$))'
       or exists(select 1 from unnest(v_terms) t where t collate private.s12_term_case_insensitive = v_normalized collate private.s12_term_case_insensitive) then
      raise exception 's12_invalid_keyterms' using errcode='P0001';
    end if;
    v_terms := array_append(v_terms,v_normalized);
  end loop;
  if (select coalesce(sum(char_length(t)),0) from unnest(v_terms) t) > 500 then
    raise exception 's12_invalid_keyterms' using errcode='P0001';
  end if;
  -- Serialize against both S12 and legacy intents for the same owner.
  perform 1 from public.profiles where id=v_user for update;
  if not found then raise exception 'not_authenticated' using errcode='P0001'; end if;
  select * into v_job_row from public.transcription_jobs
    where user_id=v_user and client_request_id=p_client_request_id;
  if found then
    select * into v_existing from private.s12_job_options where job_id=v_job_row.id;
    select * into v_asset from public.media_assets where job_id=v_job_row.id;
    if v_existing.job_id is null or v_existing.user_id<>v_user
       or v_existing.keyterms<>v_terms or v_existing.consent_version<>p_consent_version
       or v_asset.original_filename is distinct from p_original_filename
       or v_asset.declared_mime_type is distinct from private.normalize_declared_mime_type(p_declared_mime_type)
       or v_asset.declared_size_bytes is distinct from p_declared_size_bytes then
      raise exception 'idempotency_key_reused' using errcode='P0001';
    end if;
    return private.upload_job_result(v_job_row,v_asset);
  end if;
  -- A legacy intent with this key must not be turned into an S12 job after
  -- its original choice was made, even while it is still uploading.
  -- Base RPC takes the profile lock and validates the file/idempotency key.
  v_result := public.create_upload_intent(p_client_request_id,p_original_filename,p_declared_mime_type,p_declared_size_bytes);
  v_job := (v_result->>'job_id')::uuid;
  select * into v_existing from private.s12_job_options where job_id=v_job;
  if found then
    if v_existing.user_id<>v_user or v_existing.keyterms<>v_terms or v_existing.consent_version<>p_consent_version then
      raise exception 'idempotency_key_reused' using errcode='P0001';
    end if;
  else
    if (select j.status from public.transcription_jobs j where j.id=v_job) <> 'UPLOADING' then
      raise exception 'idempotency_key_reused' using errcode='P0001';
    end if;
    insert into private.s12_job_options(job_id,user_id,keyterms,consent_version)
      values(v_job,v_user,v_terms,p_consent_version);
  end if;
  return v_result;
end;
$$;
revoke execute on function public.create_s12_upload_intent(uuid,text,text,bigint,text[],text) from public,anon,service_role;
grant execute on function public.create_s12_upload_intent(uuid,text,text,bigint,text[],text) to authenticated;

-- A claim proves only job possession; this helper also requires an S12 job,
-- the independent dispatch switch and its allowlist record.
create function private.s12_assert_claim(p_job uuid,p_token uuid) returns uuid
language plpgsql security definer set search_path='' as $$
declare v_user uuid;
begin
  select j.user_id into v_user
    from public.transcription_jobs j
    join private.transcription_job_claims c on c.job_id=j.id
    join private.s12_job_options o on o.job_id=j.id and o.user_id=j.user_id
    join private.s12_beta_users b on b.user_id=j.user_id
   where j.id=p_job and c.claim_token_hash=private.claim_token_hash(p_token)
     and j.status=any(private.worker_job_statuses())
     and exists(select 1 from private.s12_control s where s.singleton and s.dispatch_enabled);
  if v_user is null then raise exception 's12_dispatch_denied' using errcode='P0001'; end if;
  return v_user;
end;
$$;
revoke execute on function private.s12_assert_claim(uuid,uuid) from public,anon,authenticated,service_role;

-- Existing remote work must remain reconcilable after the dispatch switch is
-- closed. This helper never authorizes a fresh billable submit.
create function private.s12_assert_reconciliation_claim(p_job uuid,p_token uuid) returns uuid
language plpgsql security definer set search_path='' as $$
declare v_user uuid;
begin
  select j.user_id into v_user from public.transcription_jobs j
    join private.transcription_job_claims c on c.job_id=j.id
    join private.s12_job_options o on o.job_id=j.id and o.user_id=j.user_id
   where j.id=p_job and c.claim_token_hash=private.claim_token_hash(p_token)
     and j.status=any(private.worker_job_statuses());
  if v_user is null then raise exception 's12_reconciliation_denied' using errcode='P0001'; end if;
  return v_user;
end;
$$;
revoke execute on function private.s12_assert_reconciliation_claim(uuid,uuid) from public,anon,authenticated,service_role;

-- Reserve before provider I/O. The singleton lock serializes every S12
-- reservation and gives the cap sums a stable admission order.
create function public.s12_reserve_dispatch(p_job uuid,p_token uuid,p_duration_ms integer)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  v_control private.s12_control;
  v_user uuid;
  v_options private.s12_job_options;
  v_run private.s12_provider_runs;
  v_usage private.s12_usage;
  v_day date := (now() at time zone 'UTC')::date;
  v_month date := date_trunc('month',now() at time zone 'UTC')::date;
  v_reserve integer;
  v_recorded_duration integer;
begin
  select * into v_control from private.s12_control where singleton for update;
  v_user := private.s12_assert_claim(p_job,p_token);
  select * into v_options from private.s12_job_options where job_id=p_job and user_id=v_user;
  select a.duration_ms into v_recorded_duration from public.media_assets a
    join public.transcription_jobs j on j.id=a.job_id
    where a.job_id=p_job and j.source_kind='upload' and a.probed_at is not null;
  if p_duration_ms is null or p_duration_ms not between 1 and v_control.max_duration_ms then
    raise exception 's12_duration_limit' using errcode='P0001'; end if;
  if v_recorded_duration is null or v_recorded_duration > v_control.max_duration_ms
     or abs(v_recorded_duration-p_duration_ms) > 1000 then
    raise exception 's12_duration_mismatch' using errcode='P0001'; end if;
  select * into v_run from private.s12_provider_runs where job_id=p_job for update;
  if found then
    select * into v_usage from private.s12_usage where job_id=p_job;
    if v_run.state='UNCERTAIN' or v_run.state='SUBMITTING' and v_run.remote_id is null then
      raise exception 's12_submit_uncertain' using errcode='P0001'; end if;
    return jsonb_build_object('state',v_run.state,'remote_id',v_run.remote_id,'keyterms',v_options.keyterms,'reserved_micro_usd',v_usage.reserved_micro_usd);
  end if;
  v_reserve := greatest(10000,ceil(p_duration_ms::numeric * 170000 * 1.4 / 3600000)::integer);
  if v_reserve>v_control.max_job_micro_usd then raise exception 's12_job_budget' using errcode='P0001'; end if;
  -- A crashed upload before submit is known unbilled. Release only after its
  -- job has left the active worker statuses; SUBMITTING/POLLING are untouched.
  with released as (
    update private.s12_provider_runs r set state='FAILED'
     where r.state='RESERVED' and r.submit_attempted_at is null
       and not exists (select 1 from public.transcription_jobs j where j.id=r.job_id
         and (j.status=any(private.worker_job_statuses()) or j.status in ('QUEUED','FAILED_RETRYABLE')))
    returning r.job_id
  )
  update private.s12_usage u set state='SETTLED',actual_micro_usd=0,settled_at=now()
    where u.job_id in (select job_id from released) and u.state='RESERVED';
  if (select count(*) from private.s12_provider_runs where state in ('RESERVED','SUBMITTING','POLLING','UNCERTAIN')) >= v_control.max_concurrent then
    raise exception 's12_concurrency_limit' using errcode='P0001'; end if;
  if coalesce((select sum(case when state='SETTLED' then actual_micro_usd else reserved_micro_usd end) from private.s12_usage where user_id=v_user and day_utc=v_day),0)+v_reserve>v_control.user_day_micro_usd
     or coalesce((select sum(case when state='SETTLED' then actual_micro_usd else reserved_micro_usd end) from private.s12_usage where day_utc=v_day),0)+v_reserve>v_control.global_day_micro_usd
     or coalesce((select sum(case when state='SETTLED' then actual_micro_usd else reserved_micro_usd end) from private.s12_usage where month_utc=v_month),0)+v_reserve>v_control.global_month_micro_usd then
    raise exception 's12_budget_limit' using errcode='P0001'; end if;
  insert into private.s12_usage(job_id,user_id,day_utc,month_utc,reserved_micro_usd)
    values(p_job,v_user,v_day,v_month,v_reserve);
  insert into private.s12_provider_runs(job_id,user_id) values(p_job,v_user);
  return jsonb_build_object('state','RESERVED','remote_id',null,'keyterms',v_options.keyterms,'reserved_micro_usd',v_reserve);
end;
$$;
revoke execute on function public.s12_reserve_dispatch(uuid,uuid,integer) from public,anon,authenticated;
grant execute on function public.s12_reserve_dispatch(uuid,uuid,integer) to service_role;

-- Called immediately before the first possibly billable submit. Repeated
-- calls fail, including when the original response was lost.
create function public.s12_begin_submit(p_job uuid,p_token uuid)
returns boolean language plpgsql security definer set search_path='' as $$
begin
  perform private.s12_assert_claim(p_job,p_token);
  update private.s12_provider_runs set state='SUBMITTING',submit_attempted_at=now()
   where job_id=p_job and state='RESERVED' and submit_attempted_at is null;
  if not found then raise exception 's12_submit_uncertain' using errcode='P0001'; end if;
  return true;
end;
$$;
revoke execute on function public.s12_begin_submit(uuid,uuid) from public,anon,authenticated;
grant execute on function public.s12_begin_submit(uuid,uuid) to service_role;

create function public.s12_record_remote_id(p_job uuid,p_token uuid,p_remote_id text)
returns boolean language plpgsql security definer set search_path='' as $$
begin
  perform private.s12_assert_reconciliation_claim(p_job,p_token);
  if p_remote_id is null or p_remote_id !~ '^[A-Za-z0-9_-]{8,128}$' then
    raise exception 's12_invalid_remote_id' using errcode='P0001'; end if;
  update private.s12_provider_runs set state='POLLING',remote_id=p_remote_id,remote_id_recorded_at=now()
   where job_id=p_job and state='SUBMITTING' and remote_id is null;
  if not found then
    if exists(select 1 from private.s12_provider_runs where job_id=p_job and remote_id=p_remote_id and state='POLLING') then return true; end if;
    raise exception 's12_submit_uncertain' using errcode='P0001';
  end if;
  return true;
end;
$$;
revoke execute on function public.s12_record_remote_id(uuid,uuid,text) from public,anon,authenticated;
grant execute on function public.s12_record_remote_id(uuid,uuid,text) to service_role;

create function public.s12_note_poll(p_job uuid,p_token uuid)
returns boolean language plpgsql security definer set search_path='' as $$
begin
  perform private.s12_assert_reconciliation_claim(p_job,p_token);
  update private.s12_provider_runs set last_polled_at=now()
    where job_id=p_job and state='POLLING' and remote_id is not null;
  if not found then raise exception 's12_poll_invalid' using errcode='P0001'; end if;
  return true;
end;
$$;
revoke execute on function public.s12_note_poll(uuid,uuid) from public,anon,authenticated;
grant execute on function public.s12_note_poll(uuid,uuid) to service_role;

create function public.s12_settle(p_job uuid,p_token uuid,p_actual_micro_usd integer,p_success boolean)
returns boolean language plpgsql security definer set search_path='' as $$
declare v_usage private.s12_usage;
begin
  perform private.s12_assert_reconciliation_claim(p_job,p_token);
  select * into v_usage from private.s12_usage where job_id=p_job for update;
  if not found then raise exception 's12_no_reservation' using errcode='P0001'; end if;
  if v_usage.state='SETTLED' then return v_usage.actual_micro_usd=p_actual_micro_usd; end if;
  if p_actual_micro_usd is null then
    update private.s12_usage set state='UNCERTAIN' where id=v_usage.id;
    update private.s12_provider_runs set state='UNCERTAIN' where job_id=p_job;
    return true;
  end if;
  if p_actual_micro_usd<0 or p_actual_micro_usd>v_usage.reserved_micro_usd then
    raise exception 's12_cost_exceeds_reservation' using errcode='P0001'; end if;
  update private.s12_usage set state='SETTLED',actual_micro_usd=p_actual_micro_usd,settled_at=now() where id=v_usage.id;
  update private.s12_provider_runs set state=case when p_success then 'COMPLETED' else 'FAILED' end where job_id=p_job;
  return true;
end;
$$;
revoke execute on function public.s12_settle(uuid,uuid,integer,boolean) from public,anon,authenticated;
grant execute on function public.s12_settle(uuid,uuid,integer,boolean) to service_role;

-- Provider-key partition: old OpenAI workers can never claim S12 jobs.
create or replace function public.acquire_next_transcription_job(
  p_acquisition_id uuid,
  p_claim_token uuid,
  p_worker_id text,
  p_gate_key text,
  p_lease_seconds integer default 120,
  p_max_user_inflight integer default 4
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_attempt public.job_attempts;
  v_job public.transcription_jobs;
  v_asset public.media_assets;
  v_claim private.transcription_job_claims;
  v_gate private.provider_gate;
  v_execution_id uuid;
  v_probe boolean := false;
  v_eligible_probe boolean := false;
  v_updated integer;
  v_replay jsonb;
begin
  if p_acquisition_id is null or p_claim_token is null or p_gate_key is null
     or p_lease_seconds is null or p_lease_seconds not between 30 and 1800 then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;
  if p_worker_id is null or p_worker_id !~ '^[a-z0-9][a-z0-9_.-]{0,63}$' then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;
  -- The account label must be a plain configured name, never a credential.
  perform private.assert_non_secret_account_ref(split_part(p_gate_key, ':', 3));

  -- ---- Replay path: this acquisition identity already committed. ----------
  v_replay := private.acquire_replay_json(p_acquisition_id, p_claim_token);
  if v_replay is not null then
    return v_replay;
  end if;

  -- ---- Gate admission, evaluated before any job is taken. ------------------
  select g.* into v_gate from private.provider_gate g where g.gate_key = p_gate_key;
  if v_gate.gate_key is not null then
    if v_gate.state = 'HALF_OPEN' then
      -- A probe is already in flight and owns the only admitted slot.
      return jsonb_build_object('acquired', false, 'superseded', false,
        'blocked', true, 'reason', 'provider_gate_half_open');
    elsif v_gate.state = 'OPEN' then
      if v_gate.blocked_until > now() then
        return jsonb_build_object('acquired', false, 'superseded', false,
          'blocked', true, 'reason', 'provider_gate_open',
          'blocked_until', v_gate.blocked_until);
      end if;
      -- Eligible to probe, but only together with a real acquisition below.
      v_eligible_probe := true;
    end if;
  end if;

  -- ---- Pick a due job. -----------------------------------------------------
  select j.* into v_job
    from public.transcription_jobs j
   where j.status = 'QUEUED'
     and (
       (split_part(p_gate_key, ':', 1) = 'assemblyai'
        and split_part(p_gate_key, ':', 2) = 'universal-2'
        and exists (select 1 from private.s12_job_options o where o.job_id = j.id)
        and exists (select 1 from private.s12_beta_users b where b.user_id = j.user_id)
        and exists (select 1 from private.s12_control s where s.singleton and s.dispatch_enabled))
       or
       (split_part(p_gate_key, ':', 1) <> 'assemblyai'
        and not exists (select 1 from private.s12_job_options o where o.job_id = j.id))
     )
     and (j.next_attempt_at is null or j.next_attempt_at <= now())
     and (
       select count(*) from public.transcription_jobs k
        where k.user_id = j.user_id
          and k.status = any (private.worker_job_statuses())
     ) < p_max_user_inflight
   order by j.queued_at
   for update skip locked
   limit 1;

  if v_job.id is null then
    -- Nothing to do. Critically, the gate is left OPEN: a half-open probe is
    -- never created without a job for it to own.
    return jsonb_build_object('acquired', false, 'superseded', false, 'blocked', false,
      'reason', 'queue_empty');
  end if;

  select a2.* into v_asset from public.media_assets a2 where a2.job_id = v_job.id for update;
  -- Phase 8: an upload job must still have verified media before a worker may
  -- touch it. A URL job legitimately has none yet.
  if v_job.source_kind = 'upload'
     and (v_asset.id is null or v_asset.upload_completed_at is null) then
    raise exception 'media_not_verified' using errcode = 'P0001';
  end if;

  v_execution_id := gen_random_uuid();

  -- ---- Claim the half-open probe, tied to this real acquisition. -----------
  if v_eligible_probe then
    update private.provider_gate g
       set state = 'HALF_OPEN', probe_execution_id = v_execution_id,
           probe_started_at = now(), updated_at = now()
     where g.gate_key = p_gate_key
       and g.state = 'OPEN'
       and g.blocked_until <= now();
    get diagnostics v_updated = row_count;
    if v_updated = 0 then
      -- Another worker won the single probe. Nothing durable was written here,
      -- so returning leaves the job QUEUED and the gate untouched.
      return jsonb_build_object('acquired', false, 'superseded', false,
        'blocked', true, 'reason', 'provider_gate_probe_taken');
    end if;
    v_probe := true;
  end if;

  -- ---- Durable acquisition: one transaction, all or nothing. ---------------
  -- A concurrent replay of the SAME acquisition identity can reach this point
  -- too, because both transactions saw no attempt row. The unique constraint
  -- decides, and the loser returns the winner's committed execution instead of
  -- surfacing a duplicate-key error. Under READ COMMITTED the conflicting row
  -- is committed by the time the violation is raised, so it is visible to the
  -- fresh snapshot the next statement takes.
  begin
    update public.transcription_jobs
       set executions = executions + 1,
           last_execution_at = now()
     where id = v_job.id
    returning * into v_job;

    insert into public.job_attempts (
      job_id, user_id, acquisition_id, execution_number, execution_id, outcome)
    values (v_job.id, v_job.user_id, p_acquisition_id, v_job.executions, v_execution_id, 'RUNNING')
    returning * into v_attempt;
  exception when unique_violation then
    v_replay := private.acquire_replay_json(p_acquisition_id, p_claim_token);
    if v_replay is not null then
      return v_replay;
    end if;
    raise;
  end;

  insert into private.transcription_job_claims (job_id, execution_id, claim_token_hash, lease_seconds, worker_id)
  values (v_job.id, v_execution_id, private.claim_token_hash(p_claim_token), p_lease_seconds, p_worker_id)
  on conflict (job_id) do update
    set execution_id = excluded.execution_id,
        claim_token_hash = excluded.claim_token_hash,
        claimed_at = now(),
        lease_seconds = excluded.lease_seconds,
        worker_id = excluded.worker_id,
        neutralized_at = null
  returning * into v_claim;

  v_job := private.transition_job_claimed(v_job.id, 'job_claimed', v_claim.claimed_at);

  return jsonb_build_object(
    'acquired', true, 'replayed', false, 'superseded', false,
    'job_id', v_job.id, 'status', v_job.status,
    'acquisition_id', p_acquisition_id,
    'execution_id', v_execution_id,
    'execution_number', v_attempt.execution_number,
    'claimed_at', v_claim.claimed_at,
    'is_probe', v_probe,
    'source', private.media_source_json(v_job, v_asset));
end;
$$;


-- Legacy replay must not downgrade an explicitly selected S12 job.
create or replace function public.create_upload_intent(
  p_client_request_id uuid,
  p_original_filename text,
  p_declared_mime_type text,
  p_declared_size_bytes bigint
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_declared_mime text := private.normalize_declared_mime_type(p_declared_mime_type);
  v_media record;
  v_job public.transcription_jobs;
  v_asset public.media_assets;
  v_stale_job_id uuid;
  v_job_id uuid := gen_random_uuid();
  v_asset_id uuid := gen_random_uuid();
begin
  if v_user_id is null then
    raise exception 'not_authenticated' using errcode = 'P0001';
  end if;
  if p_client_request_id is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  -- Serialize intent creation per user so idempotency and the active-upload
  -- guard are race-free across parallel requests.
  perform 1 from public.profiles p where p.id = v_user_id for update;
  if not found then
    raise exception 'not_authenticated' using errcode = 'P0001';
  end if;

  select j.* into v_job
    from public.transcription_jobs j
   where j.user_id = v_user_id
     and j.client_request_id = p_client_request_id;

  if v_job.id is not null then
    if exists (select 1 from private.s12_job_options o where o.job_id = v_job.id) then
      raise exception 'idempotency_key_reused' using errcode = 'P0001';
    end if;
    -- Phase 8: a URL job is never returned as an upload-intent replay.
    if v_job.source_kind <> 'upload' then
      raise exception 'idempotency_key_reused' using errcode = 'P0001';
    end if;
    select a.* into v_asset from public.media_assets a where a.job_id = v_job.id;
    if v_asset.original_filename is distinct from p_original_filename
       or v_asset.declared_mime_type is distinct from v_declared_mime
       or v_asset.declared_size_bytes is distinct from p_declared_size_bytes then
      raise exception 'idempotency_key_reused' using errcode = 'P0001';
    end if;
    return private.upload_job_result(v_job, v_asset);
  end if;

  select * into v_media
    from private.resolve_upload_media_type(p_original_filename, v_declared_mime, p_declared_size_bytes);

  -- Lazy expiry: an expired reservation with no stored object can never
  -- complete (the Storage INSERT policy requires a live reservation).
  -- Expired reservations whose object exists stay UPLOADING so the owner can
  -- still finalize them; they no longer count as active.
  for v_stale_job_id in
    select j.id
      from public.transcription_jobs j
      join public.media_assets a on a.job_id = j.id
     where j.user_id = v_user_id
       and j.status = 'UPLOADING'
       and j.upload_expires_at <= now()
       and not exists (
         select 1
         from storage.objects o
         where o.bucket_id = a.bucket_id
           and o.name = a.object_path
       )
     for update of j
  loop
    perform private.transition_job(v_stale_job_id, 'FAILED', 'system', 'upload_expired', 'UPLOAD_EXPIRED');
  end loop;

  if (
    select count(*)
      from public.transcription_jobs j
     where j.user_id = v_user_id
       and j.status = 'UPLOADING'
       and j.upload_expires_at > now()
  ) >= private.max_active_uploads() then
    raise exception 'active_upload_limit' using errcode = 'P0001';
  end if;

  perform private.set_job_transition_context('user', 'job_created');
  insert into public.transcription_jobs (id, user_id, client_request_id, upload_expires_at)
  values (v_job_id, v_user_id, p_client_request_id, now() + private.upload_window());
  perform private.clear_job_transition_context();

  insert into public.media_assets (
    id,
    user_id,
    job_id,
    bucket_id,
    file_extension,
    object_path,
    original_filename,
    declared_mime_type,
    content_type,
    declared_size_bytes
  )
  values (
    v_asset_id,
    v_user_id,
    v_job_id,
    'user-media',
    v_media.extension,
    v_user_id::text || '/' || v_job_id::text || '/' || v_asset_id::text || '.' || v_media.extension,
    p_original_filename,
    v_declared_mime,
    v_media.content_type,
    p_declared_size_bytes
  )
  returning * into v_asset;

  v_job := private.transition_job(v_job_id, 'UPLOADING', 'user', 'upload_started');

  return private.upload_job_result(v_job, v_asset);
end;
$$;
