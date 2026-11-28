-- Owner-scoped dashboard queries. SQL joins avoid PostgREST's to-one ordering
-- inference for the composite media FK; no redundant uniqueness constraint.
create function public.read_dashboard(
  p_search text default '', p_status text default '',
  p_sort text default 'newest', p_page integer default 1
) returns jsonb language plpgsql stable security invoker set search_path = '' as $$
declare result jsonb;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if p_search is null or char_length(p_search) > 200
    or p_status is null or p_status not in ('', 'active', 'COMPLETED', 'FAILED', 'UPLOADING', 'FAILED_RETRYABLE')
    or p_sort is null or p_sort not in ('newest', 'oldest', 'longest', 'shortest')
    or p_page is null or p_page not between 1 and 100000 then
    raise exception 'invalid_request';
  end if;
  with owned as materialized (
    select j.id, j.status, j.failure_code, j.created_at, j.updated_at,
      a.original_filename, a.duration_ms, t.provider
    from public.transcription_jobs j
    left join public.media_assets a on a.job_id = j.id and a.user_id = j.user_id
    left join public.transcripts t on t.job_id = j.id and t.user_id = j.user_id
    where j.user_id = auth.uid()
  ), matched as materialized (
    select o.* from owned o where
      (p_status = '' or o.status::text = p_status or
        (p_status = 'active' and o.status not in ('COMPLETED', 'FAILED', 'CREATED', 'UPLOADING')))
      -- strpos treats %, _, backslash and SQL punctuation literally.
      and (p_search = '' or strpos(lower(coalesce(o.original_filename, '')), lower(p_search)) > 0
        or exists (select 1 from public.transcript_segments s
          join public.transcripts t on t.id = s.transcript_id and t.user_id = s.user_id
          where t.job_id = o.id and s.user_id = auth.uid()
            and strpos(lower(s.text), lower(p_search)) > 0))
  ), page as (
    select * from matched order by
      case when p_sort = 'newest' then created_at end desc,
      case when p_sort = 'oldest' then created_at end asc,
      case when p_sort = 'longest' then duration_ms end desc nulls last,
      case when p_sort = 'shortest' then duration_ms end asc nulls last,
      id asc
    limit 25 offset ((p_page - 1) * 25)
  )
  select jsonb_build_object(
    'rows', coalesce((select jsonb_agg(to_jsonb(page)) from page), '[]'::jsonb),
    'matched', (select count(*) from matched),
    'total', (select count(*) from owned),
    'active', (select count(*) from owned where status not in ('COMPLETED', 'FAILED', 'CREATED', 'UPLOADING')),
    'attention', (select count(*) from owned where status in ('FAILED', 'UPLOADING')),
    'state_key', (select coalesce(md5(string_agg(id::text || status::text || updated_at::text, ',' order by id)), '')
      from owned where status not in ('COMPLETED', 'FAILED', 'CREATED', 'UPLOADING'))
  ) into result;
  return result;
end;
$$;
revoke all on function public.read_dashboard(text, text, text, integer) from public, anon, authenticated, service_role;
grant execute on function public.read_dashboard(text, text, text, integer) to authenticated;
