-- S07: transcript annotations -- highlights, bookmarks and user-written notes.
-- Additive only: no existing migration is edited, the worker is untouched, and
-- export output is unchanged.
--
-- Annotations are anchored to SEGMENT IDENTITY, never to a character offset.
-- That is deliberate and load-bearing: S06's replace_in_transcript may change a
-- segment's text and its length arbitrarily, and revision history is
-- append-only, so an offset anchor would need migrating on every edit, replace
-- and restore. No S06 path changes transcript_segments.id or segment_index, and
-- none inserts or deletes a segment row, so a segment anchor survives every S06
-- operation and can never mispoint.
--
-- Annotations are not transcript content, so they deliberately do NOT bump
-- transcripts.revision and write no transcript_revisions row: that would make
-- "Undo" ambiguous between a highlight and a text edit.

-- Mirrors transcripts_id_user_key: a composite key so an owner-scoped child can
-- reference a segment WITHIN a transcript by foreign key rather than by trigger.
-- Guaranteed to succeed on existing data because id is already the primary key.
alter table public.transcript_segments
  add constraint transcript_segments_transcript_id_key unique (transcript_id, id);

-- Shared note validation, so the table constraint and every RPC agree. Same
-- stance as S06's normalize_segment_text / segment_text_ok: CRLF folded, outer
-- whitespace trimmed, control characters refused, tabs and newlines allowed.
create function private.normalize_annotation_note(p_note text) returns text
language sql immutable set search_path = '' as $$
  select btrim(replace(replace(p_note, E'\r\n', E'\n'), E'\r', E'\n'), E' \t\n')
$$;
revoke all on function private.normalize_annotation_note(text) from public, anon, authenticated, service_role;

create function private.annotation_note_ok(p_note text) returns boolean
language sql immutable set search_path = '' as $$
  select p_note is not null and char_length(p_note) between 1 and 1000
    and p_note !~ '[\x01-\x08\x0B\x0C\x0E-\x1F\x7F]'
$$;
revoke all on function private.annotation_note_ok(text) from public, anon, authenticated, service_role;

-- Product quota, not a technical ceiling. 200 is this repository's standing
-- user-facing bound (S04 allows 200 labels; S06 bounds a replace to 200
-- segments), and it is what keeps the panel read a single bounded query.
create function private.max_transcript_annotations() returns integer
language sql immutable set search_path = '' as $$ select 200 $$;
revoke all on function private.max_transcript_annotations() from public, anon, authenticated, service_role;

create table public.transcript_annotations (
  id uuid primary key default gen_random_uuid(),
  transcript_id uuid not null,
  user_id uuid not null,
  segment_id uuid not null,
  kind text not null check (kind in ('HIGHLIGHT', 'BOOKMARK', 'NOTE')),
  note text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  -- Ownership: the transcript must belong to the annotation's owner.
  constraint transcript_annotations_transcript_fkey
    foreign key (transcript_id, user_id) references public.transcripts (id, user_id)
    on delete cascade,
  -- Containment: the segment must belong to THAT transcript. Together with the
  -- ownership key above, a cross-owner or cross-transcript anchor is impossible
  -- by constraint rather than by convention.
  constraint transcript_annotations_segment_fkey
    foreign key (transcript_id, segment_id)
    references public.transcript_segments (transcript_id, id)
    on delete cascade,
  -- A second bookmark on one segment is meaningless, so it is impossible.
  constraint transcript_annotations_one_per_kind
    unique (transcript_id, segment_id, kind),
  -- Same shape-check construction as transcript_revisions_restore_shape.
  constraint transcript_annotations_note_shape
    check ((kind = 'NOTE') = (note is not null)),
  constraint transcript_annotations_note_bounded
    check (note is null or private.annotation_note_ok(note))
);
comment on table public.transcript_annotations is
  'Owner-private annotations on transcript segments: highlights, bookmarks and user-written notes. Anchored to segment identity, never to a text offset.';

-- The uniqueness index already serves the panel read by its transcript_id
-- prefix and the segment foreign key by its (transcript_id, segment_id) prefix.
-- This one serves the owner-scoped listing and the transcript foreign key's
-- cascade, matching S06's transcript_revision_segments_owner_idx.
create index transcript_annotations_owner_idx
  on public.transcript_annotations (transcript_id, user_id);

alter table public.transcript_annotations enable row level security;
revoke all on public.transcript_annotations from public, anon, authenticated, service_role;
grant select on public.transcript_annotations to authenticated;
create policy annotations_read_own on public.transcript_annotations for select to authenticated
  using (user_id = (select auth.uid()));

create function private.annotation_json(a public.transcript_annotations, s public.transcript_segments)
returns jsonb language sql immutable set search_path = '' as $$
  select jsonb_build_object('id', a.id, 'segment_id', a.segment_id,
    'segment_index', s.segment_index, 'kind', a.kind, 'note', a.note,
    'start_ms', s.start_ms, 'end_ms', s.end_ms,
    'snippet', left(s.text, 160),
    'created_at', a.created_at, 'updated_at', a.updated_at)
$$;
revoke all on function private.annotation_json(public.transcript_annotations, public.transcript_segments) from public, anon, authenticated, service_role;

-- Owner-scoped listing in transcript order. Bounded by the per-transcript cap,
-- so the whole set is one query: no paging, no per-segment query and no
-- per-annotation query. A non-owner receives NULL rather than an error, so a
-- guessed job id cannot confirm that the transcript exists.
create function public.read_transcript_annotations(p_job_id uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('revision', t.revision::text, 'transcript_id', t.id,
    'annotations', coalesce((select jsonb_agg(private.annotation_json(a, s)
        order by s.segment_index, a.kind, a.id)
      from public.transcript_annotations a
      join public.transcript_segments s
        on s.transcript_id = a.transcript_id and s.id = a.segment_id
      where a.transcript_id = t.id and a.user_id = auth.uid()), '[]'::jsonb))
  from public.transcripts t
  where t.job_id = p_job_id and t.user_id = auth.uid()
$$;
revoke all on function public.read_transcript_annotations(uuid) from public, anon, authenticated, service_role;
grant execute on function public.read_transcript_annotations(uuid) to authenticated;

-- Creates or updates the single annotation for (transcript, segment, kind).
-- Setting an existing kind updates it, which is only meaningful for NOTE, so
-- HIGHLIGHT and BOOKMARK behave as idempotent toggles. Absent and unowned
-- targets raise the same not_found, so neither confirms the other's existence.
create function public.set_transcript_annotation(p_job_id uuid, p_segment_id uuid,
  p_kind text, p_note text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_transcript public.transcripts;
  v_segment public.transcript_segments;
  v_annotation public.transcript_annotations;
  v_note text := private.normalize_annotation_note(p_note);
begin
  if auth.uid() is null then raise exception 'not_authenticated' using errcode = 'P0001'; end if;
  if p_kind is null or p_kind not in ('HIGHLIGHT', 'BOOKMARK', 'NOTE') then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;
  -- The note-shape rule is enforced here as well as by the table constraint, so
  -- the caller gets a stable refusal instead of a constraint error.
  if (p_kind = 'NOTE') <> (v_note is not null and v_note <> '') then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;
  if p_kind <> 'NOTE' then
    v_note := null;
  elsif not private.annotation_note_ok(v_note) then
    raise exception 'note_invalid' using errcode = 'P0001';
  end if;

  -- Lock the transcript first, in the same parent -> child order every S06
  -- writer uses, so a concurrent set cannot exceed the cap.
  select * into v_transcript from public.transcripts t
    where t.job_id = p_job_id and t.user_id = auth.uid() for update;
  if v_transcript.id is null then raise exception 'not_found' using errcode = 'P0001'; end if;
  -- Containment is checked here and guaranteed by the foreign key: a segment of
  -- another transcript, or of another owner, is not found.
  select * into v_segment from public.transcript_segments s
    where s.id = p_segment_id and s.transcript_id = v_transcript.id
      and s.user_id = auth.uid();
  if v_segment.id is null then raise exception 'not_found' using errcode = 'P0001'; end if;

  select * into v_annotation from public.transcript_annotations a
    where a.transcript_id = v_transcript.id and a.segment_id = p_segment_id
      and a.kind = p_kind;
  if v_annotation.id is null then
    if (select count(*) from public.transcript_annotations a
          where a.transcript_id = v_transcript.id) >= private.max_transcript_annotations() then
      raise exception 'annotation_limit' using errcode = 'P0001';
    end if;
    insert into public.transcript_annotations
      (transcript_id, user_id, segment_id, kind, note)
    values (v_transcript.id, auth.uid(), p_segment_id, p_kind, v_note)
    returning * into v_annotation;
  elsif v_annotation.note is distinct from v_note then
    update public.transcript_annotations
      set note = v_note, updated_at = greatest(clock_timestamp(), updated_at)
      where id = v_annotation.id returning * into v_annotation;
  end if;

  -- Deliberately no revision bump and no transcript_revisions row: an
  -- annotation is not transcript content.
  return jsonb_build_object('ok', true, 'revision', v_transcript.revision::text,
    'annotation', private.annotation_json(v_annotation, v_segment));
end;
$$;
revoke all on function public.set_transcript_annotation(uuid, uuid, text, text) from public, anon, authenticated, service_role;
grant execute on function public.set_transcript_annotation(uuid, uuid, text, text) to authenticated;

create function public.delete_transcript_annotation(p_job_id uuid, p_annotation_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_transcript_id uuid;
  v_deleted uuid;
  v_revision bigint;
begin
  if auth.uid() is null then raise exception 'not_authenticated' using errcode = 'P0001'; end if;
  select t.id, t.revision into v_transcript_id, v_revision from public.transcripts t
    where t.job_id = p_job_id and t.user_id = auth.uid();
  if v_transcript_id is null then raise exception 'not_found' using errcode = 'P0001'; end if;
  delete from public.transcript_annotations a
    where a.id = p_annotation_id and a.transcript_id = v_transcript_id
      and a.user_id = auth.uid()
    returning a.id into v_deleted;
  -- An annotation that does not exist and one owned by somebody else are the
  -- same answer, so a guessed id leaks nothing.
  if v_deleted is null then raise exception 'not_found' using errcode = 'P0001'; end if;
  return jsonb_build_object('ok', true, 'revision', v_revision::text, 'deleted', v_deleted);
end;
$$;
revoke all on function public.delete_transcript_annotation(uuid, uuid) from public, anon, authenticated, service_role;
grant execute on function public.delete_transcript_annotation(uuid, uuid) to authenticated;
