-- Phase 4 — media probe metadata + narrow worker RPCs.
--
-- Design notes:
--   * Additive only. Phase 3 migrations are not edited.
--   * media_assets gains exactly three derived probe fields: duration_ms
--     (authoritative decoded/prepared-audio timeline length, integer ms),
--     has_video_stream, probed_at. Full ffprobe output, tags, codecs, sample
--     rate, channels, and bit rate are NOT persisted; they live in the
--     worker's PreparedMedia result and trusted structured logs only.
--   * Worker access goes through two SECURITY DEFINER RPCs executable only by
--     service_role (the role behind the worker-only sb_secret_ key):
--       get_media_source(job_id)   read-only source + live storage.objects snapshot
--       record_media_probe(...)    writes only the derived probe fields
--   * Neither RPC changes job status or writes job_events: Phase 4 does not
--     transition jobs. The structured log + probed_at are the audit evidence
--     for the derived write.
--   * service_role loses raw INSERT/UPDATE/DELETE/TRUNCATE on media_assets;
--     the probe RPC (owned by postgres) is the only worker write path. SELECT
--     stays. No RLS policy changes.

-- ---------------------------------------------------------------------------
-- Probe columns
-- ---------------------------------------------------------------------------
alter table public.media_assets
  add column duration_ms integer,
  add column has_video_stream boolean,
  add column probed_at timestamptz;

alter table public.media_assets
  add constraint media_assets_probe_all_or_nothing check (
    (duration_ms is null and has_video_stream is null and probed_at is null)
    or (duration_ms is not null and has_video_stream is not null and probed_at is not null)
  ),
  add constraint media_assets_probe_requires_verified_upload
    check (probed_at is null or upload_completed_at is not null),
  add constraint media_assets_duration_positive
    check (duration_ms is null or duration_ms > 0);

comment on column public.media_assets.duration_ms is
  'Decoded prepared-audio duration in integer milliseconds (authoritative; not the container header duration).';
comment on column public.media_assets.has_video_stream is
  'Source has at least one non-attached-picture video stream (probe-derived).';
comment on column public.media_assets.probed_at is
  'When the worker last recorded probe-derived fields.';

-- ---------------------------------------------------------------------------
-- Technical limit (not a product quota)
-- ---------------------------------------------------------------------------
-- 12 h media ceiling; must match DEFAULT_MEDIA_LIMITS.maxDurationMs in
-- workers/transcription-worker/src/media/limits.ts.
create function private.max_media_duration_ms()
returns integer
language sql
immutable
set search_path = ''
as $$ select 43200000 $$;

revoke execute on function private.max_media_duration_ms() from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- public.get_media_source
-- ---------------------------------------------------------------------------
-- Returns only what the worker needs to download and verify one QUEUED job's
-- finalized source, plus a live snapshot of the storage.objects row. The
-- worker compares the snapshot with the Phase 3 verified fields before the
-- download and re-reads it afterwards to detect replacement or deletion.
create function public.get_media_source(p_job_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
  v_asset public.media_assets;
  v_object record;
begin
  if p_job_id is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  select j.* into v_job from public.transcription_jobs j where j.id = p_job_id;
  if v_job.id is null then
    raise exception 'job_not_found' using errcode = 'P0001';
  end if;
  -- Phase 4 processes only QUEUED jobs and never claims them. The execution
  -- lifecycle phase widens this together with its status transitions.
  if v_job.status <> 'QUEUED' then
    raise exception 'job_not_processable' using errcode = 'P0001';
  end if;

  select a.* into v_asset from public.media_assets a where a.job_id = v_job.id;
  if v_asset.id is null or v_asset.upload_completed_at is null then
    raise exception 'media_not_verified' using errcode = 'P0001';
  end if;

  select o.id, o.version, o.metadata, o.updated_at
    into v_object
    from storage.objects o
   where o.bucket_id = v_asset.bucket_id
     and o.name = v_asset.object_path;

  return jsonb_build_object(
    'job_id', v_job.id,
    'job_status', v_job.status,
    'media_asset_id', v_asset.id,
    'bucket_id', v_asset.bucket_id,
    'object_path', v_asset.object_path,
    'file_extension', v_asset.file_extension,
    'content_type', v_asset.content_type,
    'size_bytes', v_asset.size_bytes,
    'storage_object_id', v_asset.storage_object_id,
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
        -- Verified against storage-api v1.72.1: an overwrite (upsert/update)
        -- keeps objects.id but changes version, eTag and updated_at, and the
        -- storage.objects BEFORE UPDATE trigger sets updated_at = now() on
        -- every row update. Any rewrite after finalize_upload therefore has
        -- updated_at > upload_completed_at. Compared here, on one clock, at
        -- full precision.
        'modified_after_verification', v_object.updated_at > v_asset.upload_completed_at
      )
    end
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- public.record_media_probe
-- ---------------------------------------------------------------------------
-- Writes only the derived probe fields. Idempotent: identical values are a
-- no-op (probed_at is kept); new values from a re-derivation replace the old
-- ones and refresh probed_at. Job status is read, never changed.
create function public.record_media_probe(
  p_job_id uuid,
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

  -- FOR SHARE blocks a concurrent status change while the probe is recorded.
  select j.* into v_job from public.transcription_jobs j where j.id = p_job_id for share;
  if v_job.id is null then
    raise exception 'job_not_found' using errcode = 'P0001';
  end if;
  if v_job.status <> 'QUEUED' then
    raise exception 'job_not_processable' using errcode = 'P0001';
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
-- Privileges
-- ---------------------------------------------------------------------------
revoke execute on function public.get_media_source(uuid) from public, anon, authenticated;
revoke execute on function public.record_media_probe(uuid, integer, boolean) from public, anon, authenticated;
grant execute on function public.get_media_source(uuid) to service_role;
grant execute on function public.record_media_probe(uuid, integer, boolean) to service_role;

-- Raw writes to media_assets are no longer available to the service role.
-- Phase 3 writes happen inside postgres-owned SECURITY DEFINER RPCs, and the
-- auth.users → media_assets cascade runs with table-owner privileges, so
-- neither depends on these grants.
revoke insert, update, delete, truncate on table public.media_assets from service_role;
