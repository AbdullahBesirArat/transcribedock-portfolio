-- Phase 8 Step 13 — admit a pinned external-source model id in transcripts.
--
-- Why this exists. Path A (§11) persists a transcript the SOURCE provider
-- delivered, so the transcript must be attributed to that provider and its
-- pinned build — the audio model never saw the media. The pinned identity is
-- fixed by the plan (phase-8.md §14) as
--
--     datapipe/youtube-video-downloader@1.0.23
--
-- and it is the same string the provider ledger and private.job_source_runs
-- already carry. The Phase 5 CHECK was written when `whisper-1` was the only
-- possible value and rejects both `/` and `@`, so Path A's finalize failed as
-- `invalid_transcript` against a transcript that was entirely valid.
--
-- Design notes:
--   * The value is NOT transformed. Normalizing it here would leave the ledger,
--     the source-run row and the transcript disagreeing about which build
--     produced a transcript, and there would be no way to reconcile them later.
--   * The widening is exactly two characters. Everything the old pattern
--     accepted is still accepted, the 1..64 length bound is unchanged, and
--     whitespace, control characters and every other punctuation mark are still
--     rejected — this is not a relaxation to free text.
--   * A CHECK cannot be widened additively, so it is replaced. Explicitly
--     approved by the phase owner and recorded in docs/plans/phase-8.md; it is
--     not destructive, since the new predicate is strictly weaker, no row is
--     read, rewritten or deleted, and no historical migration is edited.
--   * Nothing else about transcripts changes: `provider` keeps its own stricter
--     pattern, and every other column, constraint, policy and privilege stands.

alter table public.transcripts
  drop constraint transcripts_provider_model_format;

alter table public.transcripts
  add constraint transcripts_provider_model_format
    check (provider_model ~ '^[A-Za-z0-9._:/@-]{1,64}$');

comment on column public.transcripts.provider_model is
  'The pinned model or build that produced this transcript: an audio model for a transcribed job, or the source provider''s <actor>@<build> for an accepted external transcript. Stored verbatim, never normalized.';
