-- Phase 3 — transcription_jobs, media_assets, job_events + guarded job state machine.
--
-- Design notes:
--   * job_status carries the full MASTER_SPEC §24 vocabulary, but only the
--     edges listed in private.job_status_transitions are legal. Phase 3 seeds
--     CREATED→UPLOADING, UPLOADING→QUEUED, UPLOADING→FAILED. Later phases add
--     edges with additive inserts.
--   * Status never changes without an event. A BEFORE trigger rejects any
--     status change (or job insert) that was not made through the private
--     transition context, and rejects edges missing from the transition table.
--     An AFTER trigger appends the job_events row in the same transaction.
--   * Application roles (anon, authenticated) only get owner-scoped SELECT.
--     All writes happen inside hardened SECURITY DEFINER RPCs (next migration).
--   * job_events is append-only for every role: no UPDATE ever, and DELETE only
--     through the ON DELETE CASCADE from auth.users → transcription_jobs.

-- ---------------------------------------------------------------------------
-- Types
-- ---------------------------------------------------------------------------
create type public.job_status as enum (
  'CREATED',
  'UPLOADING',
  'QUEUED',
  'CLAIMED',
  'DOWNLOADING',
  'EXTRACTING_AUDIO',
  'CHUNKING',
  'TRANSCRIBING',
  'MERGING',
  'FINALIZING',
  'COMPLETED',
  'FAILED_RETRYABLE',
  'FAILED'
);

-- 'worker' is reserved for Phase 4; Phase 3 writes only 'user' and 'system'.
create type public.job_event_actor as enum ('user', 'system', 'worker');

-- ---------------------------------------------------------------------------
-- public.transcription_jobs
-- ---------------------------------------------------------------------------
create table public.transcription_jobs (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  status public.job_status not null default 'CREATED',
  client_request_id uuid not null,
  failure_code text,
  upload_expires_at timestamptz,
  queued_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint transcription_jobs_user_request_key unique (user_id, client_request_id),
  -- Target for composite (job_id, user_id) FKs so child rows cannot point at
  -- a job owned by a different user.
  constraint transcription_jobs_id_user_key unique (id, user_id),
  constraint transcription_jobs_failure_code_format
    check (failure_code is null or failure_code ~ '^[A-Z][A-Z0-9_]{0,63}$'),
  constraint transcription_jobs_failed_requires_code
    check (status <> 'FAILED' or failure_code is not null),
  constraint transcription_jobs_code_requires_failure
    check (failure_code is null or status in ('FAILED', 'FAILED_RETRYABLE')),
  constraint transcription_jobs_queued_requires_timestamp
    check (status <> 'QUEUED' or queued_at is not null)
);

comment on table public.transcription_jobs is
  'One transcription-processing job per source upload. Status changes only via private.transition_job.';
comment on column public.transcription_jobs.upload_expires_at is
  'Deadline for the browser TUS upload (24h, matching the Supabase TUS upload URL lifetime).';

create index transcription_jobs_user_created_idx
  on public.transcription_jobs (user_id, created_at desc);

-- Stale-upload lookups (lazy expiry now, Phase 7 sweep later).
create index transcription_jobs_uploading_expiry_idx
  on public.transcription_jobs (user_id, upload_expires_at)
  where status = 'UPLOADING';

create trigger transcription_jobs_set_updated_at
before update on public.transcription_jobs
for each row execute function public.set_updated_at();

-- ---------------------------------------------------------------------------
-- public.media_assets
-- ---------------------------------------------------------------------------
create table public.media_assets (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  job_id uuid not null,
  bucket_id text not null,
  file_extension text not null,
  object_path text not null,
  original_filename text not null,
  declared_mime_type text,
  content_type text not null,
  declared_size_bytes bigint not null,
  size_bytes bigint,
  storage_object_id uuid,
  upload_completed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint media_assets_job_fkey
    foreign key (job_id, user_id)
    references public.transcription_jobs (id, user_id)
    on delete cascade,
  -- Phase 3: exactly one source media asset per job.
  constraint media_assets_job_key unique (job_id),
  constraint media_assets_object_key unique (bucket_id, object_path),
  constraint media_assets_bucket_check check (bucket_id = 'user-media'),
  constraint media_assets_extension_format check (file_extension ~ '^[a-z0-9]{1,10}$'),
  -- The object key is fully server-derived; the original filename never
  -- appears in it.
  constraint media_assets_object_path_shape check (
    object_path = user_id::text || '/' || job_id::text || '/' || id::text || '.' || file_extension
  ),
  constraint media_assets_original_filename_length
    check (char_length(original_filename) between 1 and 255),
  constraint media_assets_declared_size_positive check (declared_size_bytes > 0),
  constraint media_assets_size_nonnegative check (size_bytes is null or size_bytes >= 0),
  constraint media_assets_verification_all_or_nothing check (
    (upload_completed_at is null and size_bytes is null and storage_object_id is null)
    or (upload_completed_at is not null and size_bytes is not null and storage_object_id is not null)
  )
);

comment on table public.media_assets is
  'Source media reservation (created with the upload intent) and its verified Storage object.';
comment on column public.media_assets.original_filename is
  'Sanitized display name only. Never used as, or inside, a Storage object key.';

create index media_assets_user_idx on public.media_assets (user_id);

create trigger media_assets_set_updated_at
before update on public.media_assets
for each row execute function public.set_updated_at();

-- Reservation columns are immutable; verification columns are set once.
create function private.guard_media_asset_update()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if new.id <> old.id
     or new.user_id <> old.user_id
     or new.job_id <> old.job_id
     or new.bucket_id <> old.bucket_id
     or new.file_extension <> old.file_extension
     or new.object_path <> old.object_path
     or new.original_filename <> old.original_filename
     or new.declared_mime_type is distinct from old.declared_mime_type
     or new.content_type <> old.content_type
     or new.declared_size_bytes <> old.declared_size_bytes
     or new.created_at <> old.created_at then
    raise exception 'media_assets reservation columns are immutable'
      using errcode = '42501';
  end if;

  if (old.upload_completed_at is not null
      and new.upload_completed_at is distinct from old.upload_completed_at)
     or (old.size_bytes is not null and new.size_bytes is distinct from old.size_bytes)
     or (old.storage_object_id is not null
         and new.storage_object_id is distinct from old.storage_object_id) then
    raise exception 'media_assets verification columns can only be set once'
      using errcode = '42501';
  end if;

  return new;
end;
$$;

revoke execute on function private.guard_media_asset_update() from public, anon, authenticated, service_role;

create trigger media_assets_guard_update
before update on public.media_assets
for each row execute function private.guard_media_asset_update();

-- ---------------------------------------------------------------------------
-- public.job_events (append-only)
-- ---------------------------------------------------------------------------
create table public.job_events (
  id bigint generated always as identity primary key,
  job_id uuid not null,
  user_id uuid not null,
  from_status public.job_status,
  to_status public.job_status not null,
  actor public.job_event_actor not null,
  reason text not null,
  created_at timestamptz not null default now(),
  constraint job_events_job_fkey
    foreign key (job_id, user_id)
    references public.transcription_jobs (id, user_id)
    on delete cascade,
  constraint job_events_status_changes check (from_status is distinct from to_status),
  -- Phase 3 vocabulary: job_created, upload_started, upload_finalized,
  -- upload_cancelled, upload_expired, upload_verification_failed.
  constraint job_events_reason_format check (reason ~ '^[a-z][a-z0-9_]{0,63}$')
);

comment on table public.job_events is
  'Append-only audit log: exactly one row per job status change, written by trigger.';

create index job_events_job_idx on public.job_events (job_id, id);

create function private.guard_job_events_immutable()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  -- Cascade deletes (auth user removal) arrive through the referential-action
  -- trigger, so the nesting depth is > 1. Any direct DELETE is depth 1.
  if tg_op = 'DELETE' and pg_trigger_depth() > 1 then
    return old;
  end if;
  raise exception 'job_events is append-only' using errcode = '42501';
end;
$$;

revoke execute on function private.guard_job_events_immutable() from public, anon, authenticated, service_role;

create trigger job_events_append_only
before update or delete on public.job_events
for each row execute function private.guard_job_events_immutable();

-- ---------------------------------------------------------------------------
-- Legal transitions
-- ---------------------------------------------------------------------------
create table private.job_status_transitions (
  from_status public.job_status not null,
  to_status public.job_status not null,
  primary key (from_status, to_status),
  constraint job_status_transitions_distinct check (from_status <> to_status)
);

comment on table private.job_status_transitions is
  'Allow-list of job status edges. Phase 3 edges only; later phases add rows additively.';

insert into private.job_status_transitions (from_status, to_status) values
  ('CREATED', 'UPLOADING'),
  ('UPLOADING', 'QUEUED'),
  ('UPLOADING', 'FAILED');

revoke all on table private.job_status_transitions from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Transition context + helper
-- ---------------------------------------------------------------------------
-- The context is a pair of transaction-local settings. They are set only by
-- the private helpers below, which only SECURITY DEFINER RPCs can execute.
create function private.set_job_transition_context(
  p_actor public.job_event_actor,
  p_reason text
)
returns void
language plpgsql
security invoker
set search_path = ''
as $$
begin
  perform set_config('app.job_transition_actor', p_actor::text, true);
  perform set_config('app.job_transition_reason', p_reason, true);
end;
$$;

create function private.clear_job_transition_context()
returns void
language plpgsql
security invoker
set search_path = ''
as $$
begin
  perform set_config('app.job_transition_actor', '', true);
  perform set_config('app.job_transition_reason', '', true);
end;
$$;

create function private.transition_job(
  p_job_id uuid,
  p_to_status public.job_status,
  p_actor public.job_event_actor,
  p_reason text,
  p_failure_code text default null
)
returns public.transcription_jobs
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
begin
  perform private.set_job_transition_context(p_actor, p_reason);

  update public.transcription_jobs
     set status = p_to_status,
         failure_code = p_failure_code,
         queued_at = case when p_to_status = 'QUEUED' then now() else queued_at end
   where id = p_job_id
  returning * into v_job;

  perform private.clear_job_transition_context();

  if v_job.id is null then
    raise exception 'job_not_found' using errcode = 'P0002';
  end if;

  return v_job;
end;
$$;

revoke execute on function private.set_job_transition_context(public.job_event_actor, text) from public, anon, authenticated, service_role;
revoke execute on function private.clear_job_transition_context() from public, anon, authenticated, service_role;
revoke execute on function private.transition_job(uuid, public.job_status, public.job_event_actor, text, text) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Guard + event triggers on transcription_jobs
-- ---------------------------------------------------------------------------
create function private.guard_transcription_job_write()
returns trigger
language plpgsql
-- DEFINER so the transition allow-list is readable no matter which role
-- issued the write (e.g. a future service-role worker).
security definer
set search_path = ''
as $$
declare
  v_actor text := coalesce(current_setting('app.job_transition_actor', true), '');
  v_reason text := coalesce(current_setting('app.job_transition_reason', true), '');
begin
  if tg_op = 'INSERT' then
    if new.status <> 'CREATED' or new.failure_code is not null or new.queued_at is not null then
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
        or new.upload_expires_at is distinct from old.upload_expires_at then
    raise exception 'status-bound job columns change only with a status transition'
      using errcode = '42501';
  end if;

  return new;
end;
$$;

create function private.record_job_status_event()
returns trigger
language plpgsql
-- DEFINER because no application role holds INSERT on job_events.
security definer
set search_path = ''
as $$
begin
  insert into public.job_events (job_id, user_id, from_status, to_status, actor, reason)
  values (
    new.id,
    new.user_id,
    case when tg_op = 'UPDATE' then old.status end,
    new.status,
    current_setting('app.job_transition_actor')::public.job_event_actor,
    current_setting('app.job_transition_reason')
  );
  return null;
end;
$$;

revoke execute on function private.guard_transcription_job_write() from public, anon, authenticated, service_role;
revoke execute on function private.record_job_status_event() from public, anon, authenticated, service_role;

-- Trigger names sort before *_set_updated_at so the guard runs first.
create trigger transcription_jobs_guard_write
before insert or update on public.transcription_jobs
for each row execute function private.guard_transcription_job_write();

create trigger transcription_jobs_record_insert_event
after insert on public.transcription_jobs
for each row execute function private.record_job_status_event();

create trigger transcription_jobs_record_status_event
after update of status on public.transcription_jobs
for each row
when (old.status is distinct from new.status)
execute function private.record_job_status_event();

-- ---------------------------------------------------------------------------
-- Privileges
-- ---------------------------------------------------------------------------
-- Supabase grants ALL on new public tables to anon/authenticated/service_role
-- by default. Narrow that to owner-scoped reads for application roles.
revoke all on table public.transcription_jobs, public.media_assets, public.job_events from anon;
revoke all on table public.transcription_jobs, public.media_assets, public.job_events from authenticated;
grant select on table public.transcription_jobs, public.media_assets, public.job_events to authenticated;

-- Events are written only by the trigger above, for every role.
revoke insert, update, delete, truncate on table public.job_events from service_role;

-- ---------------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------------
alter table public.transcription_jobs enable row level security;
alter table public.media_assets enable row level security;
alter table public.job_events enable row level security;

create policy "transcription_jobs_select_own"
on public.transcription_jobs
for select
to authenticated
using ((select auth.uid()) = user_id);

create policy "media_assets_select_own"
on public.media_assets
for select
to authenticated
using ((select auth.uid()) = user_id);

create policy "job_events_select_own"
on public.job_events
for select
to authenticated
using ((select auth.uid()) = user_id);

-- No INSERT / UPDATE / DELETE policies for any application role: every write
-- goes through the SECURITY DEFINER upload RPCs.
