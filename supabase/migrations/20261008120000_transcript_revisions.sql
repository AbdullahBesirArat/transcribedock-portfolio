-- S06: durable transcript revision history, forward-only restore, and
-- transcript-internal literal find & replace. Additive only: no existing
-- migration is edited, the worker is untouched, and export output is unchanged.
--
-- One revision per user operation. A replace that touches forty segments is one
-- undoable unit, which is what makes restore meaningful. History is append-only
-- by privilege (no DML grant to any client role) rather than by a DELETE-blocking
-- trigger, so the terminal-job-deletion and account-deletion cascades still
-- compose -- the S02 ledger lesson.

create table public.transcript_revisions (
  transcript_id uuid not null,
  user_id uuid not null,
  revision bigint not null check (revision > 0),
  kind text not null check (kind in ('SEGMENT_EDIT', 'REPLACE', 'RESTORE')),
  segment_count integer not null check (segment_count between 1 and 200),
  -- Only a RESTORE names the revision it re-applied.
  restored_from bigint check (restored_from is null or restored_from > 0),
  created_at timestamptz not null default now(),
  primary key (transcript_id, revision),
  constraint transcript_revisions_transcript_fkey
    foreign key (transcript_id, user_id) references public.transcripts (id, user_id)
    on delete cascade,
  constraint transcript_revisions_restore_shape
    check ((kind = 'RESTORE') = (restored_from is not null))
);
comment on table public.transcript_revisions is
  'Append-only history: one row per owner edit operation on a transcript.';

create table public.transcript_revision_segments (
  transcript_id uuid not null,
  revision bigint not null,
  user_id uuid not null,
  segment_id uuid not null,
  segment_index integer not null check (segment_index >= 0),
  previous_text text not null,
  new_text text not null,
  segment_version integer not null check (segment_version >= 0),
  primary key (transcript_id, revision, segment_id),
  constraint transcript_revision_segments_parent_fkey
    foreign key (transcript_id, revision) references public.transcript_revisions (transcript_id, revision)
    on delete cascade,
  constraint transcript_revision_segments_owner_fkey
    foreign key (transcript_id, user_id) references public.transcripts (id, user_id)
    on delete cascade
);
comment on table public.transcript_revision_segments is
  'Before/after text for each segment changed by one revision. Restore target.';

-- The primary keys already order history by (transcript_id, revision); this
-- serves the ownership-scoped listing without reading the parent rows.
create index transcript_revision_segments_owner_idx
  on public.transcript_revision_segments (transcript_id, user_id);

alter table public.transcript_revisions enable row level security;
alter table public.transcript_revision_segments enable row level security;
revoke all on public.transcript_revisions from public, anon, authenticated, service_role;
revoke all on public.transcript_revision_segments from public, anon, authenticated, service_role;
grant select on public.transcript_revisions to authenticated;
grant select on public.transcript_revision_segments to authenticated;
create policy revisions_read_own on public.transcript_revisions for select to authenticated
  using (user_id = (select auth.uid()));
create policy revision_segments_read_own on public.transcript_revision_segments for select to authenticated
  using (user_id = (select auth.uid()));

-- Shared validation so edit, replace and restore cannot drift apart.
create function private.normalize_segment_text(p_text text) returns text
language sql immutable set search_path = '' as $$
  select btrim(replace(replace(p_text, E'\r\n', E'\n'), E'\r', E'\n'), E' \t\n')
$$;
revoke all on function private.normalize_segment_text(text) from public, anon, authenticated, service_role;

create function private.segment_text_ok(p_text text) returns boolean
language sql immutable set search_path = '' as $$
  select p_text is not null and char_length(p_text) between 1 and 10000
    and p_text !~ '[\x01-\x08\x0B\x0C\x0E-\x1F\x7F]'
$$;
revoke all on function private.segment_text_ok(text) from public, anon, authenticated, service_role;

-- Literal, case-foldable matching. No pattern interpretation and no regular
-- expression machinery, matching the dashboard search stance. Unicode case
-- folding can change string length (for example Turkish dotted capital I), which
-- would misalign offsets, so a length change forces exact matching for that
-- value instead of corrupting text.
create function private.fold_aligned(p_text text, p_match_case boolean) returns text
language sql immutable set search_path = '' as $$
  select case
    when p_match_case then p_text
    when char_length(lower(p_text)) <> char_length(p_text) then p_text
    else lower(p_text)
  end
$$;
revoke all on function private.fold_aligned(text, boolean) from public, anon, authenticated, service_role;

create function private.literal_matches(p_text text, p_needle text, p_match_case boolean)
returns integer language plpgsql immutable set search_path = '' as $$
declare
  v_exact boolean := p_match_case
    or char_length(lower(p_text)) <> char_length(p_text)
    or char_length(lower(p_needle)) <> char_length(p_needle);
  v_hay text := private.fold_aligned(p_text, v_exact);
  v_need text := private.fold_aligned(p_needle, v_exact);
  v_len integer := char_length(p_needle);
  v_at integer := 1;
  v_pos integer;
  v_count integer := 0;
begin
  if p_text is null or p_needle is null or v_len = 0 then return 0; end if;
  loop
    v_pos := strpos(substr(v_hay, v_at), v_need);
    if v_pos = 0 then return v_count; end if;
    v_count := v_count + 1;
    -- Bounded work per segment; segments are capped at 10,000 characters.
    if v_count > 2000 then raise exception 'too_many_matches' using errcode = 'P0001'; end if;
    v_at := v_at + v_pos - 1 + v_len;
  end loop;
end;
$$;
revoke all on function private.literal_matches(text, text, boolean) from public, anon, authenticated, service_role;

create function private.replace_literal(p_text text, p_needle text, p_replacement text, p_match_case boolean)
returns text language plpgsql immutable set search_path = '' as $$
declare
  v_exact boolean := p_match_case
    or char_length(lower(p_text)) <> char_length(p_text)
    or char_length(lower(p_needle)) <> char_length(p_needle);
  v_hay text;
  v_need text;
  v_len integer := char_length(p_needle);
  v_at integer := 1;
  v_pos integer;
  v_out text := '';
  v_guard integer := 0;
begin
  if p_text is null or p_needle is null or v_len = 0 then return p_text; end if;
  -- Exact matching uses the C implementation, which is linear.
  if v_exact then return replace(p_text, p_needle, p_replacement); end if;
  v_hay := lower(p_text);
  v_need := lower(p_needle);
  loop
    v_guard := v_guard + 1;
    if v_guard > 2000 then raise exception 'too_many_matches' using errcode = 'P0001'; end if;
    v_pos := strpos(substr(v_hay, v_at), v_need);
    if v_pos = 0 then return v_out || substr(p_text, v_at); end if;
    v_out := v_out || substr(p_text, v_at, v_pos - 1) || p_replacement;
    v_at := v_at + v_pos - 1 + v_len;
  end loop;
end;
$$;
revoke all on function private.replace_literal(text, text, text, boolean) from public, anon, authenticated, service_role;

-- Concurrency values cross every boundary as decimal strings, including values
-- above Number.MAX_SAFE_INTEGER (spec 15). Parsed here, never in JavaScript.
create function private.parse_revision(p_value text) returns bigint
language plpgsql immutable set search_path = '' as $$
begin
  if p_value is null or p_value !~ '^[0-9]{1,19}$' then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;
  return p_value::bigint;
exception when numeric_value_out_of_range then
  raise exception 'invalid_request' using errcode = 'P0001';
end;
$$;
revoke all on function private.parse_revision(text) from public, anon, authenticated, service_role;

-- Records one operation. Callers have already locked the transcript row.
create function private.record_revision(p_transcript_id uuid, p_user_id uuid, p_revision bigint,
  p_kind text, p_segment_count integer, p_restored_from bigint)
returns void language sql set search_path = '' as $$
  insert into public.transcript_revisions
    (transcript_id, user_id, revision, kind, segment_count, restored_from)
  values (p_transcript_id, p_user_id, p_revision, p_kind, p_segment_count, p_restored_from)
$$;
revoke all on function private.record_revision(uuid, uuid, bigint, text, integer, bigint) from public, anon, authenticated, service_role;

-- Phase 6 editing stays byte-identical in signature and return shape, so an
-- older web build keeps working against this database and simply gains history.
create or replace function public.edit_transcript_segment(p_segment_id uuid, p_expected_version integer, p_text text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_transcript_id uuid;
  v_revision bigint;
  v_segment public.transcript_segments;
  v_previous text;
  v_text text := private.normalize_segment_text(p_text);
begin
  if auth.uid() is null then raise exception 'not_authenticated' using errcode = 'P0001'; end if;
  if p_expected_version is null or p_expected_version < 0 or not private.segment_text_ok(v_text) then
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
    v_previous := v_segment.text;
    update public.transcript_segments set text = v_text, is_edited = true,
      original_text = coalesce(original_text, text), version = version + 1,
      updated_at = greatest(clock_timestamp(), updated_at)
      where id = p_segment_id returning * into v_segment;
    update public.transcripts set revision = revision + 1 where id = v_transcript_id
      returning revision into v_revision;
    perform private.record_revision(v_transcript_id, auth.uid(), v_revision, 'SEGMENT_EDIT', 1, null);
    insert into public.transcript_revision_segments (transcript_id, revision, user_id,
      segment_id, segment_index, previous_text, new_text, segment_version)
    values (v_transcript_id, v_revision, auth.uid(), v_segment.id, v_segment.segment_index,
      v_previous, v_segment.text, v_segment.version);
  end if;
  return jsonb_build_object('ok', true, 'revision', v_revision::text,
    'segment', private.segment_json(v_segment));
end;
$$;
revoke all on function public.edit_transcript_segment(uuid, integer, text) from public, anon, authenticated, service_role;
grant execute on function public.edit_transcript_segment(uuid, integer, text) to authenticated;

-- Owner-scoped history listing, newest first, bounded page.
create function public.read_transcript_revisions(p_job_id uuid, p_before text default null,
  p_limit integer default 20)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('revision', t.revision::text, 'transcript_id', t.id,
    'entries', coalesce((select jsonb_agg(q.item order by q.revision desc) from (
      select r.revision, jsonb_build_object(
        'revision', r.revision::text, 'kind', r.kind,
        'segment_count', r.segment_count,
        'restored_from', case when r.restored_from is null then null else r.restored_from::text end,
        'created_at', r.created_at,
        'first_segment_index', (select min(rs.segment_index)
          from public.transcript_revision_segments rs
          where rs.transcript_id = r.transcript_id and rs.revision = r.revision
            and rs.user_id = auth.uid()),
        'preview', (select left(rs.new_text, 160) from public.transcript_revision_segments rs
          where rs.transcript_id = r.transcript_id and rs.revision = r.revision
            and rs.user_id = auth.uid() order by rs.segment_index limit 1)
      ) as item
      from public.transcript_revisions r
      where r.transcript_id = t.id and r.user_id = auth.uid()
        and (p_before is null or r.revision < private.parse_revision(p_before))
      order by r.revision desc
      limit least(p_limit, 50)
    ) q), '[]'::jsonb))
  from public.transcripts t
  where t.job_id = p_job_id and t.user_id = auth.uid() and p_limit between 1 and 50
$$;
revoke all on function public.read_transcript_revisions(uuid, text, integer) from public, anon, authenticated, service_role;
grant execute on function public.read_transcript_revisions(uuid, text, integer) to authenticated;

-- Full before/after text for one revision, bounded by the operation cap.
create function public.read_transcript_revision_detail(p_job_id uuid, p_revision text)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('revision', t.revision::text, 'entry_revision', r.revision::text,
    'kind', r.kind, 'created_at', r.created_at,
    'restored_from', case when r.restored_from is null then null else r.restored_from::text end,
    'segments', coalesce((select jsonb_agg(jsonb_build_object(
        'segment_id', rs.segment_id, 'segment_index', rs.segment_index,
        'previous_text', rs.previous_text, 'new_text', rs.new_text,
        'segment_version', rs.segment_version) order by rs.segment_index)
      from public.transcript_revision_segments rs
      where rs.transcript_id = r.transcript_id and rs.revision = r.revision
        and rs.user_id = auth.uid()), '[]'::jsonb))
  from public.transcripts t
  join public.transcript_revisions r on r.transcript_id = t.id and r.user_id = t.user_id
  where t.job_id = p_job_id and t.user_id = auth.uid()
    and r.revision = private.parse_revision(p_revision)
$$;
revoke all on function public.read_transcript_revision_detail(uuid, text) from public, anon, authenticated, service_role;
grant execute on function public.read_transcript_revision_detail(uuid, text) to authenticated;

-- Literal transcript-internal find. Same stance as read_dashboard: strpos only,
-- so %, _, backslash and regex punctuation are all literal.
create function public.find_in_transcript(p_job_id uuid, p_query text,
  p_match_case boolean default false, p_from integer default 0, p_limit integer default 50)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('revision', t.revision::text, 'transcript_id', t.id,
    'query', p_query, 'match_case', p_match_case,
    'matches', coalesce((select jsonb_agg(q.item order by q.segment_index) from (
      select s.segment_index, jsonb_build_object(
        'segment_id', s.id, 'segment_index', s.segment_index, 'version', s.version,
        'start_ms', s.start_ms, 'end_ms', s.end_ms,
        'match_count', private.literal_matches(s.text, p_query, p_match_case),
        'text', left(s.text, 400)) as item
      from public.transcript_segments s
      where s.transcript_id = t.id and s.user_id = auth.uid()
        and s.segment_index >= p_from
        and private.literal_matches(s.text, p_query, p_match_case) > 0
      order by s.segment_index
      limit least(p_limit, 200)
    ) q), '[]'::jsonb))
  from public.transcripts t
  where t.job_id = p_job_id and t.user_id = auth.uid()
    and p_query is not null and char_length(p_query) between 1 and 200
    and p_from >= 0 and p_limit between 1 and 200
$$;
revoke all on function public.find_in_transcript(uuid, text, boolean, integer, integer) from public, anon, authenticated, service_role;
grant execute on function public.find_in_transcript(uuid, text, boolean, integer, integer) to authenticated;

-- Atomic bounded replace. One new revision for the whole operation, or nothing.
create function public.replace_in_transcript(p_job_id uuid, p_query text, p_replacement text,
  p_expected_revision text, p_match_case boolean default false, p_segment_ids uuid[] default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_t public.transcripts;
  v_expected bigint := private.parse_revision(p_expected_revision);
  v_seg record;
  v_next text;
  v_changed integer := 0;
  v_replacements integer := 0;
begin
  if auth.uid() is null then raise exception 'not_authenticated' using errcode = 'P0001'; end if;
  if p_query is null or char_length(p_query) not between 1 and 200
     or p_replacement is null or char_length(p_replacement) > 10000
     or p_replacement ~ '[\x01-\x08\x0B\x0C\x0E-\x1F\x7F]'
     or p_query ~ '[\x01-\x08\x0B\x0C\x0E-\x1F\x7F]'
     or (p_segment_ids is not null and coalesce(array_length(p_segment_ids, 1), 0) not between 1 and 200) then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;
  select * into v_t from public.transcripts t
    where t.job_id = p_job_id and t.user_id = auth.uid() for update;
  if v_t.id is null then raise exception 'not_found' using errcode = 'P0001'; end if;
  if v_t.revision <> v_expected then
    return jsonb_build_object('ok', false, 'code', 'conflict', 'revision', v_t.revision::text);
  end if;

  -- Reserve the revision number before writing rows, so the parent exists.
  for v_seg in
    select s.* from public.transcript_segments s
    where s.transcript_id = v_t.id and s.user_id = auth.uid()
      and (p_segment_ids is null or s.id = any (p_segment_ids))
      and private.literal_matches(s.text, p_query, p_match_case) > 0
    order by s.segment_index
    for update
  loop
    v_changed := v_changed + 1;
    if v_changed > 200 then raise exception 'too_many_segments' using errcode = 'P0001'; end if;
  end loop;
  if v_changed = 0 then
    return jsonb_build_object('ok', true, 'revision', v_t.revision::text,
      'changed_segments', 0, 'replacements', 0);
  end if;

  update public.transcripts set revision = revision + 1 where id = v_t.id
    returning revision into v_expected;
  perform private.record_revision(v_t.id, auth.uid(), v_expected, 'REPLACE', v_changed, null);

  for v_seg in
    select s.* from public.transcript_segments s
    where s.transcript_id = v_t.id and s.user_id = auth.uid()
      and (p_segment_ids is null or s.id = any (p_segment_ids))
      and private.literal_matches(s.text, p_query, p_match_case) > 0
    order by s.segment_index
  loop
    v_replacements := v_replacements + private.literal_matches(v_seg.text, p_query, p_match_case);
    v_next := private.normalize_segment_text(
      private.replace_literal(v_seg.text, p_query, p_replacement, p_match_case));
    -- A replacement that empties or overflows a segment rejects the whole
    -- operation rather than writing a partially applied transcript.
    if not private.segment_text_ok(v_next) then
      raise exception 'replacement_invalid' using errcode = 'P0001';
    end if;
    if v_next is distinct from v_seg.text then
      insert into public.transcript_revision_segments (transcript_id, revision, user_id,
        segment_id, segment_index, previous_text, new_text, segment_version)
      values (v_t.id, v_expected, auth.uid(), v_seg.id, v_seg.segment_index,
        v_seg.text, v_next, v_seg.version + 1);
      update public.transcript_segments set text = v_next, is_edited = true,
        original_text = coalesce(original_text, text), version = version + 1,
        updated_at = greatest(clock_timestamp(), updated_at)
        where id = v_seg.id;
    else
      -- Normalization collapsed the change; keep counts honest.
      v_changed := v_changed - 1;
    end if;
  end loop;

  if v_changed = 0 then
    raise exception 'replacement_invalid' using errcode = 'P0001';
  end if;
  update public.transcript_revisions set segment_count = v_changed
    where transcript_id = v_t.id and revision = v_expected;
  return jsonb_build_object('ok', true, 'revision', v_expected::text,
    'changed_segments', v_changed, 'replacements', v_replacements);
end;
$$;
revoke all on function public.replace_in_transcript(uuid, text, text, text, boolean, uuid[]) from public, anon, authenticated, service_role;
grant execute on function public.replace_in_transcript(uuid, text, text, text, boolean, uuid[]) to authenticated;

-- Forward-only restore: re-applies the previous text of a recorded revision as a
-- NEW revision. History is never rewritten, so an undo is itself undoable.
create function public.restore_transcript_revision(p_job_id uuid, p_revision text,
  p_expected_revision text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_t public.transcripts;
  v_target bigint := private.parse_revision(p_revision);
  v_expected bigint := private.parse_revision(p_expected_revision);
  v_new bigint;
  v_row record;
  v_changed integer := 0;
begin
  if auth.uid() is null then raise exception 'not_authenticated' using errcode = 'P0001'; end if;
  select * into v_t from public.transcripts t
    where t.job_id = p_job_id and t.user_id = auth.uid() for update;
  if v_t.id is null then raise exception 'not_found' using errcode = 'P0001'; end if;
  if v_t.revision <> v_expected then
    return jsonb_build_object('ok', false, 'code', 'conflict', 'revision', v_t.revision::text);
  end if;
  if not exists (select 1 from public.transcript_revisions r
    where r.transcript_id = v_t.id and r.revision = v_target and r.user_id = auth.uid()) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;

  select count(*) into v_changed from public.transcript_revision_segments rs
    join public.transcript_segments s on s.id = rs.segment_id and s.user_id = rs.user_id
    where rs.transcript_id = v_t.id and rs.revision = v_target and rs.user_id = auth.uid()
      and s.text is distinct from rs.previous_text;
  if v_changed = 0 then
    return jsonb_build_object('ok', true, 'revision', v_t.revision::text,
      'changed_segments', 0, 'restored_from', v_target::text);
  end if;

  update public.transcripts set revision = revision + 1 where id = v_t.id
    returning revision into v_new;
  perform private.record_revision(v_t.id, auth.uid(), v_new, 'RESTORE', v_changed, v_target);

  for v_row in
    select rs.segment_id, rs.segment_index, rs.previous_text, s.text as current_text, s.version
    from public.transcript_revision_segments rs
    join public.transcript_segments s on s.id = rs.segment_id and s.user_id = rs.user_id
    where rs.transcript_id = v_t.id and rs.revision = v_target and rs.user_id = auth.uid()
      and s.text is distinct from rs.previous_text
    order by rs.segment_index
    for update of s
  loop
    if not private.segment_text_ok(v_row.previous_text) then
      raise exception 'restore_invalid' using errcode = 'P0001';
    end if;
    insert into public.transcript_revision_segments (transcript_id, revision, user_id,
      segment_id, segment_index, previous_text, new_text, segment_version)
    values (v_t.id, v_new, auth.uid(), v_row.segment_id, v_row.segment_index,
      v_row.current_text, v_row.previous_text, v_row.version + 1);
    update public.transcript_segments set text = v_row.previous_text, is_edited = true,
      original_text = coalesce(original_text, text), version = version + 1,
      updated_at = greatest(clock_timestamp(), updated_at)
      where id = v_row.segment_id;
  end loop;

  return jsonb_build_object('ok', true, 'revision', v_new::text,
    'changed_segments', v_changed, 'restored_from', v_target::text);
end;
$$;
revoke all on function public.restore_transcript_revision(uuid, text, text) from public, anon, authenticated, service_role;
grant execute on function public.restore_transcript_revision(uuid, text, text) to authenticated;
