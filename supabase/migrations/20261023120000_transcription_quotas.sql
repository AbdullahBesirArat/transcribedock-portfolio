-- S18-B — transcription quotas, spend protection and abuse prevention.
--
-- Additive. Design and rollout: docs/plans/s18-b-transcription-quotas.md.
--   * Admission limits run as BEFORE INSERT triggers on the job and media rows,
--     so every intent RPC (upload, S12, URL) and any future one is covered.
--   * Paid usage is charged once per execution (a retry re-sends the audio),
--     from the worker's ffprobe duration, inside open_provider_request: the
--     reservation and the execution's first transcription ledger row commit
--     together, so no provider send exists without a charge. It is settled when
--     the execution ends and released only for definite provider refusals.
--   * Missing configuration or missing authoritative data refuses new admission
--     and never alters existing jobs or reservations.
--   * Installed with mode 'off': applying this migration changes no behaviour.
--     'off' takes no locks, records nothing and refuses nothing; an operator
--     turns on 'observe' or 'enforce' only after the S18-B worker is deployed.

-- ---------------------------------------------------------------------------
-- Configuration
-- ---------------------------------------------------------------------------
-- The limit defaults are the private free beta's values (30 min per account per
-- UTC month, 15 min per file, one active job per account, 150 min per month in
-- total). They take effect only when mode is switched on; the founder owns the
-- values and changes them with private.configure_transcription_quotas.
-- user_open_jobs stays at MAX_BATCH_FILES so a 25-file batch can still be
-- queued; user_active_jobs is what serializes processing to one job at a time.
create table private.transcription_quota_settings (
  singleton boolean primary key default true check (singleton),
  mode text not null default 'off' check (mode in ('off', 'observe', 'enforce')),
  user_daily_seconds integer not null default 1800 check (user_daily_seconds > 0),
  user_monthly_seconds integer not null default 1800 check (user_monthly_seconds > 0),
  max_job_seconds integer not null default 900 check (max_job_seconds > 0),
  user_daily_jobs integer not null default 30 check (user_daily_jobs > 0),
  user_open_jobs integer not null default 25 check (user_open_jobs > 0),
  user_active_jobs integer not null default 1 check (user_active_jobs > 0),
  identical_submissions_per_day integer not null default 3 check (identical_submissions_per_day > 0),
  global_daily_seconds integer not null default 9000 check (global_daily_seconds > 0),
  global_monthly_seconds integer not null default 9000 check (global_monthly_seconds > 0),
  global_daily_jobs integer not null default 100 check (global_daily_jobs > 0),
  updated_at timestamptz not null default now(),
  constraint transcription_quota_user_window check (user_daily_seconds <= user_monthly_seconds),
  constraint transcription_quota_global_window check (global_daily_seconds <= global_monthly_seconds)
);
insert into private.transcription_quota_settings default values;

-- Expiring per-account exceptions. A null limit inherits the global setting.
create table private.transcription_quota_overrides (
  user_id uuid primary key references auth.users (id) on delete cascade,
  user_daily_seconds integer check (user_daily_seconds > 0),
  user_monthly_seconds integer check (user_monthly_seconds > 0),
  max_job_seconds integer check (max_job_seconds > 0),
  user_daily_jobs integer check (user_daily_jobs > 0),
  user_open_jobs integer check (user_open_jobs > 0),
  user_active_jobs integer check (user_active_jobs > 0),
  expires_at timestamptz not null,
  reason text not null check (char_length(reason) between 3 and 200),
  created_at timestamptz not null default now()
);

-- Content-free record of every operator change.
create table private.transcription_quota_audit (
  id bigint generated always as identity primary key,
  changed_at timestamptz not null default now(),
  actor text not null default current_user,
  action text not null check (action in ('configure', 'override_set', 'override_cleared')),
  subject_user_id uuid,
  changes jsonb not null,
  reason text not null check (char_length(reason) between 3 and 200)
);

-- ---------------------------------------------------------------------------
-- Usage ledger: exactly one reservation per execution that sent paid audio
-- ---------------------------------------------------------------------------
-- A retry re-sends the audio, so each execution (public.job_attempts row) is
-- charged separately. No foreign keys: the ledger must outlive the execution
-- and job rows. user_id survives as NULL after account deletion so the global
-- window keeps counting what was spent; no content, filename or email is stored.
create table private.transcription_usage (
  job_attempt_id uuid primary key,
  job_id uuid not null,
  user_id uuid references auth.users (id) on delete set null,
  seconds integer not null check (seconds > 0),
  day_utc date not null,
  month_utc date not null check (extract(day from month_utc) = 1),
  state text not null default 'RESERVED' check (state in ('RESERVED', 'CONSUMED', 'RELEASED')),
  mode text not null check (mode in ('enforce', 'observe')),
  over_limit text check (over_limit in ('usage_limit', 'usage_duration_limit', 'usage_capacity_limit')),
  reserved_at timestamptz not null default now(),
  settled_at timestamptz,
  constraint transcription_usage_settled check ((state = 'RESERVED') = (settled_at is null))
);
create index transcription_usage_user_day on private.transcription_usage (user_id, day_utc) where state <> 'RELEASED';
create index transcription_usage_user_month on private.transcription_usage (user_id, month_utc) where state <> 'RELEASED';
create index transcription_usage_day on private.transcription_usage (day_utc) where state <> 'RELEASED';
create index transcription_usage_month on private.transcription_usage (month_utc) where state <> 'RELEASED';
create index transcription_usage_open on private.transcription_usage (reserved_at) where state = 'RESERVED';
create index transcription_usage_job on private.transcription_usage (job_id);

-- Refused paid admissions per UTC day, for monitoring. Counts only.
create table private.transcription_usage_refusals (
  day_utc date not null,
  reason text not null check (reason in ('usage_limit', 'usage_duration_limit', 'usage_capacity_limit', 'usage_unavailable')),
  refusals integer not null default 0 check (refusals >= 0),
  primary key (day_utc, reason)
);

alter table private.transcription_quota_settings enable row level security;
alter table private.transcription_quota_overrides enable row level security;
alter table private.transcription_quota_audit enable row level security;
alter table private.transcription_usage enable row level security;
alter table private.transcription_usage_refusals enable row level security;
revoke all on private.transcription_quota_settings, private.transcription_quota_overrides,
  private.transcription_quota_audit, private.transcription_usage, private.transcription_usage_refusals
  from public, anon, authenticated, service_role;

-- Admission counts scan by creation time; the global daily job count needs its own index.
create index transcription_jobs_created_idx on public.transcription_jobs (created_at);
create index media_assets_user_created_idx on public.media_assets (user_id, created_at);

-- ---------------------------------------------------------------------------
-- Shared helpers
-- ---------------------------------------------------------------------------
create function private.utc_day() returns date
language sql stable set search_path = ''
as $$ select (now() at time zone 'utc')::date $$;

create function private.utc_month() returns date
language sql stable set search_path = ''
as $$ select date_trunc('month', now() at time zone 'utc')::date $$;

-- Effective per-user limits: an unexpired override wins column by column.
create function private.transcription_user_limits(p_user_id uuid)
returns table (
  daily_seconds integer, monthly_seconds integer, max_job_seconds integer,
  daily_jobs integer, open_jobs integer, active_jobs integer
)
language sql stable security definer set search_path = ''
as $$
  select coalesce(o.user_daily_seconds, s.user_daily_seconds),
         coalesce(o.user_monthly_seconds, s.user_monthly_seconds),
         coalesce(o.max_job_seconds, s.max_job_seconds),
         coalesce(o.user_daily_jobs, s.user_daily_jobs),
         coalesce(o.user_open_jobs, s.user_open_jobs),
         coalesce(o.user_active_jobs, s.user_active_jobs)
    from private.transcription_quota_settings s
    left join private.transcription_quota_overrides o
      on o.user_id = p_user_id and o.expires_at > now()
$$;

create function private.transcription_seconds_used(p_user_id uuid, p_day date, p_month date)
returns table (user_day bigint, user_month bigint, global_day bigint, global_month bigint)
language sql stable security definer set search_path = ''
as $$
  select
    (select coalesce(sum(u.seconds), 0) from private.transcription_usage u
      where u.user_id = p_user_id and u.day_utc = p_day and u.state <> 'RELEASED'),
    (select coalesce(sum(u.seconds), 0) from private.transcription_usage u
      where u.user_id = p_user_id and u.month_utc = p_month and u.state <> 'RELEASED'),
    (select coalesce(sum(u.seconds), 0) from private.transcription_usage u
      where u.day_utc = p_day and u.state <> 'RELEASED'),
    (select coalesce(sum(u.seconds), 0) from private.transcription_usage u
      where u.month_utc = p_month and u.state <> 'RELEASED')
$$;

-- ---------------------------------------------------------------------------
-- Admission at job creation
-- ---------------------------------------------------------------------------
create function private.guard_transcription_admission()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_settings private.transcription_quota_settings;
  v_limits record;
  v_used record;
  v_day date := private.utc_day();
begin
  -- 'off' must not change behaviour, so it returns before taking any lock.
  select * into v_settings from private.transcription_quota_settings;
  if v_settings.singleton is null then
    raise exception 'transcription_admission_unavailable' using errcode = 'P0001';
  end if;
  if v_settings.mode = 'off' then
    return new;
  end if;

  -- Lock order is always owner profile, then settings: the upload intent
  -- already holds the profile lock when it inserts, the URL intent takes it
  -- here after its own advisory lock, and admit_transcription_usage takes only
  -- the settings lock. The settings lock makes the global job count exact.
  perform 1 from public.profiles p where p.id = new.user_id for update;
  select * into v_settings from private.transcription_quota_settings for update;
  if v_settings.singleton is null then
    raise exception 'transcription_admission_unavailable' using errcode = 'P0001';
  end if;
  if v_settings.mode <> 'enforce' then
    return new;
  end if;

  select * into v_limits from private.transcription_user_limits(new.user_id);

  if (select count(*) from public.transcription_jobs j
       where j.user_id = new.user_id
         and j.created_at >= v_day::timestamp at time zone 'utc') >= v_limits.daily_jobs then
    raise exception 'transcription_daily_job_limit' using errcode = 'P0001';
  end if;

  if (select count(*) from public.transcription_jobs j
       where j.user_id = new.user_id
         and j.status not in ('COMPLETED', 'FAILED')) >= v_limits.open_jobs then
    raise exception 'transcription_open_job_limit' using errcode = 'P0001';
  end if;

  select * into v_used from private.transcription_seconds_used(new.user_id, v_day, private.utc_month());
  if v_used.user_day >= v_limits.daily_seconds or v_used.user_month >= v_limits.monthly_seconds then
    raise exception 'transcription_usage_limit' using errcode = 'P0001';
  end if;
  if v_used.global_day >= v_settings.global_daily_seconds
     or v_used.global_month >= v_settings.global_monthly_seconds
     or (select count(*) from public.transcription_jobs j
          where j.created_at >= v_day::timestamp at time zone 'utc') >= v_settings.global_daily_jobs then
    raise exception 'transcription_capacity_limit' using errcode = 'P0001';
  end if;

  if new.source_kind = 'url'
     and (select count(*) from public.transcription_jobs j
           where j.user_id = new.user_id
             and j.source_kind = 'url'
             and j.source_video_id = new.source_video_id
             and j.created_at > now() - interval '24 hours') >= v_settings.identical_submissions_per_day then
    raise exception 'duplicate_submission_limit' using errcode = 'P0001';
  end if;

  return new;
end;
$$;

create trigger transcription_jobs_quota_admission
before insert on public.transcription_jobs
for each row execute function private.guard_transcription_admission();

-- Repeated identical uploads. Cancelled and expired uploads never reached
-- transcription, so they do not count against the user.
create function private.guard_identical_upload()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_settings private.transcription_quota_settings;
begin
  select * into v_settings from private.transcription_quota_settings;
  if v_settings.singleton is null then
    raise exception 'transcription_admission_unavailable' using errcode = 'P0001';
  end if;
  if v_settings.mode <> 'enforce' then
    return new;
  end if;
  if (select count(*)
        from public.media_assets a
        join public.transcription_jobs j on j.id = a.job_id
       where a.user_id = new.user_id
         and a.original_filename = new.original_filename
         and a.declared_size_bytes = new.declared_size_bytes
         and a.created_at > now() - interval '24 hours'
         and not (j.status = 'FAILED'
                  and j.failure_code in ('UPLOAD_CANCELLED', 'UPLOAD_EXPIRED'))) >= v_settings.identical_submissions_per_day then
    raise exception 'duplicate_submission_limit' using errcode = 'P0001';
  end if;
  return new;
end;
$$;

create trigger media_assets_identical_upload
before insert on public.media_assets
for each row execute function private.guard_identical_upload();

-- ---------------------------------------------------------------------------
-- Charge before spend
-- ---------------------------------------------------------------------------
-- Returns null when the execution may send (its reservation exists or was just
-- made), otherwise the refusal reason. The caller holds the job's live claim
-- and has verified that p_attempt_id is that claim's RUNNING execution.
create function private.admit_transcription_usage(p_job_id uuid, p_attempt_id uuid)
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  v_user_id uuid;
  v_duration_ms integer;
  v_settings private.transcription_quota_settings;
  v_limits record;
  v_used record;
  v_seconds integer;
  v_day date := private.utc_day();
  v_month date := private.utc_month();
  v_reason text;
begin
  -- Once charged, an execution finishes regardless of later configuration: its
  -- remaining chunks and replays reuse the one reservation. A retry is a new
  -- execution that sends again, so it is admitted and charged again.
  if exists (select 1 from private.transcription_usage u where u.job_attempt_id = p_attempt_id) then
    return null;
  end if;

  -- 'off' records and refuses nothing. A missing row is not 'off': it falls
  -- through to the locked read below and refuses.
  if exists (select 1 from private.transcription_quota_settings s where s.mode = 'off') then
    return null;
  end if;

  -- The settings row lock serializes every new reservation, so the user and
  -- global check-then-insert below cannot race.
  select * into v_settings from private.transcription_quota_settings for update;
  if v_settings.singleton is null then
    v_reason := 'usage_unavailable';
  elsif v_settings.mode = 'off' then
    return null;
  elsif exists (select 1 from private.transcription_usage u where u.job_attempt_id = p_attempt_id) then
    return null;
  else
    select j.user_id, a.duration_ms into v_user_id, v_duration_ms
      from public.transcription_jobs j
      join public.media_assets a on a.job_id = j.id
     where j.id = p_job_id;
    if v_user_id is null or v_duration_ms is null or v_duration_ms <= 0
       or not exists (select 1 from public.profiles p where p.id = v_user_id) then
      v_reason := 'usage_unavailable';
    end if;
  end if;

  if v_reason is null then
    v_seconds := ceil(v_duration_ms / 1000.0)::integer;
    select * into v_limits from private.transcription_user_limits(v_user_id);
    select * into v_used from private.transcription_seconds_used(v_user_id, v_day, v_month);
    v_reason := case
      when v_seconds > v_limits.max_job_seconds then 'usage_duration_limit'
      when v_used.user_day + v_seconds > v_limits.daily_seconds
        or v_used.user_month + v_seconds > v_limits.monthly_seconds then 'usage_limit'
      when v_used.global_day + v_seconds > v_settings.global_daily_seconds
        or v_used.global_month + v_seconds > v_settings.global_monthly_seconds then 'usage_capacity_limit'
    end;
    if v_reason is null or v_settings.mode = 'observe' then
      insert into private.transcription_usage (
        job_attempt_id, job_id, user_id, seconds, day_utc, month_utc, mode, over_limit)
      values (p_attempt_id, p_job_id, v_user_id, v_seconds, v_day, v_month, v_settings.mode, v_reason);
      return null;
    end if;
  end if;

  insert into private.transcription_usage_refusals as r (day_utc, reason, refusals)
  values (v_day, v_reason, 1)
  on conflict (day_utc, reason) do update set refusals = r.refusals + 1;
  return v_reason;
end;
$$;

-- Phase 7 open_provider_request, unchanged except for the marked usage block.
create or replace function public.open_provider_request(
  p_job_id uuid,
  p_claim_token uuid,
  p_acquisition_id uuid,
  p_request_index integer,
  p_chunk_index integer,
  p_gate_key text,
  p_provider text,
  p_provider_model text,
  p_worker_id text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_attempt public.job_attempts;
  v_row private.job_attempt_provider_requests;
  v_admits boolean;
  v_execution_id uuid;
  v_usage_refusal text;
begin
  if p_job_id is null or p_request_index is null or p_request_index < 0
     or p_gate_key is null or p_provider is null or p_provider_model is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  v_execution_id := private.assert_job_claim(p_job_id, p_claim_token);

  select * into v_attempt from public.job_attempts a
   where a.acquisition_id = p_acquisition_id and a.job_id = p_job_id;
  if v_attempt.id is null or v_attempt.execution_id <> v_execution_id then
    raise exception 'claim_mismatch' using errcode = 'P0001';
  end if;
  if v_attempt.outcome <> 'RUNNING' then
    raise exception 'invalid_job_state' using errcode = 'P0001';
  end if;

  -- Current admission, not the admission that applied when the row was created.
  v_admits := private.gate_admits(p_gate_key, v_execution_id);

  select * into v_row from private.job_attempt_provider_requests r
   where r.job_attempt_id = v_attempt.id and r.request_index = p_request_index;

  if v_row.id is not null then
    if v_row.outcome <> 'RUNNING' then
      return jsonb_build_object('send_authorized', false, 'replayed', true,
        'already_closed', true, 'outcome', v_row.outcome,
        'request_index', p_request_index);
    end if;
    return jsonb_build_object('send_authorized', v_admits, 'replayed', true,
      'already_closed', false, 'request_index', p_request_index,
      'reason', case when v_admits then null else 'provider_gate_blocked' end);
  end if;

  if not v_admits then
    -- No row is created for a request that must not be sent.
    return jsonb_build_object('send_authorized', false, 'replayed', false,
      'already_closed', false, 'request_index', p_request_index,
      'reason', 'provider_gate_blocked');
  end if;

  -- S18-B: a transcription send (the job is TRANSCRIBING; source runs happen
  -- earlier) needs this execution's usage reservation, made in this transaction.
  if exists (select 1 from public.transcription_jobs j
              where j.id = p_job_id and j.status = 'TRANSCRIBING') then
    v_usage_refusal := private.admit_transcription_usage(p_job_id, v_attempt.id);
    if v_usage_refusal is not null then
      return jsonb_build_object('send_authorized', false, 'replayed', false,
        'already_closed', false, 'request_index', p_request_index,
        'reason', v_usage_refusal);
    end if;
  end if;

  insert into private.job_attempt_provider_requests (
    job_attempt_id, request_index, chunk_index, provider, provider_model, worker_id)
  values (v_attempt.id, p_request_index, p_chunk_index, p_provider, p_provider_model, p_worker_id)
  returning * into v_row;

  return jsonb_build_object('send_authorized', true, 'replayed', false,
    'already_closed', false, 'request_index', p_request_index);
end;
$$;

revoke execute on function public.open_provider_request(uuid, uuid, uuid, integer, integer, text, text, text, text)
  from public, anon, authenticated;
grant execute on function public.open_provider_request(uuid, uuid, uuid, integer, integer, text, text, text, text) to service_role;

-- ---------------------------------------------------------------------------
-- Settlement and reconciliation
-- ---------------------------------------------------------------------------
-- Settles one execution's reservation once that execution has ended. It is
-- released only when every request it opened was a definite provider refusal
-- (4XX or 429), which the provider does not bill. A 2XX answer the worker later
-- rejected, a 5XX, a timeout, an uncertain or still-RUNNING request, or an
-- execution that is gone all count as spent.
create function private.settle_transcription_usage(p_attempt_id uuid)
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  v_usage private.transcription_usage;
  v_outcome text;
  v_state text;
begin
  select * into v_usage from private.transcription_usage u
   where u.job_attempt_id = p_attempt_id and u.state = 'RESERVED' for update;
  if v_usage.job_attempt_id is null then
    return null;
  end if;
  select a.outcome into v_outcome from public.job_attempts a where a.id = p_attempt_id;
  if v_outcome = 'RUNNING' then
    return null;
  end if;
  v_state := case
    when v_outcome is not null and not exists (
      select 1 from private.job_attempt_provider_requests r
       where r.job_attempt_id = p_attempt_id
         and not (r.outcome = 'FAILED' and r.status_class in ('4XX', '429'))) then 'RELEASED'
    else 'CONSUMED'
  end;
  update private.transcription_usage set state = v_state, settled_at = now()
   where job_attempt_id = p_attempt_id;
  return v_state;
end;
$$;

create function private.settle_transcription_usage_on_execution_end()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  perform private.settle_transcription_usage(new.id);
  return null;
end;
$$;

-- Execution settlement is a one-way door (private.guard_job_attempts_write), so
-- this fires exactly once per execution.
create trigger job_attempts_settle_usage
after update of outcome on public.job_attempts
for each row
when (old.outcome = 'RUNNING' and new.outcome <> 'RUNNING')
execute function private.settle_transcription_usage_on_execution_end();

-- Repairs reservations whose execution ended or vanished without settling.
-- Idempotent.
create function private.reconcile_transcription_usage(p_limit integer default 500)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  v_attempt_id uuid;
  v_count integer := 0;
begin
  for v_attempt_id in
    select u.job_attempt_id
      from private.transcription_usage u
      left join public.job_attempts a on a.id = u.job_attempt_id
     where u.state = 'RESERVED'
       and (a.id is null or a.outcome <> 'RUNNING')
     order by u.reserved_at
     limit greatest(coalesce(p_limit, 500), 1)
  loop
    if private.settle_transcription_usage(v_attempt_id) is not null then
      v_count := v_count + 1;
    end if;
  end loop;
  return v_count;
end;
$$;

-- ---------------------------------------------------------------------------
-- One active job per account
-- ---------------------------------------------------------------------------
-- user_open_jobs bounds how much an account may queue (a 25-file batch);
-- user_active_jobs bounds how many of those a worker processes at once. It is
-- applied at acquisition, so a queued batch waits its turn instead of failing.
-- Null means no S18-B bound: the worker's own p_max_user_inflight applies.
create function private.transcription_active_job_limit(p_user_id uuid)
returns integer
language sql stable security definer set search_path = ''
as $$
  select l.active_jobs
    from private.transcription_quota_settings s
    cross join lateral private.transcription_user_limits(p_user_id) l
   where s.mode = 'enforce'
$$;

-- S12 acquire_next_transcription_job, unchanged except for the S18-B
-- active-job bound in the due-job filter and the locked recount after it.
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
  v_active_limit integer;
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
     ) < least(p_max_user_inflight,
               coalesce(private.transcription_active_job_limit(j.user_id), p_max_user_inflight))
   order by j.queued_at
   for update skip locked
   limit 1;

  if v_job.id is null then
    -- Nothing to do. Critically, the gate is left OPEN: a half-open probe is
    -- never created without a job for it to own.
    return jsonb_build_object('acquired', false, 'superseded', false, 'blocked', false,
      'reason', 'queue_empty');
  end if;

  -- S18-B: the filter above is a snapshot, so two workers could each pick a
  -- different job of the same account. Under enforcement the account's
  -- advisory lock serializes that decision and the recount is exact; only
  -- acquisitions take this lock, so it cannot deadlock with another path.
  -- The job simply stays QUEUED for a later poll.
  v_active_limit := private.transcription_active_job_limit(v_job.user_id);
  if v_active_limit is not null then
    perform pg_advisory_xact_lock(hashtextextended('s18b_active_jobs:' || v_job.user_id::text, 0));
    if (select count(*) from public.transcription_jobs k
         where k.user_id = v_job.user_id
           and k.id <> v_job.id
           and k.status = any (private.worker_job_statuses())) >= v_active_limit then
      return jsonb_build_object('acquired', false, 'superseded', false, 'blocked', false,
        'reason', 'queue_empty');
    end if;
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

-- ---------------------------------------------------------------------------
-- Failure codes (mirrors workers/transcription-worker/src/errors.ts)
-- ---------------------------------------------------------------------------
-- Limits are terminal: retrying cannot create quota. Unavailable accounting is
-- retryable so an operator can restore configuration without losing the job.
insert into private.worker_failure_codes (code, retryable) values
  ('TRANSCRIPTION_USAGE_LIMIT', false),
  ('TRANSCRIPTION_DURATION_LIMIT', false),
  ('TRANSCRIPTION_CAPACITY_LIMIT', false),
  ('TRANSCRIPTION_USAGE_UNAVAILABLE', true);

-- ---------------------------------------------------------------------------
-- Visibility
-- ---------------------------------------------------------------------------
-- The caller's own limits and usage. Global numbers are never exposed.
create function public.transcription_quota_status()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_settings private.transcription_quota_settings;
  v_limits record;
  v_used record;
  v_day date := private.utc_day();
  v_month date := private.utc_month();
  v_jobs_today bigint;
  v_open_jobs bigint;
begin
  if v_user_id is null then
    raise exception 'not_authenticated' using errcode = 'P0001';
  end if;
  select * into v_settings from private.transcription_quota_settings;
  if v_settings.singleton is null then
    return jsonb_build_object('available', false);
  end if;
  select * into v_limits from private.transcription_user_limits(v_user_id);
  select * into v_used from private.transcription_seconds_used(v_user_id, v_day, v_month);
  select count(*) into v_jobs_today from public.transcription_jobs j
   where j.user_id = v_user_id and j.created_at >= v_day::timestamp at time zone 'utc';
  select count(*) into v_open_jobs from public.transcription_jobs j
   where j.user_id = v_user_id and j.status not in ('COMPLETED', 'FAILED');
  return jsonb_build_object(
    'available', true,
    'enforced', v_settings.mode = 'enforce',
    'limits', jsonb_build_object(
      'daily_seconds', v_limits.daily_seconds,
      'monthly_seconds', v_limits.monthly_seconds,
      'max_job_seconds', v_limits.max_job_seconds,
      'daily_jobs', v_limits.daily_jobs,
      'open_jobs', v_limits.open_jobs,
      'active_jobs', v_limits.active_jobs),
    'used', jsonb_build_object(
      'day_seconds', v_used.user_day,
      'month_seconds', v_used.user_month,
      'jobs_today', v_jobs_today,
      'open_jobs', v_open_jobs),
    'capacity_available',
      v_used.global_day < v_settings.global_daily_seconds
      and v_used.global_month < v_settings.global_monthly_seconds
      and (select count(*) from public.transcription_jobs j
            where j.created_at >= v_day::timestamp at time zone 'utc') < v_settings.global_daily_jobs,
    'day_resets_at', (v_day + 1)::timestamp at time zone 'utc',
    'month_resets_at', (v_month + interval '1 month')::timestamp at time zone 'utc');
end;
$$;

-- Operator report: aggregates and pseudonymous ids only.
create function private.transcription_usage_report(p_days integer default 7)
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object(
    'settings', (select to_jsonb(s) - 'singleton' from private.transcription_quota_settings s),
    'active_overrides', (select count(*) from private.transcription_quota_overrides o where o.expires_at > now()),
    'open_reservations', (select count(*) from private.transcription_usage u where u.state = 'RESERVED'),
    'oldest_open_reservation_at', (select min(u.reserved_at) from private.transcription_usage u where u.state = 'RESERVED'),
    'month_seconds', (select coalesce(sum(u.seconds), 0) from private.transcription_usage u
                       where u.month_utc = private.utc_month() and u.state <> 'RELEASED'),
    'days', coalesce((
      select jsonb_agg(d order by d->>'day_utc' desc) from (
        select jsonb_build_object(
          'day_utc', u.day_utc,
          'reserved_seconds', sum(u.seconds) filter (where u.state = 'RESERVED'),
          'consumed_seconds', sum(u.seconds) filter (where u.state = 'CONSUMED'),
          'released_seconds', sum(u.seconds) filter (where u.state = 'RELEASED'),
          'executions', count(*),
          'jobs', count(distinct u.job_id),
          'over_limit_observed', count(*) filter (where u.over_limit is not null)) as d
          from private.transcription_usage u
         where u.day_utc > private.utc_day() - greatest(coalesce(p_days, 7), 1)
         group by u.day_utc) days), '[]'::jsonb),
    'refusals', coalesce((
      select jsonb_agg(jsonb_build_object('day_utc', r.day_utc, 'reason', r.reason, 'refusals', r.refusals)
                       order by r.day_utc desc, r.reason)
        from private.transcription_usage_refusals r
       where r.day_utc > private.utc_day() - greatest(coalesce(p_days, 7), 1)), '[]'::jsonb),
    'top_users_today', coalesce((
      select jsonb_agg(t order by (t->>'seconds')::bigint desc) from (
        select jsonb_build_object('user_id', u.user_id, 'seconds', sum(u.seconds),
                                  'jobs', count(distinct u.job_id)) as t
          from private.transcription_usage u
         where u.day_utc = private.utc_day() and u.state <> 'RELEASED'
         group by u.user_id
         order by sum(u.seconds) desc
         limit 10) top), '[]'::jsonb))
$$;

-- ---------------------------------------------------------------------------
-- Operator configuration (database owner only; audited)
-- ---------------------------------------------------------------------------
create function private.configure_transcription_quotas(p_changes jsonb, p_reason text)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_key text;
  v_settings private.transcription_quota_settings;
begin
  if p_changes is null or jsonb_typeof(p_changes) <> 'object' or p_changes = '{}'::jsonb then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;
  for v_key in select jsonb_object_keys(p_changes) loop
    if v_key not in ('mode', 'user_daily_seconds', 'user_monthly_seconds', 'max_job_seconds',
                     'user_daily_jobs', 'user_open_jobs', 'user_active_jobs', 'identical_submissions_per_day',
                     'global_daily_seconds', 'global_monthly_seconds', 'global_daily_jobs') then
      raise exception 'invalid_request' using errcode = 'P0001';
    end if;
  end loop;
  select * into v_settings from private.transcription_quota_settings for update;
  if v_settings.singleton is null then
    insert into private.transcription_quota_settings default values;
    select * into v_settings from private.transcription_quota_settings for update;
  end if;
  v_settings := jsonb_populate_record(v_settings, p_changes);
  update private.transcription_quota_settings s set
    mode = v_settings.mode,
    user_daily_seconds = v_settings.user_daily_seconds,
    user_monthly_seconds = v_settings.user_monthly_seconds,
    max_job_seconds = v_settings.max_job_seconds,
    user_daily_jobs = v_settings.user_daily_jobs,
    user_open_jobs = v_settings.user_open_jobs,
    user_active_jobs = v_settings.user_active_jobs,
    identical_submissions_per_day = v_settings.identical_submissions_per_day,
    global_daily_seconds = v_settings.global_daily_seconds,
    global_monthly_seconds = v_settings.global_monthly_seconds,
    global_daily_jobs = v_settings.global_daily_jobs,
    updated_at = now()
   where s.singleton;
  insert into private.transcription_quota_audit (action, changes, reason)
  values ('configure', p_changes, p_reason);
  return (select to_jsonb(s) - 'singleton' from private.transcription_quota_settings s);
end;
$$;

create function private.set_transcription_quota_override(
  p_user_id uuid, p_limits jsonb, p_expires_at timestamptz, p_reason text
)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_key text;
  v_row private.transcription_quota_overrides;
begin
  if p_user_id is null or p_expires_at is null or p_expires_at <= now()
     or p_limits is null or jsonb_typeof(p_limits) <> 'object' then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;
  for v_key in select jsonb_object_keys(p_limits) loop
    if v_key not in ('user_daily_seconds', 'user_monthly_seconds', 'max_job_seconds',
                     'user_daily_jobs', 'user_open_jobs', 'user_active_jobs') then
      raise exception 'invalid_request' using errcode = 'P0001';
    end if;
  end loop;
  v_row := jsonb_populate_record(null::private.transcription_quota_overrides, p_limits);
  insert into private.transcription_quota_overrides (
    user_id, user_daily_seconds, user_monthly_seconds, max_job_seconds,
    user_daily_jobs, user_open_jobs, user_active_jobs, expires_at, reason)
  values (p_user_id, v_row.user_daily_seconds, v_row.user_monthly_seconds, v_row.max_job_seconds,
    v_row.user_daily_jobs, v_row.user_open_jobs, v_row.user_active_jobs, p_expires_at, p_reason)
  on conflict (user_id) do update set
    user_daily_seconds = excluded.user_daily_seconds,
    user_monthly_seconds = excluded.user_monthly_seconds,
    max_job_seconds = excluded.max_job_seconds,
    user_daily_jobs = excluded.user_daily_jobs,
    user_open_jobs = excluded.user_open_jobs,
    user_active_jobs = excluded.user_active_jobs,
    expires_at = excluded.expires_at,
    reason = excluded.reason,
    created_at = now();
  insert into private.transcription_quota_audit (action, subject_user_id, changes, reason)
  values ('override_set', p_user_id, p_limits || jsonb_build_object('expires_at', p_expires_at), p_reason);
end;
$$;

create function private.clear_transcription_quota_override(p_user_id uuid, p_reason text)
returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  delete from private.transcription_quota_overrides where user_id = p_user_id;
  if not found then
    return false;
  end if;
  insert into private.transcription_quota_audit (action, subject_user_id, changes, reason)
  values ('override_cleared', p_user_id, '{}'::jsonb, p_reason);
  return true;
end;
$$;

-- ---------------------------------------------------------------------------
-- Privileges
-- ---------------------------------------------------------------------------
revoke all on function private.utc_day(), private.utc_month(),
  private.transcription_user_limits(uuid),
  private.transcription_seconds_used(uuid, date, date),
  private.guard_transcription_admission(), private.guard_identical_upload(),
  private.transcription_active_job_limit(uuid),
  private.admit_transcription_usage(uuid, uuid), private.settle_transcription_usage(uuid),
  private.settle_transcription_usage_on_execution_end(), private.reconcile_transcription_usage(integer),
  private.transcription_usage_report(integer),
  private.configure_transcription_quotas(jsonb, text),
  private.set_transcription_quota_override(uuid, jsonb, timestamptz, text),
  private.clear_transcription_quota_override(uuid, text)
  from public, anon, authenticated, service_role;

revoke all on function public.transcription_quota_status() from public, anon, authenticated, service_role;
grant execute on function public.transcription_quota_status() to authenticated;
