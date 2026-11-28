-- Phase 7 B10 — source-media retention metadata.
--
-- Design notes:
--   * "Delete the source media" and "delete the transcription" are different
--     operations. Phase 7 implements only the former.
--   * The media_assets ROW is never deleted for a completed job. Phase 6's
--     read_transcript_page INNER JOINs media_assets for duration_ms and
--     has_video_stream, so removing the row would break transcript reading
--     entirely. Only the Storage object goes; the row is marked.
--   * Nothing in the schema references media_assets, so marking or clearing a
--     media asset cannot cascade into transcripts, segments, edits or exports.

alter table public.media_assets
  add column media_deleted_at timestamptz,
  add column media_deleted_reason text
    check (media_deleted_reason in ('RETENTION', 'USER_REQUEST', 'UPLOAD_ABANDONED', 'JOB_FAILED')),
  add column retention_due_at timestamptz,
  add constraint media_assets_deletion_pairing
    check ((media_deleted_at is null) = (media_deleted_reason is null));

comment on column public.media_assets.retention_due_at is
  'When the Storage object becomes eligible for deletion. Written once at settlement; never set for retryable states.';
comment on column public.media_assets.media_deleted_at is
  'Set when the Storage object has been removed. The row itself is retained: Phase 6 transcript reads depend on it.';

create index media_assets_retention_due_idx
  on public.media_assets (retention_due_at)
  where retention_due_at is not null and media_deleted_at is null;

-- Retention policy constants. Documented here so the policy is data, not a
-- number buried in worker code.
create function private.completed_media_retention_days() returns integer
language sql immutable set search_path = '' as $$ select 30 $$;

create function private.failed_media_grace_days() returns integer
language sql immutable set search_path = '' as $$ select 7 $$;

create function private.abandoned_upload_grace_days() returns integer
language sql immutable set search_path = '' as $$ select 1 $$;

revoke execute on function private.completed_media_retention_days() from public, anon, authenticated, service_role;
revoke execute on function private.failed_media_grace_days() from public, anon, authenticated, service_role;
revoke execute on function private.abandoned_upload_grace_days() from public, anon, authenticated, service_role;

-- Idempotent, replay-safe writer. Only ever sets retention_due_at when it is
-- still null, so a settlement replay cannot move a deletion deadline, and a
-- retryable state can never schedule a deletion.
create function private.schedule_media_retention(p_job_id uuid, p_status public.job_status)
returns timestamptz
language plpgsql
set search_path = ''
as $$
declare
  v_due timestamptz;
begin
  if p_status = 'COMPLETED' then
    v_due := now() + make_interval(days => private.completed_media_retention_days());
  elsif p_status = 'FAILED' then
    v_due := now() + make_interval(days => private.failed_media_grace_days());
  else
    -- QUEUED / FAILED_RETRYABLE / worker stages: the source is still needed.
    return null;
  end if;

  update public.media_assets
     set retention_due_at = v_due
   where job_id = p_job_id
     and retention_due_at is null
     and media_deleted_at is null
  returning retention_due_at into v_due;

  return v_due;
end;
$$;

revoke execute on function private.schedule_media_retention(uuid, public.job_status) from public, anon, authenticated, service_role;
