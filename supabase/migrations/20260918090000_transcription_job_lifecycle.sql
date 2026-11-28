-- Phase 5 — minimal single-job execution lifecycle.
--
-- Design notes:
--   * Additive only. Phase 3/4 migrations are not edited. The single Phase 3
--     object replaced in place is private.guard_transcription_job_write()
--     (approved change A1): claimed_at joins the status-bound columns.
--   * The claim capability is a SECRET. The raw token never reaches a
--     PostgREST-exposed table: it lives only in the worker process and as an
--     RPC argument, and the database stores nothing but its SHA-256 digest in
--     private.transcription_job_claims (the `private` schema is not in
--     config.toml `api.schemas`, and every privilege is revoked anyway).
--     public.transcription_jobs gains only claimed_at, which is not a secret.
--   * execution_id is the non-secret audit identifier for one execution of a
--     job. It is what public.transcripts references; the token never is.
--   * Retryability is data, not worker opinion: fail_transcription_job looks
--     the failure code up in private.worker_failure_codes and the DATABASE
--     chooses FAILED vs FAILED_RETRYABLE.
--   * Every RPC is executable only by service_role, derives its own state,
--     and is idempotent for the same (job, token) so a lost HTTP response can
--     always be retried safely.

-- ---------------------------------------------------------------------------
-- public.transcription_jobs: claimed_at (non-secret) + claim/failure invariants
-- ---------------------------------------------------------------------------
alter table public.transcription_jobs
  add column claimed_at timestamptz;

comment on column public.transcription_jobs.claimed_at is
  'When the worker claimed this job. Non-secret. The claim token itself lives only in private.transcription_job_claims, as a hash.';

alter table public.transcription_jobs
  -- Upload-phase states are never claimed; every worker-driven state is.
  -- FAILED is reachable from both sides (upload verification vs. worker).
  add constraint transcription_jobs_claim_presence check (
    case status
      when 'CREATED' then claimed_at is null
      when 'UPLOADING' then claimed_at is null
      when 'QUEUED' then claimed_at is null
      when 'FAILED' then true
      else claimed_at is not null
    end
  ),
  add constraint transcription_jobs_failed_retryable_requires_code
    check (status <> 'FAILED_RETRYABLE' or failure_code is not null);

-- ---------------------------------------------------------------------------
-- private.transcription_job_claims
-- ---------------------------------------------------------------------------
create table private.transcription_job_claims (
  job_id uuid primary key references public.transcription_jobs (id) on delete cascade,
  execution_id uuid not null default gen_random_uuid(),
  claim_token_hash bytea not null,
  claimed_at timestamptz not null default now(),
  constraint transcription_job_claims_execution_key unique (execution_id),
  constraint transcription_job_claims_hash_length check (octet_length(claim_token_hash) = 32)
);

comment on table private.transcription_job_claims is
  'One claim per job. Stores only sha256(claim_token): the raw capability never leaves the worker. Not reachable via PostgREST (private schema, all privileges revoked).';
comment on column private.transcription_job_claims.execution_id is
  'Non-secret identifier for one execution of the job; safe to expose (public.transcripts.execution_id).';

revoke all on table private.transcription_job_claims from public, anon, authenticated, service_role;

-- The token is a 128-bit CSPRNG UUID, so a plain SHA-256 digest is already
-- preimage-infeasible and a salt/KDF would add cost without security. The
-- comparison is not constant-time; only service_role can reach these RPCs at
-- all, so a timing oracle would require the key it is protecting.
create function private.claim_token_hash(p_claim_token uuid)
returns bytea
language sql
immutable
set search_path = ''
as $$ select sha256(convert_to(p_claim_token::text, 'UTF8')) $$;

revoke execute on function private.claim_token_hash(uuid) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- private.worker_failure_codes — the database owns retryability
-- ---------------------------------------------------------------------------
create table private.worker_failure_codes (
  code text primary key,
  retryable boolean not null,
  constraint worker_failure_codes_format check (code ~ '^[A-Z][A-Z0-9_]{0,63}$')
);

comment on table private.worker_failure_codes is
  'Persistable worker failure codes and their fixed retryability. Mirrors workers/transcription-worker/src/errors.ts (parity is asserted by an integration test). Codes that must never be persisted (WORKER_FINALIZE_UNRESOLVED, WORKER_CLAIM_LOST, WORKER_CONFIG_INVALID, WORKER_JOB_NOT_PROCESSABLE) are deliberately absent.';

insert into private.worker_failure_codes (code, retryable) values
  ('MEDIA_OBJECT_MISSING', false),
  ('MEDIA_OBJECT_MISMATCH', false),
  ('MEDIA_DOWNLOAD_FAILED', true),
  ('MEDIA_PROBE_FAILED', false),
  ('MEDIA_NO_AUDIO', false),
  ('MEDIA_UNSUPPORTED_FORMAT', false),
  ('MEDIA_DURATION_INVALID', false),
  ('MEDIA_RESOURCE_LIMIT', false),
  ('MEDIA_EXTRACTION_FAILED', false),
  ('MEDIA_CHUNKING_FAILED', false),
  ('TRANSCRIPTION_AUTH_FAILED', true),
  ('TRANSCRIPTION_QUOTA_EXCEEDED', true),
  ('TRANSCRIPTION_RATE_LIMITED', true),
  ('TRANSCRIPTION_TIMEOUT', true),
  ('TRANSCRIPTION_PROVIDER_UNAVAILABLE', true),
  ('TRANSCRIPTION_MODEL_UNAVAILABLE', true),
  ('TRANSCRIPTION_REQUEST_REJECTED', false),
  ('TRANSCRIPTION_INVALID_RESPONSE', true),
  ('TRANSCRIPTION_MERGE_FAILED', false),
  ('TRANSCRIPTION_PERSIST_FAILED', false),
  ('WORKER_TOOLCHAIN_UNAVAILABLE', true),
  ('WORKER_WORKSPACE_FAILED', true),
  ('WORKER_INTERRUPTED', true),
  ('WORKER_DB_ERROR', true),
  ('WORKER_INTERNAL_ERROR', false);

revoke all on table private.worker_failure_codes from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Legal transitions for the Phase 5 execution lifecycle
-- ---------------------------------------------------------------------------
insert into private.job_status_transitions (from_status, to_status) values
  ('QUEUED', 'CLAIMED'),
  ('CLAIMED', 'DOWNLOADING'),
  ('DOWNLOADING', 'EXTRACTING_AUDIO'),
  ('EXTRACTING_AUDIO', 'CHUNKING'),
  ('CHUNKING', 'TRANSCRIBING'),
  ('TRANSCRIBING', 'MERGING'),
  ('MERGING', 'FINALIZING'),
  ('FINALIZING', 'COMPLETED'),
  ('CLAIMED', 'FAILED'),
  ('CLAIMED', 'FAILED_RETRYABLE'),
  ('DOWNLOADING', 'FAILED'),
  ('DOWNLOADING', 'FAILED_RETRYABLE'),
  ('EXTRACTING_AUDIO', 'FAILED'),
  ('EXTRACTING_AUDIO', 'FAILED_RETRYABLE'),
  ('CHUNKING', 'FAILED'),
  ('CHUNKING', 'FAILED_RETRYABLE'),
  ('TRANSCRIBING', 'FAILED'),
  ('TRANSCRIBING', 'FAILED_RETRYABLE'),
  ('MERGING', 'FAILED'),
  ('MERGING', 'FAILED_RETRYABLE'),
  ('FINALIZING', 'FAILED'),
  ('FINALIZING', 'FAILED_RETRYABLE');

-- ---------------------------------------------------------------------------
-- A1 — guard replacement: claimed_at is status-bound
-- ---------------------------------------------------------------------------
-- Identical to the Phase 3 function except that claimed_at must be null on
-- insert and may only change together with a status transition, exactly like
-- failure_code / queued_at / upload_expires_at.
create or replace function private.guard_transcription_job_write()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor text := coalesce(current_setting('app.job_transition_actor', true), '');
  v_reason text := coalesce(current_setting('app.job_transition_reason', true), '');
begin
  if tg_op = 'INSERT' then
    if new.status <> 'CREATED'
       or new.failure_code is not null
       or new.queued_at is not null
       or new.claimed_at is not null then
      raise exception 'transcription_jobs must be created in state CREATED'
        using errcode = '42501';
    end if;
    if v_actor = '' or v_reason = '' then
      raise exception 'transcription_jobs inserts require a job transition context'
        using errcode = '42501';
    end if;
    return new;
  end if;

  if new.id <> old.id
     or new.user_id <> old.user_id
     or new.client_request_id <> old.client_request_id
     or new.created_at <> old.created_at then
    raise exception 'transcription_jobs identity columns are immutable'
      using errcode = '42501';
  end if;

  if new.status is distinct from old.status then
    if v_actor = '' or v_reason = '' then
      raise exception 'job status changes must go through private.transition_job'
        using errcode = '42501';
    end if;
    if not exists (
      select 1
      from private.job_status_transitions t
      where t.from_status = old.status
        and t.to_status = new.status
    ) then
      raise exception 'illegal job status transition % -> %', old.status, new.status
        using errcode = '23514';
    end if;
  elsif new.failure_code is distinct from old.failure_code
        or new.queued_at is distinct from old.queued_at
        or new.upload_expires_at is distinct from old.upload_expires_at
        or new.claimed_at is distinct from old.claimed_at then
    raise exception 'status-bound job columns change only with a status transition'
      using errcode = '42501';
  end if;

  return new;
end;
$$;

revoke execute on function private.guard_transcription_job_write() from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Private helpers
-- ---------------------------------------------------------------------------
create function private.worker_job_statuses()
returns public.job_status[]
language sql
immutable
set search_path = ''
as $$
  select array[
    'CLAIMED', 'DOWNLOADING', 'EXTRACTING_AUDIO', 'CHUNKING',
    'TRANSCRIBING', 'MERGING', 'FINALIZING'
  ]::public.job_status[]
$$;

revoke execute on function private.worker_job_statuses() from public, anon, authenticated, service_role;

-- Verifies the caller holds the job's claim capability. Returns the non-secret
-- execution id. Raises claim_mismatch for a wrong/absent claim.
create function private.assert_job_claim(p_job_id uuid, p_claim_token uuid)
returns uuid
language plpgsql
stable
set search_path = ''
as $$
declare
  v_claim private.transcription_job_claims;
begin
  if p_claim_token is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  select c.* into v_claim
    from private.transcription_job_claims c
   where c.job_id = p_job_id;

  if v_claim.job_id is null
     or v_claim.claim_token_hash <> private.claim_token_hash(p_claim_token) then
    raise exception 'claim_mismatch' using errcode = 'P0001';
  end if;

  return v_claim.execution_id;
end;
$$;

revoke execute on function private.assert_job_claim(uuid, uuid) from public, anon, authenticated, service_role;

-- Source payload shared by claim_transcription_job and get_claimed_media_source.
-- Same shape as the Phase 4 public.get_media_source result.
create function private.media_source_json(
  p_job public.transcription_jobs,
  p_asset public.media_assets
)
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
declare
  v_object record;
begin
  select o.id, o.version, o.metadata, o.updated_at
    into v_object
    from storage.objects o
   where o.bucket_id = p_asset.bucket_id
     and o.name = p_asset.object_path;

  return jsonb_build_object(
    'job_id', p_job.id,
    'job_status', p_job.status,
    'media_asset_id', p_asset.id,
    'bucket_id', p_asset.bucket_id,
    'object_path', p_asset.object_path,
    'file_extension', p_asset.file_extension,
    'content_type', p_asset.content_type,
    'size_bytes', p_asset.size_bytes,
    'storage_object_id', p_asset.storage_object_id,
    'object', case
      when v_object.id is null then null
      else jsonb_build_object(
        'id', v_object.id,
        'version', v_object.version,
        'size', case
          when jsonb_typeof(v_object.metadata -> 'size') = 'number' then v_object.metadata -> 'size'
        end,
        'mimetype', v_object.metadata ->> 'mimetype',
        'etag', v_object.metadata ->> 'eTag',
        'updated_at', v_object.updated_at,
        'modified_after_verification', v_object.updated_at > p_asset.upload_completed_at
      )
    end
  );
end;
$$;

revoke execute on function private.media_source_json(public.transcription_jobs, public.media_assets) from public, anon, authenticated, service_role;

-- Status + claimed_at in one guarded update (the Phase 3 private.transition_job
-- does not know about claim metadata and stays untouched).
create function private.transition_job_claimed(
  p_job_id uuid,
  p_reason text,
  p_claimed_at timestamptz
)
returns public.transcription_jobs
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
begin
  perform private.set_job_transition_context('worker', p_reason);

  update public.transcription_jobs
     set status = 'CLAIMED',
         claimed_at = p_claimed_at
   where id = p_job_id
  returning * into v_job;

  perform private.clear_job_transition_context();

  if v_job.id is null then
    raise exception 'job_not_found' using errcode = 'P0002';
  end if;

  return v_job;
end;
$$;

revoke execute on function private.transition_job_claimed(uuid, text, timestamptz) from public, anon, authenticated, service_role;

-- Fixed forward stage map: one legal predecessor per target.
create function private.stage_predecessor(p_to_status public.job_status)
returns public.job_status
language sql
immutable
set search_path = ''
as $$
  select case p_to_status
    when 'DOWNLOADING' then 'CLAIMED'
    when 'EXTRACTING_AUDIO' then 'DOWNLOADING'
    when 'CHUNKING' then 'EXTRACTING_AUDIO'
    when 'TRANSCRIBING' then 'CHUNKING'
    when 'MERGING' then 'TRANSCRIBING'
    when 'FINALIZING' then 'MERGING'
  end::public.job_status
$$;

revoke execute on function private.stage_predecessor(public.job_status) from public, anon, authenticated, service_role;

create function private.stage_reason(p_to_status public.job_status)
returns text
language sql
immutable
set search_path = ''
as $$
  select case p_to_status
    when 'DOWNLOADING' then 'download_started'
    when 'EXTRACTING_AUDIO' then 'audio_extraction_started'
    when 'CHUNKING' then 'chunking_started'
    when 'TRANSCRIBING' then 'transcription_started'
    when 'MERGING' then 'merge_started'
    when 'FINALIZING' then 'finalization_started'
  end
$$;

revoke execute on function private.stage_reason(public.job_status) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- public.claim_transcription_job
-- ---------------------------------------------------------------------------
-- Atomic compare-and-set on QUEUED. Exactly one caller wins: a concurrent
-- claimant blocks on the row lock and then sees a non-QUEUED status.
-- Idempotent for the same token so a lost response can be retried.
create function public.claim_transcription_job(p_job_id uuid, p_claim_token uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
  v_asset public.media_assets;
  v_claim private.transcription_job_claims;
  v_execution_id uuid;
  v_claimed_at timestamptz;
begin
  if p_job_id is null or p_claim_token is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  select j.* into v_job
    from public.transcription_jobs j
   where j.id = p_job_id
     for update;

  if v_job.id is null then
    raise exception 'job_not_found' using errcode = 'P0001';
  end if;

  select c.* into v_claim
    from private.transcription_job_claims c
   where c.job_id = v_job.id;

  -- Replay of a claim whose response was lost: same token, still executing.
  if v_job.status = any (private.worker_job_statuses())
     and v_claim.job_id is not null
     and v_claim.claim_token_hash = private.claim_token_hash(p_claim_token) then
    select a.* into v_asset from public.media_assets a where a.job_id = v_job.id;
    return jsonb_build_object(
      'job_id', v_job.id,
      'status', v_job.status,
      'execution_id', v_claim.execution_id,
      'claimed_at', v_claim.claimed_at,
      'replayed', true,
      'source', private.media_source_json(v_job, v_asset)
    );
  end if;

  if v_job.status <> 'QUEUED' then
    raise exception 'job_not_claimable' using errcode = 'P0001';
  end if;

  select a.* into v_asset
    from public.media_assets a
   where a.job_id = v_job.id
     for update;

  if v_asset.id is null or v_asset.upload_completed_at is null then
    raise exception 'media_not_verified' using errcode = 'P0001';
  end if;

  insert into private.transcription_job_claims (job_id, claim_token_hash)
  values (v_job.id, private.claim_token_hash(p_claim_token))
  on conflict (job_id) do update
    set claim_token_hash = excluded.claim_token_hash,
        execution_id = gen_random_uuid(),
        claimed_at = now()
  returning execution_id, claimed_at into v_execution_id, v_claimed_at;

  v_job := private.transition_job_claimed(v_job.id, 'job_claimed', v_claimed_at);

  return jsonb_build_object(
    'job_id', v_job.id,
    'status', v_job.status,
    'execution_id', v_execution_id,
    'claimed_at', v_job.claimed_at,
    'replayed', false,
    'source', private.media_source_json(v_job, v_asset)
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- public.advance_transcription_job
-- ---------------------------------------------------------------------------
create function public.advance_transcription_job(
  p_job_id uuid,
  p_claim_token uuid,
  p_to_status public.job_status
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
  v_execution_id uuid;
  v_from public.job_status;
begin
  if p_job_id is null or p_to_status is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  v_from := private.stage_predecessor(p_to_status);
  if v_from is null then
    -- COMPLETED / FAILED / FAILED_RETRYABLE are owned by finalize/fail only.
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  select j.* into v_job
    from public.transcription_jobs j
   where j.id = p_job_id
     for update;

  if v_job.id is null then
    raise exception 'job_not_found' using errcode = 'P0001';
  end if;

  v_execution_id := private.assert_job_claim(v_job.id, p_claim_token);

  if v_job.status = p_to_status then
    return jsonb_build_object(
      'job_id', v_job.id, 'status', v_job.status,
      'execution_id', v_execution_id, 'advanced', false
    );
  end if;

  if v_job.status <> v_from then
    raise exception 'invalid_job_state' using errcode = 'P0001';
  end if;

  v_job := private.transition_job(
    v_job.id, p_to_status, 'worker', private.stage_reason(p_to_status)
  );

  return jsonb_build_object(
    'job_id', v_job.id, 'status', v_job.status,
    'execution_id', v_execution_id, 'advanced', true
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- public.get_claimed_media_source
-- ---------------------------------------------------------------------------
create function public.get_claimed_media_source(p_job_id uuid, p_claim_token uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
  v_asset public.media_assets;
begin
  if p_job_id is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  select j.* into v_job from public.transcription_jobs j where j.id = p_job_id;
  if v_job.id is null then
    raise exception 'job_not_found' using errcode = 'P0001';
  end if;

  perform private.assert_job_claim(v_job.id, p_claim_token);

  if not (v_job.status = any (private.worker_job_statuses())) then
    raise exception 'job_not_processable' using errcode = 'P0001';
  end if;

  select a.* into v_asset from public.media_assets a where a.job_id = v_job.id;
  if v_asset.id is null or v_asset.upload_completed_at is null then
    raise exception 'media_not_verified' using errcode = 'P0001';
  end if;

  return private.media_source_json(v_job, v_asset);
end;
$$;

-- ---------------------------------------------------------------------------
-- public.record_claimed_media_probe
-- ---------------------------------------------------------------------------
-- Same derived fields as the Phase 4 public.record_media_probe, for a claimed
-- job in the media stages. Job status is read, never changed.
create function public.record_claimed_media_probe(
  p_job_id uuid,
  p_claim_token uuid,
  p_duration_ms integer,
  p_has_video_stream boolean
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
  v_asset public.media_assets;
begin
  if p_job_id is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;
  if p_duration_ms is null
     or p_duration_ms <= 0
     or p_duration_ms > private.max_media_duration_ms()
     or p_has_video_stream is null then
    raise exception 'invalid_probe' using errcode = 'P0001';
  end if;

  select j.* into v_job from public.transcription_jobs j where j.id = p_job_id for share;
  if v_job.id is null then
    raise exception 'job_not_found' using errcode = 'P0001';
  end if;

  perform private.assert_job_claim(v_job.id, p_claim_token);

  if v_job.status not in ('EXTRACTING_AUDIO', 'CHUNKING') then
    raise exception 'invalid_job_state' using errcode = 'P0001';
  end if;

  select a.* into v_asset from public.media_assets a where a.job_id = v_job.id for update;
  if v_asset.id is null or v_asset.upload_completed_at is null then
    raise exception 'media_not_verified' using errcode = 'P0001';
  end if;

  if v_asset.duration_ms is distinct from p_duration_ms
     or v_asset.has_video_stream is distinct from p_has_video_stream then
    update public.media_assets
       set duration_ms = p_duration_ms,
           has_video_stream = p_has_video_stream,
           probed_at = now()
     where id = v_asset.id
    returning * into v_asset;
  end if;

  return jsonb_build_object(
    'job_id', v_job.id,
    'job_status', v_job.status,
    'duration_ms', v_asset.duration_ms,
    'has_video_stream', v_asset.has_video_stream,
    'probed_at', v_asset.probed_at
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- public.fail_transcription_job
-- ---------------------------------------------------------------------------
-- The worker supplies only the code; the database decides FAILED vs
-- FAILED_RETRYABLE, so a buggy worker cannot mislabel a terminal failure.
-- Codes that must never be persisted are absent from the registry and are
-- therefore rejected here (invalid_failure_code).
create function public.fail_transcription_job(
  p_job_id uuid,
  p_claim_token uuid,
  p_failure_code text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
  v_execution_id uuid;
  v_retryable boolean;
  v_target public.job_status;
begin
  if p_job_id is null or p_failure_code is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  select f.retryable into v_retryable
    from private.worker_failure_codes f
   where f.code = p_failure_code;

  if v_retryable is null then
    raise exception 'invalid_failure_code' using errcode = 'P0001';
  end if;

  v_target := case when v_retryable then 'FAILED_RETRYABLE' else 'FAILED' end;

  select j.* into v_job
    from public.transcription_jobs j
   where j.id = p_job_id
     for update;

  if v_job.id is null then
    raise exception 'job_not_found' using errcode = 'P0001';
  end if;

  v_execution_id := private.assert_job_claim(v_job.id, p_claim_token);

  if v_job.status = v_target and v_job.failure_code = p_failure_code then
    return jsonb_build_object(
      'job_id', v_job.id, 'status', v_job.status,
      'failure_code', v_job.failure_code, 'execution_id', v_execution_id, 'failed', false
    );
  end if;

  if not (v_job.status = any (private.worker_job_statuses())) then
    raise exception 'invalid_job_state' using errcode = 'P0001';
  end if;

  v_job := private.transition_job(
    v_job.id,
    v_target,
    'worker',
    case when v_retryable then 'worker_failed_retryable' else 'worker_failed' end,
    p_failure_code
  );

  return jsonb_build_object(
    'job_id', v_job.id, 'status', v_job.status,
    'failure_code', v_job.failure_code, 'execution_id', v_execution_id, 'failed', true
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- Privileges
-- ---------------------------------------------------------------------------
revoke execute on function public.claim_transcription_job(uuid, uuid) from public, anon, authenticated;
revoke execute on function public.advance_transcription_job(uuid, uuid, public.job_status) from public, anon, authenticated;
revoke execute on function public.get_claimed_media_source(uuid, uuid) from public, anon, authenticated;
revoke execute on function public.record_claimed_media_probe(uuid, uuid, integer, boolean) from public, anon, authenticated;
revoke execute on function public.fail_transcription_job(uuid, uuid, text) from public, anon, authenticated;

grant execute on function public.claim_transcription_job(uuid, uuid) to service_role;
grant execute on function public.advance_transcription_job(uuid, uuid, public.job_status) to service_role;
grant execute on function public.get_claimed_media_source(uuid, uuid) to service_role;
grant execute on function public.record_claimed_media_probe(uuid, uuid, integer, boolean) to service_role;
grant execute on function public.fail_transcription_job(uuid, uuid, text) to service_role;
