-- A single SQL statement gives each page and revision the same MVCC snapshot.
create function public.read_transcript_page(p_job_id uuid, p_from integer default 0,
  p_limit integer default 100, p_timing_only boolean default false)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('revision', t.revision::text, 'transcript_id', t.id,
    'segment_count', t.segment_count, 'language', t.language, 'created_at', t.created_at,
    'job_id', t.job_id, 'duration_ms', a.duration_ms, 'has_video', a.has_video_stream,
    'segments', coalesce((select jsonb_agg(q.item order by q.segment_index) from (
      select s.segment_index, case when p_timing_only then
        jsonb_build_object('segment_index', s.segment_index, 'start_ms', s.start_ms, 'end_ms', s.end_ms)
        else private.segment_json(s) end as item
      from public.transcript_segments s where s.transcript_id = t.id and s.user_id = auth.uid()
        and s.segment_index >= p_from order by s.segment_index
      limit least(p_limit, case when p_timing_only then 1000 else 100 end)
    ) q), '[]'::jsonb))
  from public.transcripts t join public.media_assets a on a.job_id = t.job_id and a.user_id = t.user_id
  where t.job_id = p_job_id and t.user_id = auth.uid()
    and p_from >= 0 and p_limit between 1 and 1000
$$;
revoke all on function public.read_transcript_page(uuid, integer, integer, boolean) from public, anon, authenticated, service_role;
grant execute on function public.read_transcript_page(uuid, integer, integer, boolean) to authenticated;

-- Separate owner resolver: never broaden the QUEUED/claim-scoped worker RPCs.
create function public.get_transcript_media(p_job_id uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare a public.media_assets; o storage.objects;
begin
  select ma.* into a from public.media_assets ma
    join public.transcription_jobs j on j.id = ma.job_id and j.user_id = ma.user_id
    join public.transcripts t on t.job_id = j.id and t.user_id = j.user_id
    where j.id = p_job_id and j.user_id = auth.uid() and j.status = 'COMPLETED'
      and ma.upload_completed_at is not null and ma.probed_at is not null;
  if a.id is null then raise exception 'not_found' using errcode = 'P0001'; end if;
  select * into o from storage.objects where bucket_id = a.bucket_id and name = a.object_path;
  if o.id is null then raise exception 'media_missing' using errcode = 'P0001'; end if;
  if o.id is distinct from a.storage_object_id or o.owner_id is distinct from a.user_id::text
    or (o.metadata->>'size')::bigint is distinct from a.size_bytes
    or o.metadata->>'mimetype' is distinct from a.content_type
    or o.updated_at > a.upload_completed_at then
    raise exception 'media_changed' using errcode = 'P0001';
  end if;
  return jsonb_build_object('bucket', a.bucket_id, 'path', a.object_path,
    'content_type', a.content_type, 'has_video', a.has_video_stream);
end;
$$;
revoke all on function public.get_transcript_media(uuid) from public, anon, authenticated, service_role;
grant execute on function public.get_transcript_media(uuid) to authenticated;
