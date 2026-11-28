-- S06 follow-up: make literal matching linear.
--
-- Measured against the first implementation on this branch: counting matches
-- with a strpos/substr loop is quadratic in the match count, because substr
-- copies the remaining tail on every iteration. A 10,000-character segment
-- (the per-segment cap) holding 909 matches cost 123 ms, and a pathological
-- one 207 ms before hitting the loop's own 2,000-match guard. find_in_transcript
-- evaluates the count per candidate segment, so a dense page could have spent
-- seconds in PL/pgSQL.
--
-- Both helpers now do their work in C:
--   * counting uses the length difference after replace(), which removes
--     exactly the non-overlapping occurrences the replacement also targets, so
--     count and replace cannot disagree;
--   * case-insensitive replacement splits the folded text once and joins once.
--     Folding is length-preserving on that path by construction, so the folded
--     pieces' lengths map onto the original text and the original casing of
--     unmatched text is preserved without any loop.
--
-- No signature, return type, grant or behaviour changes: this is the same
-- matching semantics computed faster, so the per-segment match cap is gone
-- along with the loop that needed it.

create function private.needs_exact(p_text text, p_needle text, p_match_case boolean)
returns boolean language sql immutable set search_path = '' as $$
  select p_match_case
    or char_length(lower(coalesce(p_text, ''))) <> char_length(coalesce(p_text, ''))
    or char_length(lower(coalesce(p_needle, ''))) <> char_length(coalesce(p_needle, ''))
$$;
revoke all on function private.needs_exact(text, text, boolean) from public, anon, authenticated, service_role;

create or replace function private.literal_matches(p_text text, p_needle text, p_match_case boolean)
returns integer language sql immutable set search_path = '' as $$
  select case
    when p_text is null or p_needle is null or char_length(p_needle) = 0 then 0
    else (char_length(g.h) - char_length(replace(g.h, g.n, ''))) / char_length(p_needle)
  end
  from (select private.fold_aligned(p_text, e.v) as h, private.fold_aligned(p_needle, e.v) as n
        from (select private.needs_exact(p_text, p_needle, p_match_case) as v) e) g
$$;
revoke all on function private.literal_matches(text, text, boolean) from public, anon, authenticated, service_role;

create or replace function private.replace_literal(p_text text, p_needle text, p_replacement text, p_match_case boolean)
returns text language plpgsql immutable set search_path = '' as $$
declare
  v_parts text[];
  v_result text;
begin
  if p_text is null or p_needle is null or char_length(p_needle) = 0 then return p_text; end if;
  if private.needs_exact(p_text, p_needle, p_match_case) then
    return replace(p_text, p_needle, p_replacement);
  end if;
  v_parts := string_to_array(lower(p_text), lower(p_needle));
  select array_to_string(array_agg(substr(p_text, q.off, q.len) order by q.ord), p_replacement)
    into v_result
  from (
    -- The running sum is bigint; substr needs integer, and the value is bounded
    -- by the 10,000-character segment cap.
    select t.ord, char_length(t.part) as len,
      (1 + coalesce(sum(char_length(t.part) + char_length(p_needle))
            over (order by t.ord rows between unbounded preceding and 1 preceding), 0))::integer as off
    from unnest(v_parts) with ordinality as t(part, ord)
  ) q;
  return v_result;
end;
$$;
revoke all on function private.replace_literal(text, text, text, boolean) from public, anon, authenticated, service_role;

-- Evaluate the count once per candidate segment instead of once in the filter
-- and again in the projection.
create or replace function public.find_in_transcript(p_job_id uuid, p_query text,
  p_match_case boolean default false, p_from integer default 0, p_limit integer default 50)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('revision', t.revision::text, 'transcript_id', t.id,
    'query', p_query, 'match_case', p_match_case,
    'matches', coalesce((select jsonb_agg(q.item order by q.segment_index) from (
      select s.segment_index, jsonb_build_object(
        'segment_id', s.id, 'segment_index', s.segment_index, 'version', s.version,
        'start_ms', s.start_ms, 'end_ms', s.end_ms,
        'match_count', m.count,
        'text', left(s.text, 400)) as item
      from public.transcript_segments s
      cross join lateral (select private.literal_matches(s.text, p_query, p_match_case) as count) m
      where s.transcript_id = t.id and s.user_id = auth.uid()
        and s.segment_index >= p_from
        and m.count > 0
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
