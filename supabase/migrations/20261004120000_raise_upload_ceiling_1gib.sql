-- Phase 2A: raise the technical upload ceiling from 500 MiB to 1 GiB.
--
-- Why now. The old value dated from the era when the hosted project was on the
-- Supabase Free plan, whose 50 MB project-wide cap cannot be raised. The project
-- has since moved to Pro, which permits a configured limit of up to 500 GB, so
-- the ceiling is now a product decision rather than a platform one.
--
-- What this is NOT. This is a technical absolute, not a commercial entitlement.
-- It is the largest object the system is built to survive. A deployment's
-- MAX_UPLOAD_BYTES may be lower than this and never higher, and the per-plan
-- limits (Free 200 MB / Starter 500 MB / Pro 1 GB) belong to the entitlement
-- system, which does not exist yet. Nothing here grants anybody anything.
--
-- Replaces the function from 20260917120100_media_upload_rpcs.sql, which is
-- committed and therefore immutable. `create or replace` keeps every existing
-- grant and revoke on the function intact.
--
-- Must stay in step with:
--   supabase/config.toml                             user-media file_size_limit
--   apps/web/src/lib/media-upload/limits.ts          TECHNICAL_MAX_UPLOAD_BYTES
--   workers/transcription-worker/src/media/limits.ts maxSourceBytes
--   the hosted project's Storage global limit and bucket limit
--
-- Backward compatible: raising a ceiling invalidates no stored object, no
-- media_assets row and no job. Rollback is a further migration lowering the
-- value; objects already stored above a lowered ceiling stay readable, and only
-- new upload intents are refused.

create or replace function private.max_upload_bytes()
returns bigint
language sql
immutable
set search_path = ''
as $$ select 1073741824::bigint $$;

comment on function private.max_upload_bytes() is
  '1 GiB technical absolute upload ceiling. Not a product quota. Must match the '
  'user-media bucket file_size_limit and be >= every deployment MAX_UPLOAD_BYTES.';

-- The guard added in the original migration is re-asserted rather than assumed:
-- this function must never be callable by a client role.
revoke execute on function private.max_upload_bytes()
  from public, anon, authenticated, service_role;
