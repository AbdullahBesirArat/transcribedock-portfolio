-- Phase 8 Step 13 — carry source identity on the claimed-source payload.
--
-- Why this exists. Step 13 is "the source_kind = 'url' branch in the worker
-- execution path", and the worker was never told which kind it acquired:
--
--   * the acquisition payload carried source_kind nowhere, and no RPC granted
--     to service_role returned it (create_url_ingest_intent does, but it is
--     revoked from service_role and granted to authenticated);
--   * source_video_id was equally unreachable, so the adapter had no canonical
--     id to resolve;
--   * and the payload could not even be parsed for a URL job: an acquired URL
--     job has no media_assets row yet, so private.media_source_json returned
--     nulls for media_asset_id, bucket_id, object_path, size_bytes and
--     storage_object_id, which the worker's schema requires to be present.
--
-- Inferring "no media asset ⇒ url" is not available either: reserve_url_media
-- is idempotent and media_assets rows persist, so on any retry a URL job
-- carries a fully verified asset and is shaped exactly like an upload.
--
-- Design notes:
--   * Additive, and deliberately the SMALLEST possible change. Rather than
--     replacing the 160-line acquirer, the two identity fields are added to
--     private.media_source_json, the 45-line helper that every payload already
--     embeds as `source`. acquire_next_transcription_job,
--     private.acquire_replay_json, claim_transcription_job and
--     get_claimed_media_source therefore all gain them with one replace, and
--     none of those functions is touched.
--   * Nothing is removed or renamed: every field the previous payload carried
--     is still present, with the same name and the same value. Upload payloads
--     differ only by the two new keys, whose values for an upload are the
--     constant 'upload' and null.
--   * No signature, privilege, RLS policy, constraint or state transition
--     changes. No historical migration is edited.
--   * Identity comes from the job row the caller already holds, which the
--     Phase 8 trigger makes immutable — never from a parameter.

create or replace function private.media_source_json(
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
    -- Phase 8 Step 13: immutable source identity, read from the job row. A URL
    -- job's media fields below are null until reserve_url_media has run, so
    -- this is the only thing that distinguishes the two kinds before then —
    -- and the only thing that still distinguishes them after a retry, when a
    -- URL job's media is already materialized and verified.
    'source_kind', p_job.source_kind,
    'source_video_id', p_job.source_video_id,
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

comment on function private.media_source_json(public.transcription_jobs, public.media_assets) is
  'The claimed-source payload: immutable source identity plus the verified media descriptor. Media fields are null for a url job whose media has not been reserved yet.';
