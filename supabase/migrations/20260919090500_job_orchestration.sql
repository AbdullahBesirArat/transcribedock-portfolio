-- Phase 7 — orchestration RPCs.
--
-- Every durable effect here is keyed by an identity the WORKER generated before
-- the call, so an ambiguous response is always resolved by replaying the same
-- request rather than by minting a new one.
--
-- Phase 5 objects are untouched. finalize_transcription and
-- fail_transcription_job keep sole ownership of the status transition;
-- settlement only closes the execution, applies accounting and settles the
-- claim. That is legal because the Phase 3 guard binds only failure_code,
-- queued_at, upload_expires_at and claimed_at to a status change.

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

-- Requeue helper: QUEUED requires claimed_at IS NULL, and private.transition_job
-- does not clear it. Sibling of the Phase 5 private.transition_job_claimed.
create function private.transition_job_requeued(p_job_id uuid, p_reason text)
returns public.transcription_jobs
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
begin
  perform private.set_job_transition_context('system', p_reason);

  update public.transcription_jobs
     set status = 'QUEUED',
         failure_code = null,
         claimed_at = null,
         queued_at = now(),
         next_attempt_at = null
   where id = p_job_id
  returning * into v_job;

  perform private.clear_job_transition_context();

  if v_job.id is null then
    raise exception 'job_not_found' using errcode = 'P0002';
  end if;

  return v_job;
end;
$$;

revoke execute on function private.transition_job_requeued(uuid, text) from public, anon, authenticated, service_role;

create function private.deferral_failure_codes()
returns text[]
language sql immutable set search_path = ''
as $$
  select array[
    'TRANSCRIPTION_RATE_LIMITED',
    'TRANSCRIPTION_AUTH_FAILED',
    'TRANSCRIPTION_QUOTA_EXCEEDED',
    'WORKER_RELEASED'
  ]::text[]
$$;

revoke execute on function private.deferral_failure_codes() from public, anon, authenticated, service_role;

create function private.job_attempt_json(a public.job_attempts)
returns jsonb
language sql stable set search_path = ''
as $$
  select jsonb_build_object(
    'job_attempt_id', a.id, 'job_id', a.job_id,
    'acquisition_id', a.acquisition_id, 'execution_id', a.execution_id,
    'execution_number', a.execution_number, 'outcome', a.outcome,
    'failure_code', a.failure_code, 'classification', a.classification,
    'counts_toward_retry_limit', a.counts_toward_retry_limit,
    'provider_request_count', a.provider_request_count,
    'started_at', a.started_at, 'ended_at', a.ended_at)
$$;

revoke execute on function private.job_attempt_json(public.job_attempts) from public, anon, authenticated, service_role;

-- Closes one execution exactly once and applies accounting in the same branch
-- that performed the RUNNING -> terminal transition. Replay-safe by construction:
-- if the CAS matches no row, nothing is counted.
create function private.close_execution(
  p_attempt_id uuid,
  p_outcome text,
  p_failure_code text,
  p_classification text,
  p_counts boolean
)
returns public.job_attempts
language plpgsql
set search_path = ''
as $$
declare
  v_attempt public.job_attempts;
begin
  update public.job_attempts
     set outcome = p_outcome,
         failure_code = p_failure_code,
         classification = p_classification,
         counts_toward_retry_limit = p_counts,
         ended_at = now()
   where id = p_attempt_id
     and outcome = 'RUNNING'
  returning * into v_attempt;

  if v_attempt.id is null then
    -- Already settled: return the authoritative row, count nothing.
    select * into v_attempt from public.job_attempts where id = p_attempt_id;
    return v_attempt;
  end if;

  -- Any provider request still open when the execution ends had an unknown
  -- outcome. Recording it as UNCERTAIN is honest; inventing a result is not.
  -- These still count as requests: the provider may already have been paid.
  with closed as (
    update private.job_attempt_provider_requests
       set outcome = 'UNCERTAIN', response_uncertain = true, ended_at = now()
     where job_attempt_id = p_attempt_id
       and outcome = 'RUNNING'
    returning 1
  )
  update public.job_attempts
     set provider_request_count = provider_request_count + (select count(*) from closed)
   where id = p_attempt_id;

  update public.transcription_jobs
     set retry_budget_used = retry_budget_used + case when p_counts then 1 else 0 end,
         deferrals = deferrals + case when p_classification = 'DEFERRAL' then 1 else 0 end
   where id = v_attempt.job_id;

  return v_attempt;
end;
$$;

revoke execute on function private.close_execution(uuid, text, text, text, boolean) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- public.acquire_next_transcription_job
-- ---------------------------------------------------------------------------

-- The answer to "this acquisition identity already exists": either the same
-- execution it created, or a supersession if the claim has since been recycled.
-- Returns null when the identity has never been used.
create function private.acquire_replay_json(p_acquisition_id uuid, p_claim_token uuid)
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
declare
  v_attempt public.job_attempts;
  v_claim private.transcription_job_claims;
  v_job public.transcription_jobs;
  v_asset public.media_assets;
begin
  select * into v_attempt from public.job_attempts a where a.acquisition_id = p_acquisition_id;
  if v_attempt.id is null then
    return null;
  end if;

  select c.* into v_claim from private.transcription_job_claims c where c.job_id = v_attempt.job_id;
  if v_claim.job_id is null
     or v_claim.neutralized_at is not null
     or v_claim.claim_token_hash <> private.claim_token_hash(p_claim_token)
     or v_claim.execution_id <> v_attempt.execution_id then
    -- Reaped, requeued or settled since. The worker must abandon this identity
    -- rather than mutate a job it no longer owns.
    return jsonb_build_object('acquired', false, 'superseded', true,
      'acquisition_id', p_acquisition_id, 'job_id', v_attempt.job_id);
  end if;

  select j.* into v_job from public.transcription_jobs j where j.id = v_attempt.job_id;
  select a2.* into v_asset from public.media_assets a2 where a2.job_id = v_job.id;

  return jsonb_build_object(
    'acquired', true, 'replayed', true, 'superseded', false,
    'job_id', v_job.id, 'status', v_job.status,
    'acquisition_id', p_acquisition_id,
    'execution_id', v_attempt.execution_id,
    'execution_number', v_attempt.execution_number,
    'claimed_at', v_claim.claimed_at,
    'is_probe', coalesce((select g.probe_execution_id = v_attempt.execution_id
                            from private.provider_gate g
                           where g.probe_execution_id = v_attempt.execution_id), false),
    'source', private.media_source_json(v_job, v_asset));
end;
$$;

revoke execute on function private.acquire_replay_json(uuid, uuid) from public, anon, authenticated, service_role;

create function public.acquire_next_transcription_job(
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
  if v_asset.id is null or v_asset.upload_completed_at is null then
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

revoke execute on function public.acquire_next_transcription_job(uuid, uuid, text, text, integer, integer)
  from public, anon, authenticated;
grant execute on function public.acquire_next_transcription_job(uuid, uuid, text, text, integer, integer) to service_role;

-- ---------------------------------------------------------------------------
-- public.open_provider_request
--
-- Returns an explicit send authorization. A replayed open of a still-RUNNING
-- row RE-EVALUATES the current gate: if the gate tripped in the meantime the
-- worker must not send, even though its row already exists.
-- ---------------------------------------------------------------------------
create function public.open_provider_request(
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
-- public.close_provider_request
-- ---------------------------------------------------------------------------
create function public.close_provider_request(
  p_job_id uuid,
  p_claim_token uuid,
  p_acquisition_id uuid,
  p_request_index integer,
  p_outcome text,
  p_status_class text default null,
  p_usage jsonb default null,
  p_response_uncertain boolean default false,
  p_transport_retries integer default 0
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_attempt public.job_attempts;
  v_row private.job_attempt_provider_requests;
  v_execution_id uuid;
begin
  if p_outcome not in ('SUCCEEDED', 'FAILED', 'UNCERTAIN') then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;
  if not private.valid_provider_usage(p_usage) then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  v_execution_id := private.assert_job_claim(p_job_id, p_claim_token);

  select * into v_attempt from public.job_attempts a
   where a.acquisition_id = p_acquisition_id and a.job_id = p_job_id;
  if v_attempt.id is null or v_attempt.execution_id <> v_execution_id then
    raise exception 'claim_mismatch' using errcode = 'P0001';
  end if;

  update private.job_attempt_provider_requests r
     set outcome = p_outcome,
         status_class = p_status_class,
         usage = p_usage,
         response_uncertain = p_response_uncertain,
         transport_retries = greatest(p_transport_retries, 0),
         ended_at = now()
   where r.job_attempt_id = v_attempt.id
     and r.request_index = p_request_index
     and r.outcome = 'RUNNING'
  returning * into v_row;

  if v_row.id is null then
    select * into v_row from private.job_attempt_provider_requests r
     where r.job_attempt_id = v_attempt.id and r.request_index = p_request_index;
    if v_row.id is null then
      raise exception 'request_not_open' using errcode = 'P0001';
    end if;
    -- Committed close whose response was lost: return the authoritative row and
    -- count nothing. A replay never overwrites a settled outcome.
    return jsonb_build_object('closed', false, 'replayed', true,
      'outcome', v_row.outcome, 'request_index', p_request_index,
      'response_uncertain', v_row.response_uncertain);
  end if;

  -- Only the transition branch touches the derived aggregates.
  update public.job_attempts a
     set provider_request_count = a.provider_request_count + 1,
         provider_usage_rollup = case
           when p_usage is null then a.provider_usage_rollup
           when a.provider_usage_rollup is null then p_usage
           else jsonb_build_object(
             'type', coalesce(p_usage ->> 'type', a.provider_usage_rollup ->> 'type'),
             'seconds', coalesce((a.provider_usage_rollup ->> 'seconds')::numeric, 0)
                        + coalesce((p_usage ->> 'seconds')::numeric, 0))
         end
   where a.id = v_attempt.id;

  return jsonb_build_object('closed', true, 'replayed', false,
    'outcome', v_row.outcome, 'request_index', p_request_index,
    'response_uncertain', v_row.response_uncertain);
end;
$$;

revoke execute on function public.close_provider_request(uuid, uuid, uuid, integer, text, text, jsonb, boolean, integer)
  from public, anon, authenticated;
grant execute on function public.close_provider_request(uuid, uuid, uuid, integer, text, text, jsonb, boolean, integer) to service_role;

-- ---------------------------------------------------------------------------
-- Settlement
--
-- Reads the AUTHORITATIVE job status and settles the execution and claim to
-- match it. It never transitions the job, so a finalize whose response was lost
-- is discovered as COMPLETED rather than inferred as a failure.
-- ---------------------------------------------------------------------------
create function private.settle_attempt(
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
  v_gate_key text;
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
      v_gate_key := coalesce(v_attempt.provider, '') || ':'
                    || coalesce(v_attempt.provider_model, '') || ':';
      v_next := greatest(
        coalesce(v_attempt.ended_at, now()) + make_interval(secs => private.deferral_floor_seconds()),
        coalesce((select g.blocked_until from private.provider_gate g
                   where g.gate_key like v_gate_key || '%' order by g.blocked_until desc limit 1),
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

create function public.settle_transcription_execution(
  p_job_id uuid,
  p_claim_token uuid,
  p_acquisition_id uuid,
  p_retry_after_ms integer default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_attempt public.job_attempts;
  v_job public.transcription_jobs;
begin
  select * into v_attempt from public.job_attempts a where a.acquisition_id = p_acquisition_id;
  if v_attempt.id is null then
    raise exception 'job_not_found' using errcode = 'P0001';
  end if;

  -- A committed settlement may legitimately have discarded the claim, so a
  -- replay is answered from the authoritative row without requiring it.
  if v_attempt.outcome <> 'RUNNING' then
    select j.* into v_job from public.transcription_jobs j where j.id = v_attempt.job_id;
    return jsonb_build_object('settled', false, 'replayed', true,
      'job_status', v_job.status, 'attempt', private.job_attempt_json(v_attempt),
      'next_attempt_at', v_job.next_attempt_at);
  end if;

  perform private.assert_job_claim(v_attempt.job_id, p_claim_token);

  select j.* into v_job from public.transcription_jobs j
   where j.id = v_attempt.job_id for update;

  return private.settle_attempt(v_attempt, v_job, p_retry_after_ms) || jsonb_build_object('replayed', false);
end;
$$;

revoke execute on function public.settle_transcription_execution(uuid, uuid, uuid, integer)
  from public, anon, authenticated;
grant execute on function public.settle_transcription_execution(uuid, uuid, uuid, integer) to service_role;

-- Safety net: a worker can die between the terminal transition (written by the
-- unchanged Phase 5 RPCs) and its settlement call, leaving a live claim and a
-- RUNNING execution. This repairs exactly that window.
create function public.sweep_unsettled_executions(p_limit integer default 50)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_attempt public.job_attempts;
  v_job public.transcription_jobs;
  v_repaired integer := 0;
begin
  for v_attempt in
    select a.*
      from public.job_attempts a
      join public.transcription_jobs j on j.id = a.job_id
      left join private.transcription_job_claims c on c.job_id = a.job_id
     where a.outcome = 'RUNNING'
       and j.status in ('COMPLETED', 'FAILED', 'FAILED_RETRYABLE')
       and (c.job_id is null or c.claim_expires_at < now() or c.neutralized_at is not null)
     order by a.started_at
     limit greatest(coalesce(p_limit, 50), 1)
  loop
    select j.* into v_job from public.transcription_jobs j where j.id = v_attempt.job_id for update;
    if (private.settle_attempt(v_attempt, v_job) ->> 'settled')::boolean then
      v_repaired := v_repaired + 1;
    end if;
  end loop;

  return jsonb_build_object('repaired', v_repaired);
end;
$$;

revoke execute on function public.sweep_unsettled_executions(integer) from public, anon, authenticated;
grant execute on function public.sweep_unsettled_executions(integer) to service_role;
