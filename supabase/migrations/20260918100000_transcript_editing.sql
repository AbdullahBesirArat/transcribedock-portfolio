-- Phase 6 A1-A3: additive editing; worker finalization and privileges stay intact.
alter table public.transcripts add column revision bigint not null default 0
  check (revision >= 0);
alter table public.transcript_segments
  add column is_edited boolean not null default false,
  add column updated_at timestamptz,
  add column version integer not null default 0 check (version >= 0),
  add column original_text text;
update public.transcript_segments set updated_at = created_at;
alter table public.transcript_segments alter column updated_at set default now(),
  alter column updated_at set not null;

create function private.guard_transcript_segment_update() returns trigger
language plpgsql set search_path = '' as $$
begin
  if (new.id, new.transcript_id, new.user_id, new.segment_index, new.start_ms,
      new.end_ms, new.speaker, new.created_at) is distinct from
     (old.id, old.transcript_id, old.user_id, old.segment_index, old.start_ms,
      old.end_ms, old.speaker, old.created_at) then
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
revoke all on function private.guard_transcript_segment_update() from public, anon, authenticated, service_role;
create trigger guard_transcript_segment_update before update on public.transcript_segments
  for each row execute function private.guard_transcript_segment_update();

-- Explicit public projection: audit baseline and ownership are never API payloads.
create function private.segment_json(s public.transcript_segments) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object('id', s.id, 'segment_index', s.segment_index,
    'start_ms', s.start_ms, 'end_ms', s.end_ms, 'text', s.text, 'speaker', s.speaker,
    'is_edited', s.is_edited, 'version', s.version,
    'created_at', s.created_at, 'updated_at', s.updated_at)
$$;
revoke all on function private.segment_json(public.transcript_segments) from public, anon, authenticated, service_role;

create function public.edit_transcript_segment(p_segment_id uuid, p_expected_version integer, p_text text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_transcript_id uuid;
  v_revision bigint;
  v_segment public.transcript_segments;
  v_text text := btrim(replace(replace(p_text, E'\r\n', E'\n'), E'\r', E'\n'), E' \t\n');
begin
  if auth.uid() is null then raise exception 'not_authenticated' using errcode = 'P0001'; end if;
  if p_expected_version is null or p_expected_version < 0 or v_text is null
     or char_length(v_text) not between 1 and 10000
     or v_text ~ '[\x01-\x08\x0B\x0C\x0E-\x1F\x7F]' then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;
  select s.transcript_id into v_transcript_id from public.transcript_segments s
    where s.id = p_segment_id and s.user_id = auth.uid();
  if v_transcript_id is null then raise exception 'not_found' using errcode = 'P0001'; end if;
  -- Every edit takes locks in parent -> segment order; different segments retain independent versions.
  select t.revision into v_revision from public.transcripts t
    where t.id = v_transcript_id and t.user_id = auth.uid() for update;
  select * into v_segment from public.transcript_segments s
    where s.id = p_segment_id and s.user_id = auth.uid() for update;
  if v_segment.id is null then raise exception 'not_found' using errcode = 'P0001'; end if;
  if v_segment.version <> p_expected_version then
    return jsonb_build_object('ok', false, 'code', 'conflict', 'revision', v_revision::text,
      'segment', private.segment_json(v_segment));
  end if;
  if v_segment.text is distinct from v_text then
    update public.transcript_segments set text = v_text, is_edited = true,
      original_text = coalesce(original_text, text), version = version + 1,
      updated_at = greatest(clock_timestamp(), updated_at)
      where id = p_segment_id returning * into v_segment;
    update public.transcripts set revision = revision + 1 where id = v_transcript_id
      returning revision into v_revision;
  end if;
  return jsonb_build_object('ok', true, 'revision', v_revision::text,
    'segment', private.segment_json(v_segment));
end;
$$;
revoke all on function public.edit_transcript_segment(uuid, integer, text) from public, anon, authenticated, service_role;
grant execute on function public.edit_transcript_segment(uuid, integer, text) to authenticated;
