-- Fixed minute window, 60 media URL requests per user.
create table private.media_access_limits (
  user_id uuid primary key references auth.users(id) on delete cascade,
  window_start timestamptz not null,
  requests integer not null check (requests between 1 and 60)
);
alter table private.media_access_limits enable row level security;
revoke all on private.media_access_limits from public, anon, authenticated, service_role;

create function public.consume_media_access(p_job_id uuid) returns boolean
language plpgsql security definer set search_path = '' as $$
declare
  v_user uuid := auth.uid();
  v_count integer;
  v_window timestamptz := date_trunc('minute', statement_timestamp());
begin
  if v_user is null then raise exception 'not_authenticated' using errcode = 'P0001'; end if;
  if not exists(select from public.transcripts where job_id = p_job_id and user_id = v_user) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  insert into private.media_access_limits as l(user_id, window_start, requests)
    values(v_user, v_window, 1)
    on conflict(user_id) do update set window_start = v_window,
      requests = case when l.window_start = v_window then l.requests + 1 else 1 end
    where l.window_start < v_window or (l.window_start = v_window and l.requests < 60)
    returning requests into v_count;
  return v_count is not null;
end;
$$;
revoke all on function public.consume_media_access(uuid) from public, anon, authenticated, service_role;
grant execute on function public.consume_media_access(uuid) to authenticated;
