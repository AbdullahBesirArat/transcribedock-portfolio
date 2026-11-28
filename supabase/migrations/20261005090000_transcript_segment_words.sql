-- Phase 2B — canonical word timings for subtitle cue normalization.
--
-- Why. SRT and VTT currently emit one cue per persisted provider segment, 1:1.
-- Provider segments are not subtitle cues: the Phase 2A benchmark measured
-- whisper-1's own segments at 59.6% usable as captions, against 84.4% for the
-- same audio re-segmented from its own word stream. Fixing that at export time
-- requires word timings to exist, and today they are neither requested from the
-- provider nor stored. This migration gives them a home.
--
-- What this is NOT. It does not change the semantic transcript. Segments remain
-- the authoritative, user-editable structure and the thing the editor, the
-- playback index, TXT and JSON all read. Words are machine output used to derive
-- a *presentation* structure on demand. Nothing re-segments anything.
--
-- Additive and non-destructive by construction:
--   * `words` is nullable and null for every existing row. Absent words is a
--     normal state, not a defect, and it is what keeps historical transcripts
--     exporting exactly as they do today.
--   * No backfill. Reconstructing word timings for old transcripts would mean
--     inventing timing, which this pipeline refuses to do anywhere.
--   * No existing column, constraint, policy or grant is altered or dropped.
--
-- Replaces by `create or replace` (both committed and therefore immutable):
--   private.guard_transcript_segment_update  -- adds `words` to the immutable set
--   public.finalize_transcription            -- accepts an optional 6th key

-- ---------------------------------------------------------------------------
-- Bounds. Technical ceilings, not product quotas.
-- ---------------------------------------------------------------------------

-- A 10,000-character segment cannot plausibly hold more words than this; the
-- limit exists so one malformed array cannot become an unbounded row.
create function private.max_segment_words()
returns integer
language sql
immutable
set search_path = ''
as $$ select 2000 $$;

revoke execute on function private.max_segment_words()
  from public, anon, authenticated, service_role;

-- Longest single token stored. Real words are far shorter; URLs and long
-- compounds are the reason it is not 64.
create function private.max_word_text_chars()
returns integer
language sql
immutable
set search_path = ''
as $$ select 200 $$;

revoke execute on function private.max_word_text_chars()
  from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- private.canonical_words_valid
-- ---------------------------------------------------------------------------
-- The whole word contract in one immutable predicate, so the table constraint
-- and the finalize path cannot drift apart. Immutable because it depends on
-- nothing but its argument, which is what makes it legal in a CHECK.
--
-- Storage encoding uses short keys deliberately: this is written once per word
-- on every segment row, so `t`/`s`/`e` rather than `text`/`start_ms`/`end_ms`
-- is roughly a 40% smaller payload across a multi-hour transcript. `sp` is the
-- optional speaker label, accepted and round-tripped so a future diarizing
-- provider needs no migration. Confidence is deliberately absent: nothing in
-- the product consumes it.
create function private.canonical_words_valid(p_words jsonb)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select
    case
      when p_words is null then true
      when jsonb_typeof(p_words) <> 'array' then false
      when jsonb_array_length(p_words) = 0 then false
      when jsonb_array_length(p_words) > private.max_segment_words() then false
      else not exists (
        -- Per-element shape and value rules.
        select 1
        from jsonb_array_elements(p_words) with ordinality as e(value, position)
        where jsonb_typeof(e.value) <> 'object'
           or not (e.value ?& array['t', 's', 'e'])
           or (select count(*) from jsonb_object_keys(e.value)) > 4
           or exists (
                select 1 from jsonb_object_keys(e.value) as k(name)
                 where k.name not in ('t', 's', 'e', 'sp')
              )
           or jsonb_typeof(e.value -> 't') <> 'string'
           or jsonb_typeof(e.value -> 's') <> 'number'
           or jsonb_typeof(e.value -> 'e') <> 'number'
           or jsonb_typeof(e.value -> 'sp') not in ('string', 'null')
           -- Text: non-empty, trimmed, bounded.
           or btrim(e.value ->> 't') = ''
           or e.value ->> 't' <> btrim(e.value ->> 't')
           or char_length(e.value ->> 't') > private.max_word_text_chars()
           -- Timing: non-negative integers, end at or after start.
           or (e.value -> 's')::numeric <> trunc((e.value -> 's')::numeric)
           or (e.value -> 'e')::numeric <> trunc((e.value -> 'e')::numeric)
           or (e.value -> 's')::numeric < 0
           or (e.value -> 'e')::numeric < (e.value -> 's')::numeric
           -- Same storage ceiling the segment rows use, so a word can never be
           -- rejected by a narrower rule than the segment that contains it.
           or (e.value -> 'e')::numeric > private.max_transcript_end_ms()
           -- Speaker label shape matches transcript_segments.speaker.
           or (e.value ? 'sp'
               and jsonb_typeof(e.value -> 'sp') = 'string'
               and e.value ->> 'sp' !~ '^[A-Za-z0-9 _-]{1,64}$')
      )
      -- Ordering: non-decreasing starts. Overlap is NOT rejected here; word
      -- timestamps legitimately overlap slightly on some providers, and the
      -- cue builder clamps the emitted cue boundary rather than moving a word.
      and not exists (
        select 1
        from (
          select (value -> 's')::bigint as start_ms,
                 lag((value -> 's')::bigint) over (order by position) as previous_start
          from jsonb_array_elements(p_words) with ordinality as w(value, position)
        ) ordered
        where previous_start is not null and start_ms < previous_start
      )
    end
$$;

revoke execute on function private.canonical_words_valid(jsonb)
  from public, anon, authenticated, service_role;

comment on function private.canonical_words_valid(jsonb) is
  'The canonical word contract as one immutable predicate: array of {t,s,e,sp?} with trimmed non-empty text, non-negative integer ms, end >= start, non-decreasing starts. Null is valid and means this segment has no word timings.';

-- ---------------------------------------------------------------------------
-- public.transcript_segments.words
-- ---------------------------------------------------------------------------
alter table public.transcript_segments
  add column words jsonb;

alter table public.transcript_segments
  add constraint transcript_segments_words_canonical
  check (private.canonical_words_valid(words));

comment on column public.transcript_segments.words is
  'Canonical word timings for this segment on the global media timeline, as [{t,s,e,sp?}]. Null when the provider returned none, when the response failed validation, or for any transcript finalized before Phase 2B. Machine output: written only by finalize_transcription, immutable afterwards, and never used as the semantic transcript.';

-- ---------------------------------------------------------------------------
-- private.guard_transcript_segment_update — `words` joins the immutable set
-- ---------------------------------------------------------------------------
-- Identical to 20260918100000_transcript_editing.sql:13 except that `words` is
-- added to the first tuple. Editing a segment changes its text, never its
-- machine timings: a user edit must not be able to rewrite or silently drop the
-- word stream, and an export decides between words and legacy segments by
-- comparing them, so a mutable `words` would make that decision unsound.
create or replace function private.guard_transcript_segment_update()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if (new.id, new.transcript_id, new.user_id, new.segment_index, new.start_ms,
      new.end_ms, new.speaker, new.created_at, new.words) is distinct from
     (old.id, old.transcript_id, old.user_id, old.segment_index, old.start_ms,
      old.end_ms, old.speaker, old.created_at, old.words) then
    raise exception 'immutable_segment_fields' using errcode = '42501';
  end if;
  if new.text is distinct from old.text then
    if new.version <> old.version + 1 or not new.is_edited
      or new.original_text is distinct from coalesce(old.original_text, old.text)
      or new.updated_at < old.updated_at then
      raise exception 'invalid_edit_metadata' using errcode = '42501';
    end if;
  elsif (new.version, new.is_edited, new.original_text, new.updated_at) is distinct from
        (old.version, old.is_edited, old.original_text, old.updated_at) then
    raise exception 'invalid_edit_metadata' using errcode = '42501';
  end if;
  return new;
end;
$$;

revoke execute on function private.guard_transcript_segment_update()
  from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- private.segment_export_json
-- ---------------------------------------------------------------------------
-- The export projection. Deliberately separate from private.segment_json: the
-- editor reads rich rows too, and it has no use for word timings. Shipping them
-- to the browser on every editor page would add roughly a kilobyte per segment
-- of data nothing renders.
create function private.segment_export_json(s public.transcript_segments)
returns jsonb
language sql
stable
set search_path = ''
as $$
  select private.segment_json(s) || jsonb_build_object('words', s.words)
$$;

revoke execute on function private.segment_export_json(public.transcript_segments)
  from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- public.read_transcript_export_page
-- ---------------------------------------------------------------------------
-- A separate, narrower entry point rather than a fifth parameter on
-- read_transcript_page: adding an overload of the same name risks PostgREST
-- resolving the wrong signature, and the editor's read path must not change at
-- all in this phase.
--
-- Same single-statement MVCC snapshot, same auth.uid() scoping, same revision
-- and segment_count contract as read_transcript_page, so the export's
-- concurrent-edit rejection keeps working unchanged. Rich rows only: the
-- timing-only mode exists for the playback index, which never exports.
create function public.read_transcript_export_page(
  p_job_id uuid,
  p_from integer default 0,
  p_limit integer default 100
)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object('revision', t.revision::text, 'transcript_id', t.id,
    'segment_count', t.segment_count, 'language', t.language, 'created_at', t.created_at,
    'job_id', t.job_id, 'duration_ms', a.duration_ms, 'has_video', a.has_video_stream,
    'segments', coalesce((select jsonb_agg(q.item order by q.segment_index) from (
      select s.segment_index, private.segment_export_json(s) as item
      from public.transcript_segments s
      where s.transcript_id = t.id and s.user_id = auth.uid()
        and s.segment_index >= p_from
      order by s.segment_index
      limit least(p_limit, 100)
    ) q), '[]'::jsonb))
  from public.transcripts t
  join public.media_assets a on a.job_id = t.job_id and a.user_id = t.user_id
  where t.job_id = p_job_id and t.user_id = auth.uid()
    and p_from >= 0 and p_limit between 1 and 100
$$;

revoke all on function public.read_transcript_export_page(uuid, integer, integer)
  from public, anon, authenticated, service_role;
grant execute on function public.read_transcript_export_page(uuid, integer, integer)
  to authenticated;

comment on function public.read_transcript_export_page(uuid, integer, integer) is
  'Owner-scoped rich transcript page including canonical word timings, for subtitle export only. The editor uses read_transcript_page, which omits words.';

-- ---------------------------------------------------------------------------
-- public.finalize_transcription — optional per-segment `words`
-- ---------------------------------------------------------------------------
-- Identical to 20260919110000_url_caption_finalization.sql:98 except for the
-- key-count rule and the word validation and insert below.
--
-- The existing validation is not weakened. Previously each segment had to carry
-- exactly the five expected keys; now it carries those five plus an optional
-- `words`, and every other key is still rejected. A caller that sends no
-- `words` behaves exactly as before, which is what keeps the Phase 5 and
-- Phase 8 callers and their tests valid without change.
--
-- Words are validated with the same predicate the table constraint uses, so a
-- malformed array is a stable `invalid_transcript` rather than a constraint
-- error leaking out of the insert.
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

  v_allow_overlap := v_job.source_kind = 'url';
  v_max_end_ms := v_asset.duration_ms
    + case when v_allow_overlap then private.caption_overrun_tolerance_ms() else 0 end;

  -- Structural validation: the five required keys plus an optional `words`, and
  -- nothing else. jsonb_to_recordset would silently ignore unknown keys, so
  -- this runs first.
  select exists (
    select 1
    from jsonb_array_elements(p_segments) as e(value)
    where jsonb_typeof(e.value) <> 'object'
       or (select count(*) from jsonb_object_keys(e.value)) > 6
       or not (e.value ?& array['segment_index', 'start_ms', 'end_ms', 'text', 'speaker'])
       or exists (
            select 1 from jsonb_object_keys(e.value) as k(name)
             where k.name not in
               ('segment_index', 'start_ms', 'end_ms', 'text', 'speaker', 'words')
          )
       or jsonb_typeof(e.value -> 'segment_index') <> 'number'
       or jsonb_typeof(e.value -> 'start_ms') <> 'number'
       or jsonb_typeof(e.value -> 'end_ms') <> 'number'
       or jsonb_typeof(e.value -> 'text') <> 'string'
       or jsonb_typeof(e.value -> 'speaker') not in ('string', 'null')
       or jsonb_typeof(e.value -> 'words') not in ('array', 'null')
       or not private.canonical_words_valid(
            case when jsonb_typeof(e.value -> 'words') = 'array'
                 then e.value -> 'words' else null end)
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
      transcript_id, user_id, segment_index, start_ms, end_ms, text, speaker, words
    )
    select v_transcript.id, v_job.user_id, s.segment_index, s.start_ms, s.end_ms,
           s.text, s.speaker,
           case when jsonb_typeof(s.words) = 'array' then s.words else null end
      from jsonb_to_recordset(p_segments)
        as s(segment_index integer, start_ms integer, end_ms integer, text text,
             speaker text, words jsonb);
  exception
    when check_violation
      or unique_violation
      or not_null_violation
      or numeric_value_out_of_range
      or invalid_text_representation
      or datatype_mismatch then
      raise exception 'invalid_transcript' using errcode = 'P0001';
  end;

  -- Cross-row invariants that no CHECK constraint can express: contiguous
  -- indexes from zero, non-decreasing starts, and the timing ceiling for this
  -- job's source kind. Overlap is a violation for an upload and legitimate
  -- input for a url job (§10).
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
