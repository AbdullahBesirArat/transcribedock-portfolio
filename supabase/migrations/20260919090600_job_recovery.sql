-- Phase 7 — recovery: reaper, ambiguous-finalize reconciliation, retry
-- scheduling and the retention/claim sweeps.
--
-- Every function here is idempotent and batched, so pg_cron and the worker's
-- idle tick can both drive them without coordinating.

create function private.finalize_grace_seconds() returns integer
language sql immutable set search_path = '' as $$ select 240 $$;

revoke execute on function private.finalize_grace_seconds() from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- public.reap_stale_transcription_jobs
--
-- Non-FINALIZING worker states whose lease expired. FINALIZING is deliberately
-- excluded: only reconciliation may resolve it, because a finalize transaction
-- could still be in flight.
-- ---------------------------------------------------------------------------
create function public.reap_stale_transcription_jobs(p_limit integer default 50)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
  v_attempt public.job_attempts;
  v_reaped integer := 0;
  v_probes integer := 0;
begin
  for v_job in
    select j.*
      from public.transcription_jobs j
      join private.transcription_job_claims c on c.job_id = j.id
     where j.status = any (private.worker_job_statuses())
       and j.status <> 'FINALIZING'
       and c.neutralized_at is null
       and c.claim_expires_at < now()
     order by c.claim_expires_at
     for update of j skip locked
     limit greatest(coalesce(p_limit, 50), 1)
  loop
    -- Re-check inside the row lock: a worker may have renewed microseconds ago.
    if not exists (
      select 1 from private.transcription_job_claims c
       where c.job_id = v_job.id and c.neutralized_at is null and c.claim_expires_at < now()
    ) then
      continue;
    end if;

    -- The database decides retryability from its own registry.
    v_job := private.transition_job(v_job.id, 'FAILED_RETRYABLE', 'system',
                                    'lease_expired', 'WORKER_LEASE_EXPIRED');

    select a.* into v_attempt from public.job_attempts a
     where a.job_id = v_job.id and a.outcome = 'RUNNING'
     order by a.execution_number desc limit 1;

    if v_attempt.id is not null then
      perform private.close_execution(v_attempt.id, 'ABANDONED', 'WORKER_LEASE_EXPIRED', 'BUDGET', true);
      select j.* into v_job from public.transcription_jobs j where j.id = v_job.id;
      update public.transcription_jobs
         set next_attempt_at = private.budget_backoff_at(
               v_job.id, v_job.retry_budget_used, coalesce(v_attempt.ended_at, now()))
       where id = v_job.id and next_attempt_at is null;
    end if;

    -- The superseded worker must lose its capability in the same transaction.
    perform private.discard_claim(v_job.id);
    v_reaped := v_reaped + 1;
  end loop;

  -- A probe whose worker died must not wedge the gate shut forever.
  update private.provider_gate g
     set state = 'OPEN', probe_execution_id = null, probe_started_at = null,
         blocked_until = greatest(coalesce(g.blocked_until, now()), now() + interval '30 seconds'),
         updated_at = now()
   where g.state = 'HALF_OPEN'
     and g.probe_started_at < now() - interval '1800 seconds';
  get diagnostics v_probes = row_count;

  return jsonb_build_object('reaped', v_reaped, 'probes_reset', v_probes);
end;
$$;

revoke execute on function public.reap_stale_transcription_jobs(integer) from public, anon, authenticated;
grant execute on function public.reap_stale_transcription_jobs(integer) to service_role;

-- ---------------------------------------------------------------------------
-- public.reconcile_finalizing_transcription_jobs
--
-- The Phase 5 hand-off. finalize_transcription opens with SELECT ... FOR UPDATE
-- on the job row and holds it until commit, so acquiring that same lock is
-- proof that no finalize transaction is in flight. Combined with the absence of
-- a transcripts row, that is proof nothing committed.
--
-- This function never writes FAILED. It either reconciles to a committed
-- COMPLETED, or requeues under proof, or skips.
-- ---------------------------------------------------------------------------
create function public.reconcile_finalizing_transcription_jobs(p_limit integer default 25)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_candidate uuid;
  v_job public.transcription_jobs;
  v_attempt public.job_attempts;
  v_transcript public.transcripts;
  v_completed integer := 0;
  v_requeued integer := 0;
  v_skipped integer := 0;
begin
  for v_candidate in
    select j.id
      from public.transcription_jobs j
      join private.transcription_job_claims c on c.job_id = j.id
     where j.status = 'FINALIZING'
       and c.neutralized_at is null
       and c.claim_expires_at < now() - make_interval(secs => private.finalize_grace_seconds())
     order by c.claim_expires_at
     limit greatest(coalesce(p_limit, 25), 1)
  loop
    begin
      -- NOWAIT: if a finalize transaction holds this row we must not guess.
      select j.* into v_job from public.transcription_jobs j
       where j.id = v_candidate for update nowait;
    exception when lock_not_available then
      v_skipped := v_skipped + 1;
      continue;
    end;

    select a.* into v_attempt from public.job_attempts a
     where a.job_id = v_job.id and a.outcome = 'RUNNING'
     order by a.execution_number desc limit 1;

    select t.* into v_transcript from public.transcripts t where t.job_id = v_job.id;

    if v_job.status = 'COMPLETED' or v_transcript.id is not null then
      -- It had committed all along. Reconcile to the committed truth.
      if v_job.status <> 'COMPLETED' then
        -- transcripts exists iff COMPLETED; disagreement is a real invariant
        -- break and must be surfaced, not papered over.
        raise exception 'transcript_status_disagreement' using errcode = 'P0001';
      end if;
      if v_attempt.id is not null then
        perform private.close_execution(v_attempt.id, 'COMPLETED', null, 'SUCCESS', false);
      end if;
      perform private.schedule_media_retention(v_job.id, 'COMPLETED');
      perform private.neutralize_claim(v_job.id);
      v_completed := v_completed + 1;
      continue;
    end if;

    if v_job.status <> 'FINALIZING' then
      v_skipped := v_skipped + 1;
      continue;
    end if;

    -- Lock held, still FINALIZING, no transcript: nothing committed and nothing
    -- can commit behind us. Requeue under proof, with a code the registry
    -- accepts. WORKER_FINALIZE_UNRESOLVED stays non-persistable by design.
    v_job := private.transition_job(v_job.id, 'FAILED_RETRYABLE', 'system',
                                    'finalize_abandoned', 'WORKER_FINALIZE_ABANDONED');
    if v_attempt.id is not null then
      perform private.close_execution(v_attempt.id, 'ABANDONED', 'WORKER_FINALIZE_ABANDONED', 'BUDGET', true);
      select j.* into v_job from public.transcription_jobs j where j.id = v_job.id;
      update public.transcription_jobs
         set next_attempt_at = private.budget_backoff_at(
               v_job.id, v_job.retry_budget_used, coalesce(v_attempt.ended_at, now()))
       where id = v_job.id and next_attempt_at is null;
    end if;
    perform private.discard_claim(v_job.id);
    v_requeued := v_requeued + 1;
  end loop;

  return jsonb_build_object('completed', v_completed, 'requeued', v_requeued, 'skipped', v_skipped);
end;
$$;

revoke execute on function public.reconcile_finalizing_transcription_jobs(integer) from public, anon, authenticated;
grant execute on function public.reconcile_finalizing_transcription_jobs(integer) to service_role;

-- ---------------------------------------------------------------------------
-- public.schedule_transcription_retries
--
-- Moves due FAILED_RETRYABLE jobs back to QUEUED, or terminal when a budget is
-- exhausted. It assigns no execution number, consumes no budget, and never
-- recomputes a persisted deadline.
-- ---------------------------------------------------------------------------
create function public.schedule_transcription_retries(p_limit integer default 50)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
  v_requeued integer := 0;
  v_exhausted integer := 0;
begin
  for v_job in
    select j.*
      from public.transcription_jobs j
     where j.status = 'FAILED_RETRYABLE'
       and j.next_attempt_at is not null
       and j.next_attempt_at <= now()
     order by j.next_attempt_at
     for update skip locked
     limit greatest(coalesce(p_limit, 50), 1)
  loop
    if v_job.retry_budget_used >= private.max_retry_budget()
       or v_job.deferrals >= private.max_deferrals() then
      perform private.transition_job(v_job.id, 'FAILED', 'system',
                                     'budget_exhausted', 'WORKER_BUDGET_EXHAUSTED');
      perform private.schedule_media_retention(v_job.id, 'FAILED');
      perform private.neutralize_claim(v_job.id);
      v_exhausted := v_exhausted + 1;
    else
      -- Clears claimed_at and failure_code; QUEUED requires both.
      perform private.transition_job_requeued(v_job.id, 'retry_scheduled');
      perform private.discard_claim(v_job.id);
      v_requeued := v_requeued + 1;
    end if;
  end loop;

  return jsonb_build_object('requeued', v_requeued, 'exhausted', v_exhausted);
end;
$$;

revoke execute on function public.schedule_transcription_retries(integer) from public, anon, authenticated;
grant execute on function public.schedule_transcription_retries(integer) to service_role;

-- ---------------------------------------------------------------------------
-- Media and claim sweeps
-- ---------------------------------------------------------------------------

-- Lists Storage objects that may be deleted. Two-phase and idempotent: the
-- caller deletes the object, then calls mark_media_deleted. A crash in between
-- simply re-lists the object.
create function public.list_deletable_media(p_limit integer default 100)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'media_asset_id', a.id, 'job_id', a.job_id,
           'bucket_id', a.bucket_id, 'object_path', a.object_path,
           'reason', case when j.status = 'COMPLETED' then 'RETENTION' else 'JOB_FAILED' end)), '[]'::jsonb)
    from public.media_assets a
    join public.transcription_jobs j on j.id = a.job_id
   where a.media_deleted_at is null
     and a.retention_due_at is not null
     and a.retention_due_at <= now()
     and j.status in ('COMPLETED', 'FAILED')
   limit greatest(coalesce(p_limit, 100), 1);
$$;

revoke execute on function public.list_deletable_media(integer) from public, anon, authenticated;
grant execute on function public.list_deletable_media(integer) to service_role;

-- Records that the Storage object is gone. The media_assets ROW is retained:
-- Phase 6 transcript reads join it, and transcripts/segments/edits/exports must
-- keep working after the source media is removed.
create function public.mark_media_deleted(p_media_asset_id uuid, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_asset public.media_assets;
begin
  if p_reason not in ('RETENTION', 'USER_REQUEST', 'UPLOAD_ABANDONED', 'JOB_FAILED') then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  update public.media_assets a
     set media_deleted_at = now(), media_deleted_reason = p_reason
   where a.id = p_media_asset_id
     and a.media_deleted_at is null
  returning * into v_asset;

  if v_asset.id is null then
    select * into v_asset from public.media_assets where id = p_media_asset_id;
    if v_asset.id is null then
      raise exception 'not_found' using errcode = 'P0001';
    end if;
    return jsonb_build_object('marked', false, 'replayed', true,
      'media_asset_id', v_asset.id, 'media_deleted_at', v_asset.media_deleted_at);
  end if;

  return jsonb_build_object('marked', true, 'replayed', false,
    'media_asset_id', v_asset.id, 'media_deleted_at', v_asset.media_deleted_at);
end;
$$;

revoke execute on function public.mark_media_deleted(uuid, text) from public, anon, authenticated;
grant execute on function public.mark_media_deleted(uuid, text) to service_role;

-- Expires abandoned upload reservations. Phase 3 lazy expiry stays exactly as
-- it is; this is the privileged scheduled sweep it always anticipated.
create function public.sweep_expired_uploads(p_limit integer default 100)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
  v_expired integer := 0;
begin
  for v_job in
    select j.* from public.transcription_jobs j
     where j.status = 'UPLOADING'
       and j.upload_expires_at is not null
       and j.upload_expires_at < now()
     order by j.upload_expires_at
     for update skip locked
     limit greatest(coalesce(p_limit, 100), 1)
  loop
    perform private.transition_job(v_job.id, 'FAILED', 'system', 'upload_expired', 'UPLOAD_EXPIRED');
    update public.media_assets
       set retention_due_at = now() + make_interval(days => private.abandoned_upload_grace_days())
     where job_id = v_job.id and retention_due_at is null and media_deleted_at is null;
    v_expired := v_expired + 1;
  end loop;

  return jsonb_build_object('expired', v_expired);
end;
$$;

revoke execute on function public.sweep_expired_uploads(integer) from public, anon, authenticated;
grant execute on function public.sweep_expired_uploads(integer) to service_role;

-- Claim retention: neutralized rows are audit records, not capabilities.
create function public.sweep_retained_claims(p_older_than_days integer default 90)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_removed integer;
begin
  delete from private.transcription_job_claims c
   where c.neutralized_at is not null
     and c.neutralized_at < now() - make_interval(days => greatest(coalesce(p_older_than_days, 90), 1));
  get diagnostics v_removed = row_count;
  return jsonb_build_object('removed', v_removed);
end;
$$;

revoke execute on function public.sweep_retained_claims(integer) from public, anon, authenticated;
grant execute on function public.sweep_retained_claims(integer) to service_role;

-- One maintenance entry point, so pg_cron and the worker idle tick call the
-- same idempotent sequence in the same order.
create function public.run_transcription_maintenance(p_limit integer default 50)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
  return jsonb_build_object(
    'reaped', public.reap_stale_transcription_jobs(p_limit),
    'reconciled', public.reconcile_finalizing_transcription_jobs(greatest(p_limit / 2, 1)),
    'unsettled', public.sweep_unsettled_executions(p_limit),
    'retries', public.schedule_transcription_retries(p_limit),
    'uploads', public.sweep_expired_uploads(p_limit));
end;
$$;

revoke execute on function public.run_transcription_maintenance(integer) from public, anon, authenticated;
grant execute on function public.run_transcription_maintenance(integer) to service_role;
