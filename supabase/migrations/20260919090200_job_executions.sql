-- Phase 7 — durable execution records and the provider-request ledger.
--
-- Design notes:
--   * public.job_attempts is one row per ACQUISITION, not per requeue. The
--     worker-generated acquisition_id makes "at most one execution per
--     acquisition identity" a database invariant, so an ambiguous acquire
--     response can always be resolved by replaying the same request.
--   * The provider-request ledger is PRIVATE. There is no Phase 7 product
--     requirement for a user to see provider/model, HTTP classification,
--     transport retries, uncertain state or usage internals, so it gets the
--     least privilege that still works.
--   * The ledger is the source of truth for provider accounting; the counters
--     on job_attempts are derived aggregates, incremented only by the call that
--     actually performs the RUNNING -> terminal transition.
--   * A ledger row is written BEFORE the provider request is sent, so a crash
--     leaves a RUNNING row that the reaper can honestly resolve to UNCERTAIN
--     rather than losing the fact that money may have been spent.

create table public.job_attempts (
  id uuid primary key default gen_random_uuid(),
  job_id uuid not null,
  user_id uuid not null,
  -- Worker-generated before the RPC. The unique constraint is what makes
  -- acquisition idempotent under response loss.
  acquisition_id uuid not null,
  execution_number integer not null check (execution_number > 0),
  execution_id uuid not null,
  provider text,
  provider_model text,
  outcome text not null default 'RUNNING'
    check (outcome in ('RUNNING', 'COMPLETED', 'FAILED', 'FAILED_RETRYABLE', 'ABANDONED', 'RELEASED')),
  failure_code text,
  -- Defaults to true so an execution that never closes (hard crash) correctly
  -- consumes budget once the reaper settles it. May be downgraded exactly once,
  -- while still RUNNING, for deferral classes.
  counts_toward_retry_limit boolean not null default true,
  classification text check (classification in ('BUDGET', 'DEFERRAL', 'SUCCESS')),
  started_at timestamptz not null default now(),
  ended_at timestamptz,
  media_duration_ms integer check (media_duration_ms is null or media_duration_ms > 0),
  chunk_count integer check (chunk_count is null or chunk_count >= 0),
  provider_request_count integer not null default 0 check (provider_request_count >= 0),
  provider_usage_rollup jsonb,
  -- Accounting hooks only. Phase 7 never writes these: pricing is not validated
  -- and a guessed estimate would be worse than an honest null.
  cost_estimate_micros bigint,
  cost_basis text,
  constraint job_attempts_acquisition_key unique (acquisition_id),
  constraint job_attempts_execution_key unique (execution_id),
  constraint job_attempts_number_key unique (job_id, execution_number),
  constraint job_attempts_terminal_has_end
    check (outcome = 'RUNNING' or ended_at is not null),
  constraint job_attempts_job_fkey
    foreign key (job_id, user_id) references public.transcription_jobs (id, user_id) on delete cascade
);

comment on table public.job_attempts is
  'One row per worker acquisition. Owner-readable so the product can report honest retry status; low-level provider telemetry lives in the private ledger instead.';
comment on column public.job_attempts.acquisition_id is
  'Worker-generated identity. Replaying an acquire with the same value returns the same execution instead of claiming a second job.';
comment on column public.job_attempts.provider_request_count is
  'Derived aggregate. private.job_attempt_provider_requests is authoritative.';

create index job_attempts_job_idx on public.job_attempts (job_id, execution_number desc);
create index job_attempts_running_idx on public.job_attempts (job_id) where outcome = 'RUNNING';

alter table public.job_attempts enable row level security;

create policy job_attempts_select_own on public.job_attempts
  for select to authenticated
  using ((select auth.uid()) = user_id);

-- No INSERT/UPDATE/DELETE policy: only SECURITY DEFINER RPCs write here.
revoke all on table public.job_attempts from anon;
grant select on table public.job_attempts to authenticated;

-- ---------------------------------------------------------------------------
-- private.job_attempt_provider_requests — least privilege by default
-- ---------------------------------------------------------------------------
create table private.job_attempt_provider_requests (
  id uuid primary key default gen_random_uuid(),
  job_attempt_id uuid not null references public.job_attempts (id) on delete cascade,
  request_index integer not null check (request_index >= 0),
  chunk_index integer check (chunk_index is null or chunk_index >= 0),
  provider text not null,
  provider_model text not null,
  worker_id text,
  started_at timestamptz not null default now(),
  ended_at timestamptz,
  outcome text not null default 'RUNNING'
    check (outcome in ('RUNNING', 'SUCCEEDED', 'FAILED', 'UNCERTAIN')),
  status_class text
    check (status_class is null or status_class in ('2XX', '4XX', '429', '5XX', 'TIMEOUT', 'NETWORK', 'ABORTED')),
  -- The Phase 5 adapter may make several HTTP sends inside one logical provider
  -- call. This counts them; it does not promise a row per low-level send.
  transport_retries integer not null default 0 check (transport_retries >= 0),
  response_uncertain boolean not null default false,
  usage jsonb,
  constraint japr_request_key unique (job_attempt_id, request_index),
  constraint japr_terminal_has_end check (outcome = 'RUNNING' or ended_at is not null)
);

comment on table private.job_attempt_provider_requests is
  'Authoritative per-logical-provider-request ledger. One row per logical request; transport_retries counts internal HTTP attempts. Never stores a provider secret, transcript text, audio, or a signed URL.';

create index japr_attempt_idx on private.job_attempt_provider_requests (job_attempt_id, request_index);
create index japr_running_idx on private.job_attempt_provider_requests (job_attempt_id) where outcome = 'RUNNING';

alter table private.job_attempt_provider_requests enable row level security;
revoke all on table private.job_attempt_provider_requests from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Usage allow-list
--
-- The raw provider response body contains the transcript. Only a small numeric
-- projection is ever stored, and the database refuses anything else rather than
-- trusting the worker to have filtered correctly.
-- ---------------------------------------------------------------------------
create function private.valid_provider_usage(p_usage jsonb)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select p_usage is null or (
    jsonb_typeof(p_usage) = 'object'
    and pg_column_size(p_usage) <= 1024
    and not exists (
      select 1 from jsonb_each(p_usage) as e(key, value)
      where e.key not in ('type', 'seconds', 'input_tokens', 'output_tokens', 'total_tokens')
         or jsonb_typeof(e.value) not in ('number', 'string')
         or (e.key = 'type' and (jsonb_typeof(e.value) <> 'string' or length(e.value #>> '{}') > 32))
         or (e.key <> 'type' and jsonb_typeof(e.value) <> 'number')
    )
  );
$$;

revoke execute on function private.valid_provider_usage(jsonb) from public, anon, authenticated, service_role;

alter table private.job_attempt_provider_requests
  add constraint japr_usage_allowlist check (private.valid_provider_usage(usage));

alter table public.job_attempts
  add constraint job_attempts_usage_rollup_allowlist check (private.valid_provider_usage(provider_usage_rollup));

-- ---------------------------------------------------------------------------
-- Append-only guards
-- ---------------------------------------------------------------------------
create function private.guard_job_attempts_write()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'DELETE' then
    raise exception 'job_attempts_append_only' using errcode = '42501';
  end if;

  if (new.id, new.job_id, new.user_id, new.acquisition_id, new.execution_number,
      new.execution_id, new.started_at) is distinct from
     (old.id, old.job_id, old.user_id, old.acquisition_id, old.execution_number,
      old.execution_id, old.started_at) then
    raise exception 'job_attempts_identity_immutable' using errcode = '42501';
  end if;

  -- Settlement is a one-way door: only RUNNING may change, and only once.
  if old.outcome <> 'RUNNING' and new.outcome is distinct from old.outcome then
    raise exception 'job_attempts_already_settled' using errcode = '42501';
  end if;

  if old.outcome <> 'RUNNING'
     and (new.counts_toward_retry_limit is distinct from old.counts_toward_retry_limit
          or new.classification is distinct from old.classification
          or new.failure_code is distinct from old.failure_code
          or new.ended_at is distinct from old.ended_at) then
    raise exception 'job_attempts_already_settled' using errcode = '42501';
  end if;

  return new;
end;
$$;

revoke execute on function private.guard_job_attempts_write() from public, anon, authenticated, service_role;

create trigger job_attempts_guard_write
  before update or delete on public.job_attempts
  for each row execute function private.guard_job_attempts_write();

create function private.guard_japr_write()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'DELETE' then
    raise exception 'provider_request_append_only' using errcode = '42501';
  end if;

  if (new.id, new.job_attempt_id, new.request_index, new.chunk_index,
      new.provider, new.provider_model, new.started_at) is distinct from
     (old.id, old.job_attempt_id, old.request_index, old.chunk_index,
      old.provider, old.provider_model, old.started_at) then
    raise exception 'provider_request_identity_immutable' using errcode = '42501';
  end if;

  -- The single permitted transition: RUNNING -> terminal, exactly once.
  if old.outcome <> 'RUNNING' then
    raise exception 'provider_request_already_closed' using errcode = '42501';
  end if;

  return new;
end;
$$;

revoke execute on function private.guard_japr_write() from public, anon, authenticated, service_role;

create trigger japr_guard_write
  before update or delete on private.job_attempt_provider_requests
  for each row execute function private.guard_japr_write();

-- Operator view: the derived aggregate must always agree with the ledger.
--
-- Only CLOSED requests are compared. provider_request_count is incremented by
-- the call that performs the RUNNING -> terminal transition, so a request that
-- is still in flight is legitimately counted in neither.
create view private.attempt_aggregate_drift as
  select a.id as job_attempt_id,
         a.job_id,
         a.provider_request_count as recorded_count,
         count(r.id) filter (where r.outcome <> 'RUNNING') as ledger_count
    from public.job_attempts a
    left join private.job_attempt_provider_requests r on r.job_attempt_id = a.id
   group by a.id, a.job_id, a.provider_request_count
  having a.provider_request_count <> count(r.id) filter (where r.outcome <> 'RUNNING');

revoke all on private.attempt_aggregate_drift from public, anon, authenticated, service_role;
