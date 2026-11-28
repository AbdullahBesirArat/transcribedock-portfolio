-- Phase 3 — upload intent, finalize, and cancel RPCs.
--
-- Design notes:
--   * These RPCs are the authoritative metadata validation layer. They are
--     reachable directly through the Data API by any authenticated user, so
--     they never trust the caller for identity, limits, bucket, or object key.
--   * SECURITY DEFINER + empty search_path + schema-qualified relations;
--     EXECUTE granted to `authenticated` only.
--   * Metadata validation (extension / declared MIME / size) does NOT validate
--     media content: arbitrary bytes renamed to .mp4 pass Phase 3. Phase 4
--     ffprobe is the content validation layer.
--   * Errors are raised with SQLSTATE P0001 and a stable snake_case message
--     code that the web app maps to user-facing text.
--   * Storage records are only READ here (storage.objects). Object mutation
--     happens exclusively through the Storage API.

-- ---------------------------------------------------------------------------
-- Technical limits (not product quotas)
-- ---------------------------------------------------------------------------
-- 500 MiB technical ceiling; must match the user-media bucket limit in
-- supabase/config.toml. Server-side MAX_UPLOAD_BYTES may be lower, never higher.
create function private.max_upload_bytes()
returns bigint
language sql
immutable
set search_path = ''
as $$ select 524288000::bigint $$;

-- Matches the Supabase TUS upload URL lifetime.
create function private.upload_window()
returns interval
language sql
immutable
set search_path = ''
as $$ select interval '24 hours' $$;

-- Abuse/resource guard on concurrently open upload reservations per user.
create function private.max_active_uploads()
returns integer
language sql
immutable
set search_path = ''
as $$ select 3 $$;

revoke execute on function private.max_upload_bytes() from public, anon, authenticated, service_role;
revoke execute on function private.upload_window() from public, anon, authenticated, service_role;
revoke execute on function private.max_active_uploads() from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Supported media types
-- ---------------------------------------------------------------------------
-- Mirrors apps/web/src/lib/media-upload/media-types.ts. Canonical content
-- types must also match [storage.buckets.user-media].allowed_mime_types.
create table private.media_types (
  extension text primary key check (extension ~ '^[a-z0-9]{1,10}$'),
  content_type text not null unique,
  media_kind text not null check (media_kind in ('audio', 'video'))
);

create table private.media_mime_aliases (
  extension text not null references private.media_types (extension),
  mime_type text not null,
  primary key (extension, mime_type)
);

insert into private.media_types (extension, content_type, media_kind) values
  ('mp3', 'audio/mpeg', 'audio'),
  ('wav', 'audio/wav', 'audio'),
  ('m4a', 'audio/mp4', 'audio'),
  ('aac', 'audio/aac', 'audio'),
  ('ogg', 'audio/ogg', 'audio'),
  ('mp4', 'video/mp4', 'video'),
  ('mov', 'video/quicktime', 'video'),
  ('webm', 'video/webm', 'video'),
  ('mkv', 'video/x-matroska', 'video');

insert into private.media_mime_aliases (extension, mime_type) values
  ('mp3', 'audio/mpeg'),
  ('mp3', 'audio/mp3'),
  ('mp3', 'audio/mpeg3'),
  ('mp3', 'audio/x-mpeg-3'),
  ('mp3', 'audio/x-mp3'),
  ('wav', 'audio/wav'),
  ('wav', 'audio/x-wav'),
  ('wav', 'audio/wave'),
  ('wav', 'audio/vnd.wave'),
  ('m4a', 'audio/mp4'),
  ('m4a', 'audio/x-m4a'),
  ('m4a', 'audio/m4a'),
  ('aac', 'audio/aac'),
  ('aac', 'audio/x-aac'),
  ('aac', 'audio/aacp'),
  ('aac', 'audio/vnd.dlna.adts'),
  ('ogg', 'audio/ogg'),
  ('ogg', 'application/ogg'),
  ('mp4', 'video/mp4'),
  ('mov', 'video/quicktime'),
  ('webm', 'video/webm'),
  ('webm', 'audio/webm'),
  ('mkv', 'video/x-matroska'),
  ('mkv', 'video/matroska');

revoke all on table private.media_types, private.media_mime_aliases from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Metadata validation
-- ---------------------------------------------------------------------------
-- Lower-cased MIME essence without parameters; NULL when the browser gave none.
create function private.normalize_declared_mime_type(p_mime text)
returns text
language sql
immutable
set search_path = ''
as $$
  select nullif(lower(btrim(split_part(coalesce(p_mime, ''), ';', 1))), '')
$$;

create function private.resolve_upload_media_type(
  p_original_filename text,
  p_declared_mime_type text,
  p_declared_size_bytes bigint,
  out extension text,
  out content_type text
)
language plpgsql
stable
set search_path = ''
as $$
begin
  if p_original_filename is null
     or char_length(p_original_filename) not between 1 and 255
     -- Path separators, C0/C1 controls, bidi overrides/isolates, zero-width.
     or p_original_filename ~ '[/\\\x01-\x1f\x7f-\x9f\u061c\u200b-\u200f\u202a-\u202e\u2060-\u2069\ufeff]'
     or p_original_filename <> btrim(p_original_filename) then
    raise exception 'invalid_filename' using errcode = 'P0001';
  end if;

  select mt.extension, mt.content_type
    into extension, content_type
    from private.media_types mt
   where p_original_filename ~ '^.+\.[A-Za-z0-9]{1,10}$'
     and mt.extension = lower(substring(p_original_filename from '\.([A-Za-z0-9]{1,10})$'));

  if extension is null then
    raise exception 'unsupported_file_type' using errcode = 'P0001';
  end if;

  -- Browsers commonly report no type (or octet-stream) for mkv/aac. The
  -- extension then decides the canonical type; content is probed in Phase 4.
  if p_declared_mime_type is not null
     and p_declared_mime_type <> 'application/octet-stream'
     and not exists (
       select 1
       from private.media_mime_aliases a
       where a.extension = resolve_upload_media_type.extension
         and a.mime_type = p_declared_mime_type
     ) then
    raise exception 'mime_type_mismatch' using errcode = 'P0001';
  end if;

  if p_declared_size_bytes is null or p_declared_size_bytes <= 0 then
    raise exception 'invalid_file_size' using errcode = 'P0001';
  end if;

  if p_declared_size_bytes > private.max_upload_bytes() then
    raise exception 'file_too_large' using errcode = 'P0001';
  end if;
end;
$$;

revoke execute on function private.normalize_declared_mime_type(text) from public, anon, authenticated, service_role;
revoke execute on function private.resolve_upload_media_type(text, text, bigint) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Canonical result
-- ---------------------------------------------------------------------------
create function private.upload_job_result(p_job public.transcription_jobs, p_asset public.media_assets)
returns jsonb
language sql
stable
set search_path = ''
as $$
  select jsonb_build_object(
    'job_id', p_job.id,
    'media_asset_id', p_asset.id,
    'status', p_job.status,
    'failure_code', p_job.failure_code,
    'bucket_id', p_asset.bucket_id,
    'object_path', p_asset.object_path,
    'content_type', p_asset.content_type,
    'declared_size_bytes', p_asset.declared_size_bytes,
    'upload_expires_at', p_job.upload_expires_at,
    'queued_at', p_job.queued_at
  )
$$;

revoke execute on function private.upload_job_result(public.transcription_jobs, public.media_assets) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- public.create_upload_intent
-- ---------------------------------------------------------------------------
create function public.create_upload_intent(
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
-- public.finalize_upload
-- ---------------------------------------------------------------------------
create function public.finalize_upload(p_job_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_job public.transcription_jobs;
  v_asset public.media_assets;
  v_object record;
  v_size_text text;
  v_mimetype text;
  v_failure_code text;
begin
  if v_user_id is null then
    raise exception 'not_authenticated' using errcode = 'P0001';
  end if;

  -- Row locks serialize concurrent finalize/cancel calls on the same job.
  select j.* into v_job
    from public.transcription_jobs j
   where j.id = p_job_id
     and j.user_id = v_user_id
     for update;

  if v_job.id is null then
    raise exception 'job_not_found' using errcode = 'P0001';
  end if;

  select a.* into v_asset
    from public.media_assets a
   where a.job_id = v_job.id
     for update;

  if v_asset.id is null then
    raise exception 'job_not_found' using errcode = 'P0001';
  end if;

  if v_asset.upload_completed_at is not null then
    return private.upload_job_result(v_job, v_asset);
  end if;

  if v_job.status <> 'UPLOADING' then
    raise exception 'invalid_job_state' using errcode = 'P0001';
  end if;

  select o.id, o.owner_id, o.metadata
    into v_object
    from storage.objects o
   where o.bucket_id = v_asset.bucket_id
     and o.name = v_asset.object_path;

  if v_object.id is null then
    if v_job.upload_expires_at <= now() then
      v_job := private.transition_job(v_job.id, 'FAILED', 'system', 'upload_expired', 'UPLOAD_EXPIRED');
      return private.upload_job_result(v_job, v_asset);
    end if;
    raise exception 'upload_incomplete' using errcode = 'P0001';
  end if;

  -- Verified against storage-api v1.72.1: metadata.size is a JSON number of
  -- bytes and metadata.mimetype is the content type sent at upload creation.
  v_size_text := v_object.metadata ->> 'size';
  v_mimetype := v_object.metadata ->> 'mimetype';

  if v_size_text is null or v_size_text !~ '^[0-9]{1,19}$' or v_mimetype is null then
    raise exception 'upload_incomplete' using errcode = 'P0001';
  end if;

  if v_object.owner_id is distinct from v_user_id::text then
    v_failure_code := 'UPLOAD_OWNER_MISMATCH';
  elsif v_size_text::bigint <> v_asset.declared_size_bytes then
    v_failure_code := 'UPLOAD_SIZE_MISMATCH';
  elsif v_mimetype <> v_asset.content_type then
    v_failure_code := 'UPLOAD_CONTENT_TYPE_MISMATCH';
  end if;

  if v_failure_code is not null then
    v_job := private.transition_job(
      v_job.id, 'FAILED', 'system', 'upload_verification_failed', v_failure_code
    );
    return private.upload_job_result(v_job, v_asset);
  end if;

  update public.media_assets
     set size_bytes = v_size_text::bigint,
         storage_object_id = v_object.id,
         upload_completed_at = now()
   where id = v_asset.id
  returning * into v_asset;

  v_job := private.transition_job(v_job.id, 'QUEUED', 'user', 'upload_finalized');

  return private.upload_job_result(v_job, v_asset);
end;
$$;

-- ---------------------------------------------------------------------------
-- public.cancel_upload
-- ---------------------------------------------------------------------------
create function public.cancel_upload(p_job_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_job public.transcription_jobs;
  v_asset public.media_assets;
begin
  if v_user_id is null then
    raise exception 'not_authenticated' using errcode = 'P0001';
  end if;

  select j.* into v_job
    from public.transcription_jobs j
   where j.id = p_job_id
     and j.user_id = v_user_id
     for update;

  if v_job.id is null then
    raise exception 'job_not_found' using errcode = 'P0001';
  end if;

  select a.* into v_asset from public.media_assets a where a.job_id = v_job.id;

  if v_job.status = 'FAILED' and v_job.failure_code = 'UPLOAD_CANCELLED' then
    return private.upload_job_result(v_job, v_asset);
  end if;

  if v_job.status <> 'UPLOADING' then
    raise exception 'invalid_job_state' using errcode = 'P0001';
  end if;

  -- Any already-stored object is left in place: object deletion goes through
  -- the Storage API and is owned by the Phase 7 cleanup work.
  v_job := private.transition_job(v_job.id, 'FAILED', 'user', 'upload_cancelled', 'UPLOAD_CANCELLED');

  return private.upload_job_result(v_job, v_asset);
end;
$$;

-- ---------------------------------------------------------------------------
-- Privileges
-- ---------------------------------------------------------------------------
revoke execute on function public.create_upload_intent(uuid, text, text, bigint) from public, anon, service_role;
revoke execute on function public.finalize_upload(uuid) from public, anon, service_role;
revoke execute on function public.cancel_upload(uuid) from public, anon, service_role;

grant execute on function public.create_upload_intent(uuid, text, text, bigint) to authenticated;
grant execute on function public.finalize_upload(uuid) to authenticated;
grant execute on function public.cancel_upload(uuid) to authenticated;
