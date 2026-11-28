-- Phase 8 Step 4 — additive database foundation for external (URL) source
-- ingestion.
--
-- Design notes:
--   * Additive only. No committed migration is edited. The three objects
--     replaced in place are private.guard_transcription_job_write()
--     (source identity joins the immutable identity set),
--     private.deferral_failure_codes() (four source codes join the constant)
--     and public.create_upload_intent() (one cross-kind idempotency check, so
--     Phase 8 cannot break the Phase 3 replay contract). Nothing else about
--     the upload path changes.
--   * transcription_jobs carries source identity ONLY: source_kind and the
--     canonical source_video_id. Provider and external run identity live in
--     private.job_source_runs and nowhere else (D3) — there is exactly one
--     authority for a run.
--   * The intent RPC is its own validation boundary (D6): it accepts an
--     11-character canonical video id, never a URL, and derives the canonical
--     watch URL server-side. An arbitrary URL is structurally unrepresentable.
--   * Exactly two new status edges (D4): CREATED->QUEUED and
--     EXTRACTING_AUDIO->FINALIZING. private.stage_predecessor is NOT reshaped;
--     the shortcut is reachable only through one narrow URL-only RPC, so no
--     upload job can traverse it.
--   * One queue, one retry system (D2). Nothing here schedules, leases,
--     retries or settles: those stay entirely with Phase 7.

-- ---------------------------------------------------------------------------
-- Source identity on public.transcription_jobs
-- ---------------------------------------------------------------------------
-- Every pre-existing row is an upload, and the default keeps it valid without
-- a backfill. source_video_id is the canonical YouTube id; the URL itself is
-- never stored, because it is never accepted.
alter table public.transcription_jobs
  add column source_kind text not null default 'upload'
    check (source_kind in ('upload', 'url')),
  add column source_video_id text
    check (source_video_id is null or source_video_id ~ '^[A-Za-z0-9_-]{11}$'),
  -- source_kind = 'url' <=> source_video_id is not null. An upload can never
  -- carry a video id, and a URL job can never be missing one.
  add constraint transcription_jobs_source_identity
    check ((source_kind = 'url') = (source_video_id is not null));

comment on column public.transcription_jobs.source_kind is
  'How the media reached us: upload (browser TUS) or url (external ingest). Immutable after creation.';
comment on column public.transcription_jobs.source_video_id is
  'Canonical 11-character external video id for source_kind = url. The watch URL is derived server-side and never stored or accepted.';

-- Supports the per-user active-URL-ingest cap. Active = not COMPLETED/FAILED.
create index transcription_jobs_active_url_idx
  on public.transcription_jobs (user_id)
  where source_kind = 'url' and status not in ('COMPLETED', 'FAILED');

-- ---------------------------------------------------------------------------
-- Guard replacement: source identity is immutable
-- ---------------------------------------------------------------------------
-- Identical to the Phase 5 function except that source_kind and
-- source_video_id join id / user_id / client_request_id / created_at in the
-- immutable identity set. The status-bound set (failure_code, queued_at,
-- upload_expires_at, claimed_at) is NOT widened: this change only tightens.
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
     or new.created_at <> old.created_at
     or new.source_kind <> old.source_kind
     or new.source_video_id is distinct from old.source_video_id then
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
-- The two new edges (D4)
-- ---------------------------------------------------------------------------
--   CREATED -> QUEUED               a URL job has nothing to upload.
--   EXTRACTING_AUDIO -> FINALIZING  a ready external transcript skips the
--                                   chunk/transcribe/merge stages. It starts
--                                   at EXTRACTING_AUDIO because
--                                   record_media_probe refuses any earlier
--                                   status, and an external transcript may
--                                   only be accepted against a PROBED
--                                   duration.
-- private.stage_predecessor is deliberately untouched: FINALIZING still maps
-- to MERGING, so public.advance_transcription_job cannot reach the shortcut.
insert into private.job_status_transitions (from_status, to_status) values
  ('CREATED', 'QUEUED'),
  ('EXTRACTING_AUDIO', 'FINALIZING');

-- ---------------------------------------------------------------------------
-- private.job_source_runs — the SOLE authority on external run identity (D3)
-- ---------------------------------------------------------------------------
create table private.job_source_runs (
  id uuid primary key default gen_random_uuid(),
  job_id uuid not null references public.transcription_jobs (id) on delete cascade,
  -- Ties the run to Phase 7 accounting. The execution that created it, which is
  -- not necessarily the execution that later adopts or finishes it.
  execution_id uuid not null,
  acquisition_id uuid not null,
  provider text not null check (provider ~ '^[a-z0-9][a-z0-9_.-]{0,31}$'),
  -- Pinned <actor-or-task>@<build>. Never a credential.
  provider_model text not null check (char_length(provider_model) between 1 and 128),
  -- Minted by the worker BEFORE the create call and embedded in the actor
  -- input. This is the adoption key for an ambiguous creation.
  client_ref uuid not null,
  -- Null until known or adopted. Write-once thereafter. Shape-constrained so a
  -- URL, a token or a payload can never be stored here.
  external_run_id text
    check (external_run_id is null or external_run_id ~ '^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$'),
  state text not null default 'CREATING'
    check (state in ('CREATING', 'RUNNING', 'SUCCEEDED', 'FAILED', 'ORPHANED')),
  -- The provider's own terminal status token, shape-restricted rather than
  -- enumerated: the database stays provider-independent and the worker owns
  -- the per-provider vocabulary.
  provider_status text
    check (provider_status is null or provider_status ~ '^[A-Z][A-Z0-9_-]{0,31}$'),
  -- Cost lifecycle. Provider cost lags terminal run status (observed live at
  -- up to 5.3x drift), so a terminal run is NEVER the same event as a final
  -- cost. These columns are the single authority for source-run spend:
  --   NONE      no external run was ever created, so there is nothing to bill
  --   PENDING   the run is terminal and its cost is not yet known
  --   SETTLED   the provider's billing components reconciled; amount is final
  --   ABANDONED reconciliation gave up. No cost is ever invented in its place.
  -- Phase 7's job_attempts.cost_estimate_micros / cost_basis are untouched
  -- transcription-side estimate hooks that nothing writes; source spend does
  -- not go there, so there is exactly one authority per provider concern.
  cost_state text not null default 'NONE'
    check (cost_state in ('NONE', 'PENDING', 'SETTLED', 'ABANDONED')),
  cost_micros bigint check (cost_micros is null or cost_micros >= 0),
  cost_currency text check (cost_currency is null or cost_currency ~ '^[A-Z]{3}$'),
  cost_settled_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  ended_at timestamptz,
  constraint job_source_runs_client_ref_key unique (client_ref),
  constraint job_source_runs_external_key unique (provider, external_run_id),
  constraint job_source_runs_terminal_has_end
    check (state in ('CREATING', 'RUNNING') or ended_at is not null),
  -- A run that reached the provider always has an id; one that never did
  -- cannot have reached RUNNING or SUCCEEDED. ORPHANED is exactly the
  -- ambiguous case and is deliberately left representable without one.
  constraint job_source_runs_running_has_id
    check (state not in ('RUNNING', 'SUCCEEDED') or external_run_id is not null),
  -- Each amount field exists exactly when the cost is SETTLED, never otherwise.
  -- Stated per column rather than over their conjunction, so a half-written
  -- amount (a figure with no currency) is rejected too: this is what makes
  -- "we do not know" unrepresentable as a number.
  constraint job_source_runs_cost_settled_shape check (
    (cost_state = 'SETTLED') = (cost_micros is not null)
    and (cost_state = 'SETTLED') = (cost_currency is not null)
    and (cost_state = 'SETTLED') = (cost_settled_at is not null)
  ),
  -- A cost lifecycle exists only for a run that actually reached the provider
  -- and finished. Derived from the data, never asserted by a caller.
  constraint job_source_runs_cost_requires_run check (
    cost_state = 'NONE'
    or (external_run_id is not null and state in ('SUCCEEDED', 'FAILED'))
  )
);

comment on table private.job_source_runs is
  'External source-run identity and history. The ONLY authority on provider run identity: no run identity is duplicated onto public.transcription_jobs. Terminal rows (SUCCEEDED/FAILED/ORPHANED) are never updated and never deleted.';
comment on column private.job_source_runs.client_ref is
  'Minted by the worker before the external create call and embedded in the run input, so an ambiguous creation can be adopted later by matching it back.';
comment on column private.job_source_runs.external_run_id is
  'Write-once. A retry never overwrites it; it inserts a new history row instead.';

-- At most ONE adoptable run per job, enforced by the database rather than by
-- worker convention. A retry may only create a new run once the previous one
-- is terminal.
create unique index job_source_runs_live_idx
  on private.job_source_runs (job_id)
  where state in ('CREATING', 'RUNNING');

create index job_source_runs_job_idx
  on private.job_source_runs (job_id, created_at desc);

-- Recovery discovery. A PENDING cost outlives the execution that created it —
-- the worker's bounded settlement window may close, or the worker may die,
-- long before the provider's billing reconciles. This index is how a later
-- sweep finds the item without scanning history.
create index job_source_runs_cost_pending_idx
  on private.job_source_runs (ended_at)
  where cost_state = 'PENDING';

create trigger job_source_runs_set_updated_at
before update on private.job_source_runs
for each row execute function public.set_updated_at();

alter table private.job_source_runs enable row level security;
revoke all on table private.job_source_runs from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Constants
-- ---------------------------------------------------------------------------
-- Abuse/resource guard on concurrently active URL ingests per user (D5).
create function private.max_active_url_ingests()
returns integer
language sql immutable set search_path = '' as $$ select 3 $$;

-- Mirrors MIN_CHUNK_DURATION_MS in workers/transcription-worker/src/media/limits.ts.
-- Recorded here only so the request-index bound below can be ASSERTED rather
-- than assumed. Chunk sizing itself remains worker-owned.
create function private.min_chunk_duration_ms()
returns integer
language sql immutable set search_path = '' as $$ select 10000 $$;

-- Ledger request_index band for source-provider requests. Chunk requests use
-- 0..N-1, so the band must start above the largest chunk count any job can
-- ever produce.
create function private.source_request_index_base()
returns integer
language sql immutable set search_path = '' as $$ select 1000000 $$;

revoke execute on function private.max_active_url_ingests() from public, anon, authenticated, service_role;
revoke execute on function private.min_chunk_duration_ms() from public, anon, authenticated, service_role;
revoke execute on function private.source_request_index_base() from public, anon, authenticated, service_role;

-- The reserved band is proven, not assumed: the largest possible chunk count
-- is the 12 h media ceiling divided by the minimum chunk duration.
do $$
declare
  v_max_chunks integer := ceil(
    private.max_media_duration_ms()::numeric / private.min_chunk_duration_ms()::numeric
  );
begin
  if v_max_chunks >= private.source_request_index_base() then
    raise exception
      'source_request_index_base (%) does not clear the maximum chunk count (%)',
      private.source_request_index_base(), v_max_chunks;
  end if;
end;
$$;

-- Per-user advisory lock key for URL intent creation. Namespaced by a literal
-- prefix so it can never collide with another subsystem's advisory lock.
create function private.url_intent_lock_key(p_user_id uuid)
returns bigint
language sql
immutable
set search_path = ''
as $$
  select ('x' || substr(
    encode(sha256(convert_to('url_intent:' || p_user_id::text, 'UTF8')), 'hex'), 1, 16
  ))::bit(64)::bigint
$$;

revoke execute on function private.url_intent_lock_key(uuid) from public, anon, authenticated, service_role;

-- Canonical watch URL, derived server-side from a validated id (D6). Returns
-- null for anything that is not a canonical id, so it can never emit a URL
-- built from unvalidated input.
create function private.youtube_watch_url(p_video_id text)
returns text
language sql
immutable
set search_path = ''
as $$
  select case
    when p_video_id ~ '^[A-Za-z0-9_-]{11}$'
      then 'https://www.youtube.com/watch?v=' || p_video_id
  end
$$;

revoke execute on function private.youtube_watch_url(text) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Failure codes
-- ---------------------------------------------------------------------------
-- Retryability is data. Among the retryable codes only SOURCE_RUN_FAILED — a
-- genuine per-job condition — consumes retry budget; the other four are
-- deferrals (below) and never burn a user's attempts.
insert into private.worker_failure_codes (code, retryable) values
  ('SOURCE_PROVIDER_UNCONFIGURED', true),
  ('SOURCE_AUTH_FAILED', true),
  ('SOURCE_RATE_LIMITED', true),
  ('SOURCE_PROVIDER_UNAVAILABLE', true),
  ('SOURCE_RUN_FAILED', true),
  ('SOURCE_RUN_REJECTED', false),
  ('SOURCE_MEDIA_UNAVAILABLE', false),
  ('SOURCE_EGRESS_REJECTED', false),
  ('SOURCE_URL_REJECTED', false),
  ('SOURCE_TRANSCRIPT_UNUSABLE', false);

-- Deferrals do not consume retry budget. Provider auth failure was already
-- modelled this way for transcription (TRANSCRIPTION_AUTH_FAILED); the four
-- source codes mirror that precedent exactly, so a bad token or a missing
-- provider can never exhaust a user's five attempts. The existing four entries
-- are preserved verbatim.
create or replace function private.deferral_failure_codes()
returns text[]
language sql immutable set search_path = ''
as $$
  select array[
    'TRANSCRIPTION_RATE_LIMITED',
    'TRANSCRIPTION_AUTH_FAILED',
    'TRANSCRIPTION_QUOTA_EXCEEDED',
    'WORKER_RELEASED',
    'SOURCE_PROVIDER_UNCONFIGURED',
    'SOURCE_AUTH_FAILED',
    'SOURCE_RATE_LIMITED',
    'SOURCE_PROVIDER_UNAVAILABLE'
  ]::text[]
$$;

revoke execute on function private.deferral_failure_codes() from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- public.create_url_ingest_intent
-- ---------------------------------------------------------------------------
create function private.url_job_result(p_job public.transcription_jobs)
returns jsonb
language sql
stable
set search_path = ''
as $$
  select jsonb_build_object(
    'job_id', p_job.id,
    'status', p_job.status,
    'failure_code', p_job.failure_code,
    'source_kind', p_job.source_kind,
    'source_video_id', p_job.source_video_id,
    'source_url', private.youtube_watch_url(p_job.source_video_id),
    'queued_at', p_job.queued_at,
    'created_at', p_job.created_at
  )
$$;

revoke execute on function private.url_job_result(public.transcription_jobs) from public, anon, authenticated, service_role;

-- Reachable directly through the Data API by any authenticated user, so it
-- never trusts the caller for identity, limits or URL shape. It accepts an id,
-- not a URL: a lookalike host, userinfo, a port or a malformed id cannot cross
-- this boundary at all.
create function public.create_url_ingest_intent(
  p_client_request_id uuid,
  p_video_id text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_job public.transcription_jobs;
  v_job_id uuid := gen_random_uuid();
begin
  if v_user_id is null then
    raise exception 'not_authenticated' using errcode = 'P0001';
  end if;
  if p_client_request_id is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  -- Serializes this user's intents for the transaction, released at commit.
  -- This closes the check-then-insert race a bare count(*) leaves open.
  perform pg_advisory_xact_lock(private.url_intent_lock_key(v_user_id));

  perform 1 from public.profiles p where p.id = v_user_id;
  if not found then
    raise exception 'not_authenticated' using errcode = 'P0001';
  end if;

  if p_video_id is null or p_video_id !~ '^[A-Za-z0-9_-]{11}$' then
    raise exception 'url_invalid' using errcode = 'P0001';
  end if;

  -- Idempotency, cross-kind aware. An upload job is NEVER returned as a
  -- successful URL-intent replay.
  select j.* into v_job
    from public.transcription_jobs j
   where j.user_id = v_user_id
     and j.client_request_id = p_client_request_id;

  if v_job.id is not null then
    if v_job.source_kind <> 'url' or v_job.source_video_id is distinct from p_video_id then
      raise exception 'idempotency_key_reused' using errcode = 'P0001';
    end if;
    return private.url_job_result(v_job);
  end if;

  -- URL jobs have no upload_expires_at, so there is nothing to expire lazily.
  if (
    select count(*)
      from public.transcription_jobs j
     where j.user_id = v_user_id
       and j.source_kind = 'url'
       and j.status not in ('COMPLETED', 'FAILED')
  ) >= private.max_active_url_ingests() then
    raise exception 'active_url_ingest_limit' using errcode = 'P0001';
  end if;

  perform private.set_job_transition_context('user', 'job_created');
  insert into public.transcription_jobs (
    id, user_id, client_request_id, source_kind, source_video_id
  )
  values (v_job_id, v_user_id, p_client_request_id, 'url', p_video_id);
  perform private.clear_job_transition_context();

  v_job := private.transition_job(v_job_id, 'QUEUED', 'user', 'url_ingest_queued');

  return private.url_job_result(v_job);
end;
$$;

-- ---------------------------------------------------------------------------
-- public.create_upload_intent — cross-kind idempotency guard
-- ---------------------------------------------------------------------------
-- Byte-identical to the Phase 3 function except for the single source_kind
-- check in the replay branch. Phase 8 makes it possible for
-- (user_id, client_request_id) to name a URL job, which the existing replay
-- branch would otherwise return as an upload. This is the only permitted touch
-- of Phase 3 behaviour and it exists solely to stop Phase 8 breaking Phase 3;
-- no upload-only code path changes.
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

-- ---------------------------------------------------------------------------
-- Source-run write RPCs
-- ---------------------------------------------------------------------------
-- All four assert the job claim, all four are idempotent for the same inputs,
-- and none of them touches job status, the lease, the queue or retry
-- accounting. private.job_source_runs is written here and nowhere else.
create function private.source_run_json(r private.job_source_runs)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select jsonb_build_object(
    'source_run_id', r.id,
    'job_id', r.job_id,
    'cost_state', r.cost_state,
    'cost_micros', r.cost_micros,
    'cost_currency', r.cost_currency,
    'cost_settled_at', r.cost_settled_at,
    'execution_id', r.execution_id,
    'acquisition_id', r.acquisition_id,
    'provider', r.provider,
    'provider_model', r.provider_model,
    'client_ref', r.client_ref,
    'external_run_id', r.external_run_id,
    'state', r.state,
    'provider_status', r.provider_status,
    'created_at', r.created_at,
    'updated_at', r.updated_at,
    'ended_at', r.ended_at
  )
$$;

revoke execute on function private.source_run_json(private.job_source_runs) from public, anon, authenticated, service_role;

-- Resolves the claimed URL job and locks it, so run bookkeeping is serialized
-- against itself without depending on the caller for identity.
create function private.assert_claimed_url_job(p_job_id uuid, p_claim_token uuid)
returns public.transcription_jobs
language plpgsql
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
begin
  if p_job_id is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  select j.* into v_job
    from public.transcription_jobs j
   where j.id = p_job_id
     for update;

  if v_job.id is null then
    raise exception 'job_not_found' using errcode = 'P0001';
  end if;

  perform private.assert_job_claim(v_job.id, p_claim_token);

  if v_job.source_kind <> 'url' then
    raise exception 'invalid_source_kind' using errcode = 'P0001';
  end if;

  return v_job;
end;
$$;

revoke execute on function private.assert_claimed_url_job(uuid, uuid) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- public.begin_source_run — adopt before create
-- ---------------------------------------------------------------------------
-- Returns the existing live (CREATING/RUNNING) run for the job if there is
-- one, so a crash, a lost lease or a re-acquisition resumes the run it already
-- has instead of creating a second one. Only when no live row exists is a new
-- one inserted, and the partial unique index would reject a second anyway.
-- acquisition_id is derived from the Phase 7 attempt record rather than taken
-- from the caller, so run history cannot be attributed to an execution that
-- never happened.
create function public.begin_source_run(
  p_job_id uuid,
  p_claim_token uuid,
  p_provider text,
  p_provider_model text,
  p_client_ref uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
  v_execution_id uuid;
  v_acquisition_id uuid;
  v_run private.job_source_runs;
begin
  if p_provider is null or p_provider_model is null or p_client_ref is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  v_job := private.assert_claimed_url_job(p_job_id, p_claim_token);
  v_execution_id := private.assert_job_claim(v_job.id, p_claim_token);

  -- Adopt first: an existing live row always wins over a new create.
  select r.* into v_run
    from private.job_source_runs r
   where r.job_id = v_job.id
     and r.state in ('CREATING', 'RUNNING')
     for update;

  if v_run.id is not null then
    return jsonb_build_object('adopted', true, 'run', private.source_run_json(v_run));
  end if;

  -- Replay of a create whose response was lost: the same client_ref is already
  -- recorded, but its run has since gone terminal. Return it rather than
  -- minting a second row for the same external attempt.
  select r.* into v_run
    from private.job_source_runs r
   where r.client_ref = p_client_ref;

  if v_run.id is not null then
    if v_run.job_id <> v_job.id then
      raise exception 'source_run_client_ref_reused' using errcode = 'P0001';
    end if;
    return jsonb_build_object('adopted', true, 'run', private.source_run_json(v_run));
  end if;

  select a.acquisition_id into v_acquisition_id
    from public.job_attempts a
   where a.execution_id = v_execution_id;

  if v_acquisition_id is null then
    raise exception 'execution_not_found' using errcode = 'P0001';
  end if;

  insert into private.job_source_runs (
    job_id, execution_id, acquisition_id, provider, provider_model, client_ref
  )
  values (
    v_job.id, v_execution_id, v_acquisition_id, p_provider, p_provider_model, p_client_ref
  )
  returning * into v_run;

  return jsonb_build_object('adopted', false, 'run', private.source_run_json(v_run));
end;
$$;

-- ---------------------------------------------------------------------------
-- public.record_source_run_id — write-once external identity
-- ---------------------------------------------------------------------------
-- Binds the external run id to the client_ref that was embedded in the run
-- input. An existing non-null id is NEVER changed: a differing id is a
-- conflict, not an update, and a retry inserts a new history row instead.
create function public.record_source_run_id(
  p_job_id uuid,
  p_claim_token uuid,
  p_client_ref uuid,
  p_external_run_id text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
  v_run private.job_source_runs;
begin
  if p_client_ref is null
     or p_external_run_id is null
     or p_external_run_id !~ '^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$' then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  v_job := private.assert_claimed_url_job(p_job_id, p_claim_token);

  select r.* into v_run
    from private.job_source_runs r
   where r.client_ref = p_client_ref
     and r.job_id = v_job.id
     for update;

  if v_run.id is null then
    raise exception 'source_run_not_found' using errcode = 'P0001';
  end if;

  if v_run.external_run_id is not null then
    if v_run.external_run_id = p_external_run_id then
      return jsonb_build_object('recorded', false, 'run', private.source_run_json(v_run));
    end if;
    raise exception 'source_run_id_conflict' using errcode = 'P0001';
  end if;

  -- Terminal rows are historical evidence and are never updated again.
  if v_run.state <> 'CREATING' then
    raise exception 'invalid_source_run_state' using errcode = 'P0001';
  end if;

  begin
    update private.job_source_runs
       set external_run_id = p_external_run_id,
           state = 'RUNNING'
     where id = v_run.id
    returning * into v_run;
  exception
    when unique_violation then
      -- The same external run is already bound to a different client_ref.
      raise exception 'source_run_id_conflict' using errcode = 'P0001';
  end;

  return jsonb_build_object('recorded', true, 'run', private.source_run_json(v_run));
end;
$$;

-- ---------------------------------------------------------------------------
-- public.settle_source_run — terminal provider outcomes only
-- ---------------------------------------------------------------------------
create function public.settle_source_run(
  p_job_id uuid,
  p_claim_token uuid,
  p_client_ref uuid,
  p_state text,
  p_provider_status text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
  v_run private.job_source_runs;
begin
  if p_client_ref is null or p_state is null or p_state not in ('SUCCEEDED', 'FAILED') then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;
  if p_provider_status is not null and p_provider_status !~ '^[A-Z][A-Z0-9_-]{0,31}$' then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  v_job := private.assert_claimed_url_job(p_job_id, p_claim_token);

  select r.* into v_run
    from private.job_source_runs r
   where r.client_ref = p_client_ref
     and r.job_id = v_job.id
     for update;

  if v_run.id is null then
    raise exception 'source_run_not_found' using errcode = 'P0001';
  end if;

  if v_run.state = p_state then
    return jsonb_build_object('settled', false, 'run', private.source_run_json(v_run));
  end if;

  if v_run.state not in ('CREATING', 'RUNNING') then
    raise exception 'invalid_source_run_state' using errcode = 'P0001';
  end if;

  -- A run can only have SUCCEEDED if we know which run it was. CREATING ->
  -- FAILED is legitimate (the create call itself was rejected); CREATING ->
  -- SUCCEEDED is not.
  if p_state = 'SUCCEEDED' and v_run.external_run_id is null then
    raise exception 'invalid_source_run_state' using errcode = 'P0001';
  end if;

  -- Terminal run status is NEVER final cost (§3: live evidence showed billing
  -- drifting 5.3x after the terminal poll). A run that reached the provider
  -- therefore enters PENDING here, and only a later explicit reconciliation
  -- may record an amount. A run that never got an external id was never
  -- billable, so it stays NONE.
  update private.job_source_runs
     set state = p_state,
         provider_status = coalesce(p_provider_status, provider_status),
         ended_at = now(),
         cost_state = case
           when external_run_id is not null then 'PENDING'
           else cost_state
         end
   where id = v_run.id
  returning * into v_run;

  return jsonb_build_object('settled', true, 'run', private.source_run_json(v_run));
end;
$$;

-- ---------------------------------------------------------------------------
-- public.orphan_source_run — the adoption window expired with no match
-- ---------------------------------------------------------------------------
-- Only a CREATING row can be orphaned: it is exactly the case where a create
-- may or may not have reached the provider and no external id was ever
-- recovered. A RUNNING row has a known external id and is settled, never
-- orphaned. Orphaning frees the job for a new run under the ordinary Phase 7
-- retry rules while keeping the ambiguous attempt as permanent evidence.
create function public.orphan_source_run(
  p_job_id uuid,
  p_claim_token uuid,
  p_client_ref uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
  v_run private.job_source_runs;
begin
  if p_client_ref is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  v_job := private.assert_claimed_url_job(p_job_id, p_claim_token);

  select r.* into v_run
    from private.job_source_runs r
   where r.client_ref = p_client_ref
     and r.job_id = v_job.id
     for update;

  if v_run.id is null then
    raise exception 'source_run_not_found' using errcode = 'P0001';
  end if;

  if v_run.state = 'ORPHANED' then
    return jsonb_build_object('orphaned', false, 'run', private.source_run_json(v_run));
  end if;

  if v_run.state <> 'CREATING' then
    raise exception 'invalid_source_run_state' using errcode = 'P0001';
  end if;

  update private.job_source_runs
     set state = 'ORPHANED',
         ended_at = now()
   where id = v_run.id
  returning * into v_run;

  return jsonb_build_object('orphaned', true, 'run', private.source_run_json(v_run));
end;
$$;

-- ---------------------------------------------------------------------------
-- Source-run cost settlement
-- ---------------------------------------------------------------------------
-- Exactly one function writes a cost amount, so "settled once, never silently
-- overwritten" is a property of one code path rather than of every caller.
-- It touches no job, no attempt, no ledger row and no status: cost
-- reconciliation can never move a job.
create function private.write_source_run_cost(
  p_run private.job_source_runs,
  p_cost_micros bigint,
  p_cost_currency text
)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  v_run private.job_source_runs := p_run;
begin
  if p_cost_micros is null or p_cost_micros < 0
     or p_cost_currency is null or p_cost_currency !~ '^[A-Z]{3}$' then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  if v_run.cost_state = 'SETTLED' then
    -- Idempotent only for the identical amount. A different amount is a
    -- conflict for an operator to resolve, never a silent overwrite.
    if v_run.cost_micros = p_cost_micros and v_run.cost_currency = p_cost_currency then
      return jsonb_build_object('settled', false, 'run', private.source_run_json(v_run));
    end if;
    raise exception 'source_cost_conflict' using errcode = 'P0001';
  end if;

  -- NONE was never billable; ABANDONED was closed deliberately without a
  -- number and is not reopened by a later guess.
  if v_run.cost_state <> 'PENDING' then
    raise exception 'invalid_source_cost_state' using errcode = 'P0001';
  end if;

  update private.job_source_runs
     set cost_state = 'SETTLED',
         cost_micros = p_cost_micros,
         cost_currency = p_cost_currency,
         cost_settled_at = now()
   where id = v_run.id
  returning * into v_run;

  return jsonb_build_object('settled', true, 'run', private.source_run_json(v_run));
end;
$$;

revoke execute on function private.write_source_run_cost(private.job_source_runs, bigint, text)
  from public, anon, authenticated, service_role;

-- In-window settlement, while the worker still holds the job's claim.
create function public.record_source_run_cost(
  p_job_id uuid,
  p_claim_token uuid,
  p_client_ref uuid,
  p_cost_micros bigint,
  p_cost_currency text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
  v_run private.job_source_runs;
begin
  if p_client_ref is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  v_job := private.assert_claimed_url_job(p_job_id, p_claim_token);

  select r.* into v_run
    from private.job_source_runs r
   where r.client_ref = p_client_ref
     and r.job_id = v_job.id
     for update;

  if v_run.id is null then
    raise exception 'source_run_not_found' using errcode = 'P0001';
  end if;

  return private.write_source_run_cost(v_run, p_cost_micros, p_cost_currency);
end;
$$;

-- Out-of-window reconciliation. Deliberately claim-free: the execution that
-- created the run has ended by the time the provider's billing reconciles, so
-- requiring a claim would make the item permanently unrecoverable. It is
-- keyed by the source-run id, reaches nothing but that one row, and is
-- service_role-only like every other Phase 7 recovery entry point.
create function public.reconcile_source_run_cost(
  p_source_run_id uuid,
  p_cost_micros bigint,
  p_cost_currency text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_run private.job_source_runs;
begin
  if p_source_run_id is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  select r.* into v_run
    from private.job_source_runs r
   where r.id = p_source_run_id
     for update;

  if v_run.id is null then
    raise exception 'source_run_not_found' using errcode = 'P0001';
  end if;

  return private.write_source_run_cost(v_run, p_cost_micros, p_cost_currency);
end;
$$;

-- Reconciliation gave up. Records that fact durably and records NO amount:
-- an unknown cost stays unknown rather than becoming a fabricated number.
create function public.abandon_source_cost_reconciliation(p_source_run_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_run private.job_source_runs;
begin
  if p_source_run_id is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  select r.* into v_run
    from private.job_source_runs r
   where r.id = p_source_run_id
     for update;

  if v_run.id is null then
    raise exception 'source_run_not_found' using errcode = 'P0001';
  end if;

  if v_run.cost_state = 'ABANDONED' then
    return jsonb_build_object('abandoned', false, 'run', private.source_run_json(v_run));
  end if;

  if v_run.cost_state <> 'PENDING' then
    raise exception 'invalid_source_cost_state' using errcode = 'P0001';
  end if;

  update private.job_source_runs
     set cost_state = 'ABANDONED'
   where id = v_run.id
  returning * into v_run;

  return jsonb_build_object('abandoned', true, 'run', private.source_run_json(v_run));
end;
$$;

-- How recovery finds an unsettled source cost. Oldest first, optionally only
-- those that have been pending longer than a caller-supplied settling grace.
-- Read-only, and it exposes the external run id because re-reading the run is
-- the entire point; it exposes no token, URL or payload.
create function public.list_unsettled_source_costs(
  p_limit integer default 50,
  p_min_age_seconds integer default 0
)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(x order by x.ended_at), '[]'::jsonb)
    from (
      select r.id as source_run_id,
             r.job_id,
             r.provider,
             r.provider_model,
             r.external_run_id,
             r.state,
             r.provider_status,
             r.ended_at
        from private.job_source_runs r
       where r.cost_state = 'PENDING'
         and r.ended_at <= now() - make_interval(secs => greatest(coalesce(p_min_age_seconds, 0), 0))
       order by r.ended_at
       limit greatest(coalesce(p_limit, 50), 1)
    ) x
$$;

-- ---------------------------------------------------------------------------
-- public.reserve_url_media
-- ---------------------------------------------------------------------------
-- Server-authoritative end to end: the caller supplies no path, no bucket and
-- no id. The reservation reuses the Phase 3 media_assets contract unchanged,
-- so every existing CHECK, the object-path shape and the Phase 4 probe
-- invariants keep applying to ingested media exactly as to an upload.
--
-- declared_size_bytes is the technical ceiling rather than a known size: the
-- byte count of ingested media is unknown until it has been streamed, and
-- finalize_url_media enforces the actual count against this ceiling.
create function public.reserve_url_media(
  p_job_id uuid,
  p_claim_token uuid,
  p_extension text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
  v_asset public.media_assets;
  v_content_type text;
  v_asset_id uuid := gen_random_uuid();
begin
  if p_extension is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  v_job := private.assert_claimed_url_job(p_job_id, p_claim_token);

  select mt.content_type into v_content_type
    from private.media_types mt
   where mt.extension = lower(p_extension);

  if v_content_type is null then
    raise exception 'unsupported_file_type' using errcode = 'P0001';
  end if;

  select a.* into v_asset
    from public.media_assets a
   where a.job_id = v_job.id
     for update;

  -- Idempotent: the reservation path is deterministic, so a retry re-uses it
  -- (deleting and rewriting the object) rather than reserving a second one.
  if v_asset.id is not null then
    if v_asset.file_extension <> lower(p_extension) then
      raise exception 'media_already_reserved' using errcode = 'P0001';
    end if;
    return jsonb_build_object(
      'reserved', false,
      'job_id', v_job.id,
      'media_asset_id', v_asset.id,
      'bucket_id', v_asset.bucket_id,
      'object_path', v_asset.object_path,
      'file_extension', v_asset.file_extension,
      'content_type', v_asset.content_type,
      'max_size_bytes', v_asset.declared_size_bytes,
      'upload_completed_at', v_asset.upload_completed_at
    );
  end if;

  if v_job.status <> 'DOWNLOADING' then
    raise exception 'invalid_job_state' using errcode = 'P0001';
  end if;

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
    v_job.user_id,
    v_job.id,
    'user-media',
    lower(p_extension),
    v_job.user_id::text || '/' || v_job.id::text || '/' || v_asset_id::text || '.' || lower(p_extension),
    -- Display name only, never part of the object key. The video id is already
    -- CHECK-constrained to [A-Za-z0-9_-]{11}.
    v_job.source_video_id || '.' || lower(p_extension),
    null,
    v_content_type,
    private.max_upload_bytes()
  )
  returning * into v_asset;

  return jsonb_build_object(
    'reserved', true,
    'job_id', v_job.id,
    'media_asset_id', v_asset.id,
    'bucket_id', v_asset.bucket_id,
    'object_path', v_asset.object_path,
    'file_extension', v_asset.file_extension,
    'content_type', v_asset.content_type,
    'max_size_bytes', v_asset.declared_size_bytes,
    'upload_completed_at', v_asset.upload_completed_at
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- public.finalize_url_media
-- ---------------------------------------------------------------------------
-- Snapshots the live storage.objects row and verifies bucket, path, owner,
-- byte count and content type against the reservation before recording the
-- verified fields once. upload_completed_at is REUSED, not reinterpreted: for
-- an upload it means "the stored object was verified and its metadata recorded
-- once", and it means exactly that here, which is what lets get_media_source
-- and record_media_probe work unchanged.
--
-- No storage policy is weakened. An authenticated user cannot create the
-- object at this path at all: the Phase 3 INSERT policy requires a live
-- UPLOADING reservation with an unexpired upload_expires_at, and a URL job is
-- never UPLOADING and has no upload_expires_at. The object can therefore only
-- come from the service-role writer, which storage-api records with a null
-- owner; a non-null owner that is not the job owner is rejected outright.
create function public.finalize_url_media(
  p_job_id uuid,
  p_claim_token uuid,
  p_size_bytes bigint,
  p_content_type text,
  p_storage_object_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
  v_asset public.media_assets;
  v_object record;
  v_size_text text;
  v_mimetype text;
begin
  if p_size_bytes is null or p_size_bytes <= 0
     or p_content_type is null or p_storage_object_id is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  v_job := private.assert_claimed_url_job(p_job_id, p_claim_token);

  select a.* into v_asset
    from public.media_assets a
   where a.job_id = v_job.id
     for update;

  if v_asset.id is null then
    raise exception 'media_not_reserved' using errcode = 'P0001';
  end if;

  -- Exact replay of a finalize whose response was lost.
  if v_asset.upload_completed_at is not null then
    if v_asset.size_bytes = p_size_bytes and v_asset.storage_object_id = p_storage_object_id then
      return jsonb_build_object(
        'finalized', false,
        'job_id', v_job.id,
        'media_asset_id', v_asset.id,
        'size_bytes', v_asset.size_bytes,
        'content_type', v_asset.content_type,
        'upload_completed_at', v_asset.upload_completed_at
      );
    end if;
    raise exception 'media_already_finalized' using errcode = 'P0001';
  end if;

  if p_size_bytes > v_asset.declared_size_bytes then
    raise exception 'media_too_large' using errcode = 'P0001';
  end if;
  if p_content_type <> v_asset.content_type then
    raise exception 'media_content_type_mismatch' using errcode = 'P0001';
  end if;

  select o.id, o.owner_id, o.metadata
    into v_object
    from storage.objects o
   where o.bucket_id = v_asset.bucket_id
     and o.name = v_asset.object_path;

  if v_object.id is null then
    raise exception 'media_object_missing' using errcode = 'P0001';
  end if;
  if v_object.id <> p_storage_object_id then
    raise exception 'media_object_mismatch' using errcode = 'P0001';
  end if;
  if v_object.owner_id is not null and v_object.owner_id is distinct from v_job.user_id::text then
    raise exception 'media_owner_mismatch' using errcode = 'P0001';
  end if;

  v_size_text := v_object.metadata ->> 'size';
  v_mimetype := v_object.metadata ->> 'mimetype';

  if v_size_text is null or v_size_text !~ '^[0-9]{1,19}$' or v_mimetype is null then
    raise exception 'media_object_incomplete' using errcode = 'P0001';
  end if;
  if v_size_text::bigint <> p_size_bytes then
    raise exception 'media_size_mismatch' using errcode = 'P0001';
  end if;
  if v_mimetype <> v_asset.content_type then
    raise exception 'media_content_type_mismatch' using errcode = 'P0001';
  end if;

  update public.media_assets
     set size_bytes = p_size_bytes,
         storage_object_id = v_object.id,
         upload_completed_at = now()
   where id = v_asset.id
  returning * into v_asset;

  return jsonb_build_object(
    'finalized', true,
    'job_id', v_job.id,
    'media_asset_id', v_asset.id,
    'size_bytes', v_asset.size_bytes,
    'content_type', v_asset.content_type,
    'upload_completed_at', v_asset.upload_completed_at
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- public.advance_url_job_to_finalizing
-- ---------------------------------------------------------------------------
-- The only way to traverse EXTRACTING_AUDIO -> FINALIZING. It is URL-only and
-- requires a recorded probe, because an external transcript may only be
-- validated against a PROBED media duration. private.stage_predecessor is
-- untouched, so public.advance_transcription_job still maps FINALIZING to
-- MERGING and no upload job can reach this edge.
create function public.advance_url_job_to_finalizing(
  p_job_id uuid,
  p_claim_token uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
  v_execution_id uuid;
  v_probed_at timestamptz;
begin
  v_job := private.assert_claimed_url_job(p_job_id, p_claim_token);
  v_execution_id := private.assert_job_claim(v_job.id, p_claim_token);

  if v_job.status = 'FINALIZING' then
    return jsonb_build_object(
      'job_id', v_job.id, 'status', v_job.status,
      'execution_id', v_execution_id, 'advanced', false
    );
  end if;

  if v_job.status <> 'EXTRACTING_AUDIO' then
    raise exception 'invalid_job_state' using errcode = 'P0001';
  end if;

  select a.probed_at into v_probed_at
    from public.media_assets a
   where a.job_id = v_job.id;

  if v_probed_at is null then
    raise exception 'media_not_probed' using errcode = 'P0001';
  end if;

  v_job := private.transition_job(
    v_job.id, 'FINALIZING', 'worker', 'external_transcript_accepted'
  );

  return jsonb_build_object(
    'job_id', v_job.id, 'status', v_job.status,
    'execution_id', v_execution_id, 'advanced', true
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- Acquisition: media verification becomes source-kind aware
-- ---------------------------------------------------------------------------
-- NOT in the phase-8.md Step 4 list, and required by it. The Phase 7 acquirer
-- (20260919090500:273) picks the oldest due QUEUED job and then raises
-- media_not_verified unconditionally if that job has no verified media asset.
-- A URL job has none by construction: it is QUEUED the moment the intent is
-- created, and its media is materialized by the worker during DOWNLOADING
-- through reserve_url_media / finalize_url_media. Without this change the
-- first QUEUED URL job would not merely fail to be acquired — it would abort
-- every acquire transaction for as long as it remained the oldest due job,
-- stalling the queue for FILE jobs too.
--
-- The change is exactly one condition. The upload path is untouched: an upload
-- job still requires a verified media_assets row before any worker may claim
-- it. Nothing else in the function differs from the Phase 7 text.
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

revoke execute on function public.acquire_next_transcription_job(uuid, uuid, text, text, integer, integer)
  from public, anon, authenticated;
grant execute on function public.acquire_next_transcription_job(uuid, uuid, text, text, integer, integer) to service_role;

-- ---------------------------------------------------------------------------
-- Privileges
-- ---------------------------------------------------------------------------
-- The intent RPC is a user action; every run and media RPC is worker-only.
revoke execute on function public.create_url_ingest_intent(uuid, text) from public, anon, service_role;
grant execute on function public.create_url_ingest_intent(uuid, text) to authenticated;

revoke execute on function public.begin_source_run(uuid, uuid, text, text, uuid) from public, anon, authenticated;
revoke execute on function public.record_source_run_id(uuid, uuid, uuid, text) from public, anon, authenticated;
revoke execute on function public.settle_source_run(uuid, uuid, uuid, text, text) from public, anon, authenticated;
revoke execute on function public.orphan_source_run(uuid, uuid, uuid) from public, anon, authenticated;
revoke execute on function public.record_source_run_cost(uuid, uuid, uuid, bigint, text) from public, anon, authenticated;
revoke execute on function public.reconcile_source_run_cost(uuid, bigint, text) from public, anon, authenticated;
revoke execute on function public.abandon_source_cost_reconciliation(uuid) from public, anon, authenticated;
revoke execute on function public.list_unsettled_source_costs(integer, integer) from public, anon, authenticated;
revoke execute on function public.reserve_url_media(uuid, uuid, text) from public, anon, authenticated;
revoke execute on function public.finalize_url_media(uuid, uuid, bigint, text, uuid) from public, anon, authenticated;
revoke execute on function public.advance_url_job_to_finalizing(uuid, uuid) from public, anon, authenticated;

grant execute on function public.begin_source_run(uuid, uuid, text, text, uuid) to service_role;
grant execute on function public.record_source_run_id(uuid, uuid, uuid, text) to service_role;
grant execute on function public.settle_source_run(uuid, uuid, uuid, text, text) to service_role;
grant execute on function public.orphan_source_run(uuid, uuid, uuid) to service_role;
grant execute on function public.record_source_run_cost(uuid, uuid, uuid, bigint, text) to service_role;
grant execute on function public.reconcile_source_run_cost(uuid, bigint, text) to service_role;
grant execute on function public.abandon_source_cost_reconciliation(uuid) to service_role;
grant execute on function public.list_unsettled_source_costs(integer, integer) to service_role;
grant execute on function public.reserve_url_media(uuid, uuid, text) to service_role;
grant execute on function public.finalize_url_media(uuid, uuid, bigint, text, uuid) to service_role;
grant execute on function public.advance_url_job_to_finalizing(uuid, uuid) to service_role;
