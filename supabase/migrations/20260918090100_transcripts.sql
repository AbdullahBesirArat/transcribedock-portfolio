-- Phase 5 — transcripts and transcript segments.
--
-- Design notes:
--   * Segments are the authoritative transcript representation. The plain-text
--     view is DERIVED at read time (MASTER_SPEC §12): no full_text column, so
--     Phase 6 editing cannot desynchronise a denormalised copy.
--   * A transcripts row exists IF AND ONLY IF the job is COMPLETED: finalize is
--     a single transaction that inserts the transcript, inserts all segments and
--     performs FINALIZING -> COMPLETED. That invariant is what makes an
--     ambiguous finalize safe to reconcile — transcript existence is the commit
--     witness, so a lost HTTP response can never produce a duplicate or a false
--     failure.
--   * execution_id is the non-secret claim identity (private.transcription_job_claims).
--     The raw claim token is never stored here, or anywhere a client can read.
--   * Application roles get owner-scoped SELECT only. service_role holds no DML:
--     the postgres-owned finalize_transcription is the sole write path.
--   * Phase 5 output is immutable machine transcription. Editing columns
--     (is_edited, updated_at) arrive additively with the Phase 6 editing UI.

-- ---------------------------------------------------------------------------
-- public.transcripts
-- ---------------------------------------------------------------------------
create table public.transcripts (
  id uuid primary key default gen_random_uuid(),
  job_id uuid not null,
  user_id uuid not null,
  execution_id uuid not null,
  provider text not null,
  provider_model text not null,
  language text,
  segment_count integer not null,
  created_at timestamptz not null default now(),
  constraint transcripts_job_fkey
    foreign key (job_id, user_id)
    references public.transcription_jobs (id, user_id)
    on delete cascade,
  -- Exactly one transcript per job; the idempotency backstop for finalize.
  constraint transcripts_job_key unique (job_id),
  constraint transcripts_execution_key unique (execution_id),
  -- Composite FK target so segments cannot point at another user's transcript.
  constraint transcripts_id_user_key unique (id, user_id),
  constraint transcripts_provider_format check (provider ~ '^[a-z][a-z0-9_]{0,31}$'),
  constraint transcripts_provider_model_format check (provider_model ~ '^[A-Za-z0-9._:-]{1,64}$'),
  -- Normalized ISO 639-1/639-3, never a provider-specific language string.
  constraint transcripts_language_format check (language is null or language ~ '^[a-z]{2,3}$'),
  constraint transcripts_segment_count_nonnegative check (segment_count >= 0)
);

comment on table public.transcripts is
  'One completed machine transcription per job. Exists only for COMPLETED jobs. Plain text is derived from transcript_segments, never stored.';
comment on column public.transcripts.execution_id is
  'Non-secret identifier of the worker execution that produced this transcript. Never the claim token.';
comment on column public.transcripts.segment_count is
  'Number of transcript_segments rows written in the same transaction.';

create index transcripts_user_created_idx on public.transcripts (user_id, created_at desc);

-- ---------------------------------------------------------------------------
-- public.transcript_segments
-- ---------------------------------------------------------------------------
create table public.transcript_segments (
  id uuid primary key default gen_random_uuid(),
  transcript_id uuid not null,
  user_id uuid not null,
  segment_index integer not null,
  start_ms integer not null,
  end_ms integer not null,
  text text not null,
  speaker text,
  created_at timestamptz not null default now(),
  constraint transcript_segments_transcript_fkey
    foreign key (transcript_id, user_id)
    references public.transcripts (id, user_id)
    on delete cascade,
  constraint transcript_segments_order_key unique (transcript_id, segment_index),
  constraint transcript_segments_index_nonnegative check (segment_index >= 0),
  constraint transcript_segments_start_nonnegative check (start_ms >= 0),
  constraint transcript_segments_end_after_start check (end_ms >= start_ms),
  constraint transcript_segments_end_within_ceiling
    check (end_ms <= private.max_media_duration_ms()),
  constraint transcript_segments_text_bounded
    check (char_length(text) between 1 and 10000),
  constraint transcript_segments_text_trimmed check (text = btrim(text)),
  -- Speaker stays nullable and is never fabricated: Phase 5 writes only null.
  constraint transcript_segments_speaker_format
    check (speaker is null or speaker ~ '^[A-Za-z0-9 _-]{1,64}$')
);

comment on table public.transcript_segments is
  'Ordered transcript segments with integer millisecond timestamps on the global media timeline. Unique per (transcript_id, segment_index).';
comment on column public.transcript_segments.speaker is
  'Diarization label. Null until a diarization-capable provider is enabled; never fabricated.';

-- ---------------------------------------------------------------------------
-- Privileges
-- ---------------------------------------------------------------------------
revoke all on table public.transcripts, public.transcript_segments from anon;
revoke all on table public.transcripts, public.transcript_segments from authenticated;
grant select on table public.transcripts, public.transcript_segments to authenticated;

-- The worker writes exclusively through public.finalize_transcription.
revoke insert, update, delete, truncate
  on table public.transcripts, public.transcript_segments from service_role;

-- ---------------------------------------------------------------------------
-- RLS — owner SELECT only, no client writes in Phase 5
-- ---------------------------------------------------------------------------
alter table public.transcripts enable row level security;
alter table public.transcript_segments enable row level security;

create policy "transcripts_select_own"
on public.transcripts
for select
to authenticated
using ((select auth.uid()) = user_id);

create policy "transcript_segments_select_own"
on public.transcript_segments
for select
to authenticated
using ((select auth.uid()) = user_id);

-- ---------------------------------------------------------------------------
-- Technical ceiling for one transcript payload (not a product quota)
-- ---------------------------------------------------------------------------
create function private.max_transcript_segments()
returns integer
language sql
immutable
set search_path = ''
as $$ select 100000 $$;

revoke execute on function private.max_transcript_segments() from public, anon, authenticated, service_role;

create function private.max_transcript_payload_bytes()
returns integer
language sql
immutable
set search_path = ''
as $$ select 67108864 $$;

revoke execute on function private.max_transcript_payload_bytes() from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- public.finalize_transcription
-- ---------------------------------------------------------------------------
-- Atomically: verify the claim and the expected state, create the transcript,
-- insert the ordered segments, transition FINALIZING -> COMPLETED (job_events
-- written by trigger). Idempotent for the same claim: a replay after a lost
-- response returns the transcript that already committed, so the worker never
-- has to guess whether it succeeded.
create function public.finalize_transcription(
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
  -- indexes from zero, non-decreasing starts, no overlap, and nothing past the
  -- prepared-audio duration for this job.
  select bool_or(bad) into v_invalid
    from (
      select
        segment_index <> ordinality - 1
        or end_ms > v_asset.duration_ms
        or (lag(start_ms) over w is not null and start_ms < lag(start_ms) over w)
        or (lag(end_ms) over w is not null and start_ms < lag(end_ms) over w) as bad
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

-- ---------------------------------------------------------------------------
-- public.get_transcription_job_state
-- ---------------------------------------------------------------------------
-- Narrow, read-only reconciliation view for the worker. Its only purpose is to
-- let an execution whose finalize response was lost discover the truth without
-- guessing: transcript_id is non-null exactly when the finalize committed.
create function public.get_transcription_job_state(p_job_id uuid, p_claim_token uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_job public.transcription_jobs;
  v_execution_id uuid;
  v_transcript public.transcripts;
begin
  if p_job_id is null then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  select j.* into v_job from public.transcription_jobs j where j.id = p_job_id;
  if v_job.id is null then
    raise exception 'job_not_found' using errcode = 'P0001';
  end if;

  v_execution_id := private.assert_job_claim(v_job.id, p_claim_token);

  select t.* into v_transcript from public.transcripts t where t.job_id = v_job.id;

  return jsonb_build_object(
    'job_id', v_job.id,
    'status', v_job.status,
    'failure_code', v_job.failure_code,
    'claimed_at', v_job.claimed_at,
    'execution_id', v_execution_id,
    'transcript_id', v_transcript.id,
    'transcript_execution_id', v_transcript.execution_id,
    'segment_count', v_transcript.segment_count,
    'completed_at', v_transcript.created_at
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- Privileges
-- ---------------------------------------------------------------------------
revoke execute on function public.finalize_transcription(uuid, uuid, text, text, text, jsonb)
  from public, anon, authenticated;
revoke execute on function public.get_transcription_job_state(uuid, uuid)
  from public, anon, authenticated;

grant execute on function public.finalize_transcription(uuid, uuid, text, text, text, jsonb) to service_role;
grant execute on function public.get_transcription_job_state(uuid, uuid) to service_role;
