-- Bind provider health to the durable request that actually used the gate.
-- Historical rows have no account label and deliberately remain unbound.
alter table private.job_attempt_provider_requests add column gate_key text
  check (gate_key is null or gate_key ~ '^[a-z0-9][a-z0-9_.-]{0,31}:[A-Za-z0-9._:-]{1,64}:[a-z0-9][a-z0-9_-]{0,31}$');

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
     or p_gate_key is null or p_provider is null or p_provider_model is null
     or p_gate_key !~ '^[a-z0-9][a-z0-9_.-]{0,31}:[A-Za-z0-9._:-]{1,64}:[a-z0-9][a-z0-9_-]{0,31}$'
     or left(p_gate_key, length(p_provider || ':' || p_provider_model || ':'))
        <> p_provider || ':' || p_provider_model || ':' then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;
  perform private.assert_non_secret_account_ref(split_part(p_gate_key, ':', 3));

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
    if v_row.gate_key is distinct from p_gate_key then
      raise exception 'invalid_request' using errcode = 'P0001';
    end if;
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
    job_attempt_id, request_index, chunk_index, provider, provider_model, worker_id, gate_key)
  values (v_attempt.id, p_request_index, p_chunk_index, p_provider, p_provider_model, p_worker_id, p_gate_key)
  returning * into v_row;

  return jsonb_build_object('send_authorized', true, 'replayed', false,
    'already_closed', false, 'request_index', p_request_index);
end;
$$;

revoke execute on function public.open_provider_request(uuid, uuid, uuid, integer, integer, text, text, text, text)
  from public, anon, authenticated;
grant execute on function public.open_provider_request(uuid, uuid, uuid, integer, integer, text, text, text, text) to service_role;


-- Fires only on the one durable close, including recovery of uncertain sends.
-- A stale successful request must never close a newer OPEN circuit.
create function private.complete_provider_gate_request() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_execution uuid;
  v_probe boolean;
begin
  if new.gate_key is null then return null; end if;
  select a.execution_id into v_execution from public.job_attempts a where a.id = new.job_attempt_id;
  -- Serialize with acquisition and all other closes for this gate.
  insert into private.provider_gate(gate_key) values(new.gate_key) on conflict do nothing;
  select g.state = 'HALF_OPEN' and g.probe_execution_id = v_execution into v_probe
    from private.provider_gate g where g.gate_key = new.gate_key for update;
  if new.outcome = 'SUCCEEDED' then
    if v_probe then perform private.close_provider_gate(new.gate_key); end if;
  elsif new.status_class = '429' then
    perform private.trip_provider_gate(new.gate_key, 'RATE_LIMITED');
  elsif new.status_class in ('5XX', 'TIMEOUT', 'NETWORK') or v_probe then
    perform private.trip_provider_gate(new.gate_key, 'UNAVAILABLE');
  end if;
  -- Generic 4XX cannot distinguish bad input from bad credentials; do not
  -- turn a user's rejected request into a provider-wide authentication outage.
  return null;
end;
$$;
revoke execute on function private.complete_provider_gate_request() from public, anon, authenticated, service_role;
create trigger provider_request_complete_gate
after update of outcome on private.job_attempt_provider_requests
for each row when (old.outcome = 'RUNNING' and new.outcome <> 'RUNNING')
execute function private.complete_provider_gate_request();

-- Attempts may use more than one provider and account. Read cooldowns from
-- their actual requests, never a nullable provider/model prefix across accounts.
create or replace function private.settle_attempt(
  p_attempt public.job_attempts,
  p_job public.transcription_jobs,
  p_retry_after_ms integer default null
)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  v_attempt public.job_attempts := p_attempt;
  v_counts boolean;
  v_class text;
  v_outcome text;
  v_next timestamptz;
begin
  if p_job.status = 'FINALIZING' then
    -- The one state that must be left alone: only reconciliation may resolve it.
    return jsonb_build_object('settled', false, 'reason', 'finalize_unresolved',
      'job_status', p_job.status, 'attempt', private.job_attempt_json(v_attempt));
  end if;

  if p_job.status = any (private.worker_job_statuses()) then
    return jsonb_build_object('settled', false, 'reason', 'job_still_executing',
      'job_status', p_job.status, 'attempt', private.job_attempt_json(v_attempt));
  end if;

  if p_job.status = 'COMPLETED' then
    v_outcome := 'COMPLETED'; v_class := 'SUCCESS'; v_counts := false;
  elsif p_job.status = 'FAILED' then
    v_outcome := 'FAILED'; v_class := 'BUDGET'; v_counts := true;
  elsif p_job.status = 'FAILED_RETRYABLE' then
    if p_job.failure_code = any (private.deferral_failure_codes()) then
      v_outcome := case when p_job.failure_code = 'WORKER_RELEASED' then 'RELEASED'
                        else 'FAILED_RETRYABLE' end;
      v_class := 'DEFERRAL'; v_counts := false;
    else
      v_outcome := 'FAILED_RETRYABLE'; v_class := 'BUDGET'; v_counts := true;
    end if;
  else
    return jsonb_build_object('settled', false, 'reason', 'job_not_settleable',
      'job_status', p_job.status, 'attempt', private.job_attempt_json(v_attempt));
  end if;

  v_attempt := private.close_execution(v_attempt.id, v_outcome, p_job.failure_code, v_class, v_counts);

  -- Retry timing, by failure class, written exactly once.
  if p_job.status = 'FAILED_RETRYABLE' then
    select j.* into p_job from public.transcription_jobs j where j.id = p_job.id;
    if v_class = 'BUDGET' then
      v_next := private.budget_backoff_at(p_job.id, p_job.retry_budget_used,
                                          coalesce(v_attempt.ended_at, now()));
    elsif p_job.failure_code = 'WORKER_RELEASED' then
      v_next := coalesce(v_attempt.ended_at, now())
                + make_interval(secs => private.deferral_floor_seconds());
    else
      -- Provider deferral: respect the provider's own window.
      v_next := greatest(
        coalesce(v_attempt.ended_at, now()) + make_interval(secs => private.deferral_floor_seconds()),
        coalesce((select max(g.blocked_until) from private.job_attempt_provider_requests r
                     join private.provider_gate g on g.gate_key = r.gate_key
                    where r.job_attempt_id = v_attempt.id),
                 coalesce(v_attempt.ended_at, now())));
      if p_retry_after_ms is not null and p_retry_after_ms >= 0 then
        v_next := greatest(v_next, now() + make_interval(secs => ceil(p_retry_after_ms::numeric / 1000.0)));
      end if;
    end if;

    update public.transcription_jobs
       set next_attempt_at = v_next
     where id = p_job.id and next_attempt_at is null;
  end if;

  -- Source-media retention: only for terminal states, only once.
  perform private.schedule_media_retention(p_job.id, p_job.status);

  if p_job.status in ('COMPLETED', 'FAILED') then
    perform private.neutralize_claim(p_job.id);
  else
    perform private.discard_claim(p_job.id);
  end if;

  return jsonb_build_object('settled', true, 'job_status', p_job.status,
    'attempt', private.job_attempt_json(v_attempt),
    'next_attempt_at', (select j.next_attempt_at from public.transcription_jobs j where j.id = p_job.id));
end;
$$;

revoke execute on function private.settle_attempt(public.job_attempts, public.transcription_jobs, integer)
  from public, anon, authenticated, service_role;

