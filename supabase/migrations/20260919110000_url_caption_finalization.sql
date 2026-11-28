-- Phase 8 Step 12a — make public.finalize_transcription accept a §10-legal
-- external caption transcript, without relaxing anything for an upload.
--
-- Why this exists. YouTube caption cues routinely overlap and routinely run a
-- little past the probed media duration (docs/plans/phase-8.md §10, pinned on
-- three live runs). The Phase 5 function rejects both, so a valid URL-source
-- transcript could not be persisted at all. Step 12 writes the caption parser;
-- without this it would have nowhere to write to.
--
-- Design notes:
--   * Additive. No committed migration is edited. Exactly one function is
--     replaced in place, and its signature, ownership, privileges, claim and
--     ownership checks, transaction shape and persistence path are unchanged.
--   * The relaxation is keyed on public.transcription_jobs.source_kind read
--     from the row this function already locked FOR UPDATE. source_kind is
--     immutable by trigger (private.guard_transcription_job_write, Phase 8),
--     so it is authoritative. No new parameter is accepted: a caller cannot
--     name a source kind, request relaxed validation, or supply a tolerance.
--   * Upload transcripts keep the Phase 5 rules verbatim — no overlap, and
--     nothing past media_assets.duration_ms.
--   * Only the two rules §10 withdraws are conditional. Contiguous indexes
--     from zero, nondecreasing starts, the payload ceilings, the structural
--     key/type check and every transcript_segments CHECK (start_ms >= 0,
--     end_ms >= start_ms, the 12-hour ceiling, text bounds, speaker shape)
--     apply to both source kinds exactly as before.

-- ---------------------------------------------------------------------------
-- The caption overrun tolerance
-- ---------------------------------------------------------------------------
-- §10 requires a "small" overrun past the probed duration to be tolerated
-- rather than clamped, but does not name a number. This is not a new number:
-- it is the application's existing canonical timestamp tolerance,
-- TIMESTAMP_TOLERANCE_MS in workers/transcription-worker/src/transcription/
-- normalize.ts, which is 2 000 ms and inclusive (that module rejects only on
-- `> duration + tolerance`). Keeping the two identical means one bound governs
-- provider timing everywhere. It is a private function, not a parameter, so no
-- caller can widen it.
create function private.caption_overrun_tolerance_ms()
returns integer
language sql
immutable
set search_path = ''
as $$ select 2000 $$;

revoke execute on function private.caption_overrun_tolerance_ms()
  from public, anon, authenticated, service_role;

comment on function private.caption_overrun_tolerance_ms() is
  'Inclusive milliseconds a url-source caption may run past the probed media duration. Mirrors TIMESTAMP_TOLERANCE_MS in the worker. Never caller-supplied.';

-- ---------------------------------------------------------------------------
-- The transcript storage ceiling
-- ---------------------------------------------------------------------------
-- The Phase 5 ceiling was end_ms <= private.max_media_duration_ms(). That is
-- exactly right for an upload, and one millisecond too tight for a url job at
-- the 12-hour maximum: probing accepts a duration EQUAL to the maximum (both
-- probe RPCs reject only `> max`, and media_assets only requires
-- duration_ms > 0), so a §10-legal caption ending at 43 200 000 + 2 000 had no
-- row it could live in.
--
-- A CHECK cannot be loosened additively, so this one is replaced. That is not
-- a destructive change: the new bound is strictly wider, no row is read,
-- rewritten or lost, and nothing that decides what may be stored moved. The
-- explicit human approval .claude/rules/database.md requires for an
-- ALTER ... DROP is recorded in docs/plans/phase-8.md, "Human decisions".
--
-- The ceiling is structural CAPACITY ONLY. What a transcript may actually
-- contain is still decided per source kind by public.finalize_transcription,
-- which is the only INSERT path into public.transcript_segments: anon,
-- authenticated, service_role and authenticator hold no INSERT privilege, no
-- INSERT policy exists, and the Phase 6 update trigger already makes start_ms
-- and end_ms immutable, so no edit can walk a segment into the widened range.
create function private.max_transcript_end_ms()
returns integer
language sql
immutable
set search_path = ''
as $$ select private.max_media_duration_ms() + private.caption_overrun_tolerance_ms() $$;

revoke execute on function private.max_transcript_end_ms()
  from public, anon, authenticated, service_role;

comment on function private.max_transcript_end_ms() is
  'Widest end_ms any transcript segment may store: the 12-hour media ceiling plus the url caption overrun tolerance. Storage capacity only — finalize_transcription decides what is actually allowed, per source kind.';

alter table public.transcript_segments
  drop constraint transcript_segments_end_within_ceiling;

alter table public.transcript_segments
  add constraint transcript_segments_end_within_ceiling
    check (end_ms <= private.max_transcript_end_ms());

-- ---------------------------------------------------------------------------
-- public.finalize_transcription
-- ---------------------------------------------------------------------------
-- Identical to 20260918090100_transcripts.sql:152 except for the two derived
-- locals below and the cross-row validation that uses them.
create or replace function public.finalize_transcription(
  p_job_id uuid,
  p_claim_token uuid,
  p_provider text,
  p_provider_model text,
  p_language text,
  p_segments jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
  v_asset public.media_assets;
  v_execution_id uuid;
  v_transcript public.transcripts;
  v_count integer;
  v_invalid boolean;
  -- Derived from the locked job row, never from an argument.
  v_allow_overlap boolean;
  v_max_end_ms integer;
begin
  if p_job_id is null or p_provider is null or p_provider_model is null then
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

  -- Idempotent replay: this execution already committed.
  if v_job.status = 'COMPLETED' then
    select t.* into v_transcript
      from public.transcripts t
     where t.job_id = v_job.id;

    if v_transcript.id is null or v_transcript.execution_id <> v_execution_id then
      raise exception 'invalid_job_state' using errcode = 'P0001';
    end if;

    return jsonb_build_object(
      'job_id', v_job.id,
      'status', v_job.status,
      'transcript_id', v_transcript.id,
      'execution_id', v_transcript.execution_id,
      'segment_count', v_transcript.segment_count,
      'finalized', false
    );
  end if;

  if v_job.status <> 'FINALIZING' then
    raise exception 'invalid_job_state' using errcode = 'P0001';
  end if;

  if jsonb_typeof(p_segments) <> 'array' then
    raise exception 'invalid_transcript' using errcode = 'P0001';
  end if;

  v_count := jsonb_array_length(p_segments);
  if v_count > private.max_transcript_segments()
     or pg_column_size(p_segments) > private.max_transcript_payload_bytes() then
    raise exception 'invalid_transcript' using errcode = 'P0001';
  end if;

  select a.* into v_asset from public.media_assets a where a.job_id = v_job.id;
  if v_asset.id is null or v_asset.duration_ms is null then
    raise exception 'media_not_probed' using errcode = 'P0001';
  end if;

  -- The whole of the source-kind difference, decided here and used once below.
  -- An upload is governed by the Phase 5 rules unchanged; only a url job gets
  -- the §10 caption allowances.
  v_allow_overlap := v_job.source_kind = 'url';
  v_max_end_ms := v_asset.duration_ms
    + case when v_allow_overlap then private.caption_overrun_tolerance_ms() else 0 end;

  -- Structural validation: exactly the five expected keys, correct JSON types.
  -- jsonb_to_recordset would silently ignore unknown keys, so this runs first.
  select exists (
    select 1
    from jsonb_array_elements(p_segments) as e(value)
    where jsonb_typeof(e.value) <> 'object'
       or (select count(*) from jsonb_object_keys(e.value)) <> 5
       or not (e.value ?& array['segment_index', 'start_ms', 'end_ms', 'text', 'speaker'])
       or jsonb_typeof(e.value -> 'segment_index') <> 'number'
       or jsonb_typeof(e.value -> 'start_ms') <> 'number'
       or jsonb_typeof(e.value -> 'end_ms') <> 'number'
       or jsonb_typeof(e.value -> 'text') <> 'string'
       or jsonb_typeof(e.value -> 'speaker') not in ('string', 'null')
  ) into v_invalid;

  if v_invalid then
    raise exception 'invalid_transcript' using errcode = 'P0001';
  end if;

  begin
    insert into public.transcripts (
      job_id, user_id, execution_id, provider, provider_model, language, segment_count
    )
    values (
      v_job.id, v_job.user_id, v_execution_id, p_provider, p_provider_model, p_language, v_count
    )
    returning * into v_transcript;

    insert into public.transcript_segments (
      transcript_id, user_id, segment_index, start_ms, end_ms, text, speaker
    )
    select v_transcript.id, v_job.user_id, s.segment_index, s.start_ms, s.end_ms, s.text, s.speaker
      from jsonb_to_recordset(p_segments)
        as s(segment_index integer, start_ms integer, end_ms integer, text text, speaker text);
  exception
    when check_violation
      or unique_violation
      or not_null_violation
      or numeric_value_out_of_range
      or invalid_text_representation
      or datatype_mismatch then
      -- Row-level rules (bounds, trimmed text, speaker shape, duplicate index)
      -- are table constraints; surface them as one stable business error.
      raise exception 'invalid_transcript' using errcode = 'P0001';
  end;

  -- Cross-row invariants that no CHECK constraint can express: contiguous
  -- indexes from zero, non-decreasing starts, and the timing ceiling for this
  -- job's source kind. Overlap is a violation for an upload and legitimate
  -- input for a url job (§10): YouTube's rolling captions overlap by design,
  -- and the cues are stored exactly as given — nothing is clamped or dropped.
  select bool_or(bad) into v_invalid
    from (
      select
        segment_index <> ordinality - 1
        or end_ms > v_max_end_ms
        or (lag(start_ms) over w is not null and start_ms < lag(start_ms) over w)
        or (
          not v_allow_overlap
          and lag(end_ms) over w is not null
          and start_ms < lag(end_ms) over w
        ) as bad
      from (
        select s.*, row_number() over (order by s.segment_index) as ordinality
          from public.transcript_segments s
         where s.transcript_id = v_transcript.id
      ) ordered
      window w as (order by segment_index)
    ) checks;

  if coalesce(v_invalid, false) then
    raise exception 'invalid_transcript' using errcode = 'P0001';
  end if;

  v_job := private.transition_job(
    v_job.id, 'COMPLETED', 'worker', 'transcription_completed'
  );

  return jsonb_build_object(
    'job_id', v_job.id,
    'status', v_job.status,
    'transcript_id', v_transcript.id,
    'execution_id', v_transcript.execution_id,
    'segment_count', v_transcript.segment_count,
    'finalized', true
  );
end;
$$;
