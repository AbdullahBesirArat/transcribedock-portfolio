-- Phase 3 — RLS policies for the private `user-media` bucket.
--
-- Design notes:
--   * The bucket itself is declared in supabase/config.toml
--     ([storage.buckets.user-media]); this migration never writes
--     storage.buckets or storage.objects rows.
--   * INSERT: only the exact reserved object key of the caller's own live
--     (UPLOADING, unexpired, unverified) reservation. The reservation lookup
--     runs as the caller, so media_assets / transcription_jobs owner RLS also
--     applies.
--   * SELECT: own namespace (<user_id>/...) only.
--   * No UPDATE policy (no overwrite / upsert / move) and no DELETE policy.
--   * No anon policy.

create policy "user_media_insert_reserved_object"
on storage.objects
for insert
to authenticated
with check (
  objects.bucket_id = 'user-media'
  and (storage.foldername(objects.name))[1] = (select auth.uid())::text
  and exists (
    select 1
    from public.media_assets ma
    join public.transcription_jobs tj
      on tj.id = ma.job_id
     and tj.user_id = ma.user_id
    where ma.bucket_id = objects.bucket_id
      and ma.object_path = objects.name
      and ma.user_id = (select auth.uid())
      and ma.upload_completed_at is null
      and tj.status = 'UPLOADING'
      and tj.upload_expires_at > now()
  )
);

create policy "user_media_select_own"
on storage.objects
for select
to authenticated
using (
  objects.bucket_id = 'user-media'
  and (storage.foldername(objects.name))[1] = (select auth.uid())::text
);
