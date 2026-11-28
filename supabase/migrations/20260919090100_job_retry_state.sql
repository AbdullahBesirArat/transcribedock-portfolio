-- Phase 7 B3/B4/B5 — durable retry state, the two missing transitions and the
-- recovery failure codes.
--
-- Design notes:
--   * Three counters, never one overloaded integer:
--       executions        - how many times a worker actually acquired this job;
--       retry_budget_used - executions that consumed the user's retry budget;
--       deferrals         - executions deferred for operator/provider reasons.
--     The check constraint makes miscounting structurally impossible.
--   * executions is assigned AT ACQUISITION. Requeueing increments nothing.
--   * The Phase 3 write guard binds only failure_code, queued_at,
--     upload_expires_at and claimed_at to a status transition, so these
--     accounting columns can be written without one. Settlement therefore never
--     transitions a job; Phase 5 keeps sole ownership of status.

alter table public.transcription_jobs
  add column executions integer not null default 0
    check (executions between 0 and 1000),
  add column retry_budget_used integer not null default 0
    check (retry_budget_used between 0 and 100),
  add column deferrals integer not null default 0
    check (deferrals between 0 and 1000),
  add column next_attempt_at timestamptz,
  add column last_execution_at timestamptz,
  add constraint transcription_jobs_budget_le_executions
    check (retry_budget_used + deferrals <= executions);

comment on column public.transcription_jobs.executions is
  'Worker acquisitions of this job. Assigned at acquisition; never incremented by requeue.';
comment on column public.transcription_jobs.retry_budget_used is
  'Executions that consumed the retry budget. Exhaustion sends the job terminal.';
comment on column public.transcription_jobs.deferrals is
  'Executions deferred for provider/operator reasons, which must not burn the user budget.';

create index transcription_jobs_queue_idx
  on public.transcription_jobs (queued_at)
  where status = 'QUEUED';

create index transcription_jobs_retry_due_idx
  on public.transcription_jobs (next_attempt_at)
  where status = 'FAILED_RETRYABLE';

-- ---------------------------------------------------------------------------
-- B4 — the two transitions Phase 5 deliberately left out
-- ---------------------------------------------------------------------------
insert into private.job_status_transitions (from_status, to_status) values
  ('FAILED_RETRYABLE', 'QUEUED'),
  ('FAILED_RETRYABLE', 'FAILED');

-- ---------------------------------------------------------------------------
-- B5 — recovery failure codes
--
-- WORKER_FINALIZE_UNRESOLVED is deliberately still ABSENT. A worker must never
-- be able to persist it: an unresolved finalize could contradict a COMPLETED
-- transaction that is still in flight. Reconciliation writes
-- WORKER_FINALIZE_ABANDONED instead, and only after proving no commit occurred.
-- ---------------------------------------------------------------------------
insert into private.worker_failure_codes (code, retryable) values
  ('WORKER_LEASE_EXPIRED', true),
  ('WORKER_FINALIZE_ABANDONED', true),
  ('WORKER_RELEASED', true),
  ('WORKER_BUDGET_EXHAUSTED', false);

-- ---------------------------------------------------------------------------
-- Retry policy constants
-- ---------------------------------------------------------------------------
create function private.max_retry_budget() returns integer
language sql immutable set search_path = '' as $$ select 5 $$;

create function private.max_deferrals() returns integer
language sql immutable set search_path = '' as $$ select 50 $$;

create function private.retry_base_seconds() returns integer
language sql immutable set search_path = '' as $$ select 30 $$;

create function private.retry_cap_seconds() returns integer
language sql immutable set search_path = '' as $$ select 3600 $$;

-- Minimum pause before a deferred job may be picked up again, so a deferral
-- cannot hot-loop even if the provider gate is somehow clear.
create function private.deferral_floor_seconds() returns integer
language sql immutable set search_path = '' as $$ select 5 $$;

revoke execute on function private.max_retry_budget() from public, anon, authenticated, service_role;
revoke execute on function private.max_deferrals() from public, anon, authenticated, service_role;
revoke execute on function private.retry_base_seconds() from public, anon, authenticated, service_role;
revoke execute on function private.retry_cap_seconds() from public, anon, authenticated, service_role;
revoke execute on function private.deferral_floor_seconds() from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Deterministic, replay-stable backoff
--
-- Jitter is derived from (job_id, budget_index) rather than random(), and the
-- delay is anchored to a durable timestamp rather than now(). Replaying the
-- same recovery therefore yields a byte-identical deadline: the scheduler can
-- be invoked twice without moving a job's retry time.
-- ---------------------------------------------------------------------------
create function private.retry_jitter_ratio(p_job_id uuid, p_index integer)
returns numeric
language sql
immutable
set search_path = ''
as $$
  -- Top 32 bits of sha256(job_id:index) mapped into [0.75, 1.25].
  select 0.75 + 0.5 * (
    (get_byte(d, 0)::numeric * 16777216
     + get_byte(d, 1)::numeric * 65536
     + get_byte(d, 2)::numeric * 256
     + get_byte(d, 3)::numeric) / 4294967295.0
  )
  from (
    select sha256(convert_to(p_job_id::text || ':' || p_index::text, 'UTF8')) as d
  ) s
$$;

revoke execute on function private.retry_jitter_ratio(uuid, integer) from public, anon, authenticated, service_role;

-- Budget-consuming backoff. p_index is 1-based (the value of retry_budget_used
-- AFTER it was incremented), so the first retry uses 2^0 and the exponent is
-- never negative.
create function private.budget_backoff_at(
  p_job_id uuid,
  p_index integer,
  p_anchor timestamptz
)
returns timestamptz
language sql
stable
set search_path = ''
as $$
  select p_anchor + make_interval(secs =>
    least(
      private.retry_base_seconds()::numeric * (2 ^ greatest(p_index - 1, 0)),
      private.retry_cap_seconds()::numeric
    ) * private.retry_jitter_ratio(p_job_id, p_index)
  )
$$;

revoke execute on function private.budget_backoff_at(uuid, integer, timestamptz) from public, anon, authenticated, service_role;
