-- Fixed minute window, 10 attempts/user. One reusable private row, no export content.
create table private.transcript_export_limits (
  user_id uuid primary key references auth.users(id) on delete cascade,
  window_start timestamptz not null,
  requests integer not null check (requests between 1 and 10)
);
alter table private.transcript_export_limits enable row level security;
revoke all on private.transcript_export_limits from public, anon, authenticated, service_role;
create function public.consume_transcript_export(p_job_id uuid) returns boolean
language plpgsql security definer set search_path = '' as $$
declare v_count integer; v_window timestamptz := date_trunc('minute', clock_timestamp());
begin
  if auth.uid() is null then raise exception 'not_authenticated' using errcode = 'P0001'; end if;
  if not exists(select 1 from public.transcripts where job_id = p_job_id and user_id = auth.uid()) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  insert into private.transcript_export_limits as l(user_id, window_start, requests)
    values(auth.uid(), v_window, 1)
    on conflict(user_id) do update set window_start = v_window,
      requests = case when l.window_start = v_window then l.requests + 1 else 1 end
    where l.window_start <> v_window or l.requests < 10
    returning requests into v_count;
  return v_count is not null;
end;
$$;
revoke all on function public.consume_transcript_export(uuid) from public, anon, authenticated, service_role;
grant execute on function public.consume_transcript_export(uuid) to authenticated;
