-- User deletion preserves immutable execution ledgers and the source cleanup
-- reservation. Installation does not delete or rewrite existing user content.
alter table public.transcription_jobs add column deleted_at timestamptz;

create policy jobs_hide_deleted on public.transcription_jobs
  as restrictive for select to authenticated using (deleted_at is null);
create policy media_hide_deleted on public.media_assets
  as restrictive for select to authenticated using (
    exists (select 1 from public.transcription_jobs j where j.id = job_id and j.user_id = auth.uid())
  );
create policy events_hide_deleted on public.job_events
  as restrictive for select to authenticated using (
    exists (select 1 from public.transcription_jobs j where j.id = job_id and j.user_id = auth.uid())
  );
create policy attempts_hide_deleted on public.job_attempts
  as restrictive for select to authenticated using (
    exists (select 1 from public.transcription_jobs j where j.id = job_id and j.user_id = auth.uid())
  );
create policy user_media_hide_deleted on storage.objects
  as restrictive for select to authenticated using (
    bucket_id <> 'user-media' or exists (
      select 1 from public.media_assets a where a.bucket_id = objects.bucket_id
        and a.object_path = objects.name and a.user_id = auth.uid()
    )
  );

create function public.delete_terminal_job(p_job_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare j public.transcription_jobs;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  select * into j from public.transcription_jobs
    where id = p_job_id and user_id = auth.uid() for update;
  -- Missing and foreign identifiers are indistinguishable and replay is safe.
  if j.id is null or j.deleted_at is not null then
    return jsonb_build_object('deleted', true);
  end if;
  if j.status not in ('COMPLETED', 'FAILED') then
    raise exception 'job_not_terminal';
  end if;
  update public.transcription_jobs set deleted_at = now() where id = j.id;
  delete from public.transcripts where job_id = j.id and user_id = auth.uid();
  update public.media_assets set retention_due_at = now()
    where job_id = j.id and user_id = auth.uid() and media_deleted_at is null;
  return jsonb_build_object('deleted', true);
end;
$$;
revoke all on function public.delete_terminal_job(uuid) from public, anon, authenticated, service_role;
grant execute on function public.delete_terminal_job(uuid) to authenticated;

-- Bound source rows BEFORE aggregation. The old aggregate-level LIMIT always
-- limited one aggregate row and could return an unbounded cleanup batch.
create or replace function public.list_deletable_media(p_limit integer default 100)
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'media_asset_id', q.id, 'job_id', q.job_id,
    'bucket_id', q.bucket_id, 'object_path', q.object_path, 'reason', q.reason)
    order by q.retention_due_at, q.id), '[]'::jsonb)
  from (
    select a.*, case when j.deleted_at is not null then 'USER_REQUEST'
      when j.status = 'COMPLETED' then 'RETENTION' else 'JOB_FAILED' end as reason
    from public.media_assets a join public.transcription_jobs j on j.id = a.job_id
    where a.media_deleted_at is null and a.retention_due_at <= now()
      and j.status in ('COMPLETED', 'FAILED')
    order by a.retention_due_at, a.id
    limit least(greatest(coalesce(p_limit, 100), 1), 1000)
  ) q;
$$;
revoke all on function public.list_deletable_media(integer) from public, anon, authenticated;
grant execute on function public.list_deletable_media(integer) to service_role;
