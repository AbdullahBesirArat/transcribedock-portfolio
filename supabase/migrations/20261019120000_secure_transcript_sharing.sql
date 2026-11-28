-- S14 / migration 44. Additive, no backfill, no activation or provider changes.
create table private.sharing_control (
  singleton boolean primary key default true check (singleton),
  enabled boolean not null default false,
  request_minute timestamptz not null default '-infinity',
  requests integer not null default 0 check (requests >= 0)
);
insert into private.sharing_control(singleton) values (true);
create table private.sharing_users (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  expires_at timestamptz not null
);
create table public.transcript_shares (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  transcript_id uuid not null,
  source_revision bigint not null check (source_revision >= 0),
  token_hash text not null check (token_hash ~ '^[0-9a-f]{64}$'),
  label text not null check (char_length(label) <= 80 and label = btrim(label) and label !~ '[[:cntrl:]]'),
  snapshot jsonb not null check (jsonb_typeof(snapshot) = 'object' and octet_length(snapshot::text) <= 1048576),
  created_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz not null,
  revoked_at timestamptz,
  request_minute timestamptz not null default '-infinity',
  requests integer not null default 0 check (requests >= 0),
  foreign key (transcript_id,user_id) references public.transcripts(id,user_id) on delete cascade,
  check (expires_at > created_at and expires_at <= created_at + interval '30 days')
);
create index transcript_shares_owner_created on public.transcript_shares(user_id,created_at desc);
create index transcript_shares_source on public.transcript_shares(transcript_id,user_id);
alter table private.sharing_control enable row level security;
alter table private.sharing_users enable row level security;
alter table public.transcript_shares enable row level security;
revoke all on private.sharing_control, private.sharing_users, public.transcript_shares from public, anon, authenticated, service_role;
create policy shares_no_direct_access on public.transcript_shares for all using (false) with check (false);
create policy sharing_control_no_direct_access on private.sharing_control for all using (false) with check (false);
create policy sharing_users_no_direct_access on private.sharing_users for all using (false) with check (false);

create function public.sharing_available() returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((select enabled from private.sharing_control where singleton),false)
    and public.account_is_active()
    and exists (select 1 from private.sharing_users where user_id=auth.uid() and expires_at>now());
$$;
revoke all on function public.sharing_available() from public,anon,authenticated,service_role;
grant execute on function public.sharing_available() to authenticated;

create function public.create_transcript_share(p_owner_user_id uuid,p_transcript_id uuid,p_expected_revision text,p_token_hash text,p_label text,p_expiry_hours integer)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare u uuid := p_owner_user_id; t public.transcripts; j public.transcription_jobs;
  s public.transcript_shares; content jsonb; stamp timestamptz; n integer;
begin
  if u is null then raise exception 'not_authenticated'; end if;
  -- Serialize all admissions for this owner, including different transcripts.
  perform 1 from public.profiles where id=u for update;
  if not coalesce((select enabled from private.sharing_control where singleton),false)
    or not exists(select 1 from public.profiles where id=u)
    or exists(select 1 from public.account_deletion_requests where user_id=u)
    or not exists(select 1 from private.sharing_users where user_id=u and expires_at>clock_timestamp())
    then raise exception 'sharing_disabled'; end if;
  if p_expected_revision is null or p_expected_revision !~ '^(0|[1-9][0-9]{0,18})$'
    or p_token_hash is null or p_token_hash !~ '^[0-9a-f]{64}$'
    or p_label is null or char_length(p_label)>80 or p_label<>btrim(p_label) or p_label ~ '[[:cntrl:]]'
    or p_expiry_hours is null or p_expiry_hours not in (24,168,720) then raise exception 'invalid_request'; end if;
  select * into t from public.transcripts where id=p_transcript_id and user_id=u for update;
  if t.id is null then raise exception 'not_found'; end if;
  select * into j from public.transcription_jobs where id=t.job_id and user_id=u;
  if j.id is null or j.deleted_at is not null or j.status<>'COMPLETED' then raise exception 'not_found'; end if;
  if t.revision::text<>p_expected_revision then raise exception 'revision_conflict'; end if;
  stamp := clock_timestamp();
  if (select count(*) from public.transcript_shares where user_id=u and created_at>stamp-interval '1 day')>=20
    or (select count(*) from public.transcript_shares where user_id=u)>=100
    or (select count(*) from public.transcript_shares where user_id=u and revoked_at is null and expires_at>stamp)>=25
    or (select count(*) from public.transcript_shares where transcript_id=t.id and user_id=u and revoked_at is null and expires_at>stamp)>=5
    then raise exception 'sharing_limit'; end if;
  if t.segment_count not between 1 and 5000
    or (select coalesce(sum(octet_length(x.text)),0) from public.transcript_segments x where x.transcript_id=t.id and x.user_id=u)>1048576
    then raise exception 'source_too_large'; end if;
  select count(*),jsonb_build_object(
    'title',coalesce((select a.original_filename from public.media_assets a where a.job_id=j.id and a.user_id=u),'Transcript'),
    'segments',jsonb_agg(jsonb_build_object('start_ms',x.start_ms,'end_ms',x.end_ms,'text',x.text) order by x.segment_index))
    into n,content from public.transcript_segments x where x.transcript_id=t.id and x.user_id=u;
  if n<>t.segment_count or octet_length(content::text)>1048576 then raise exception 'source_too_large'; end if;
  insert into public.transcript_shares(user_id,transcript_id,source_revision,token_hash,label,snapshot,created_at,expires_at)
    values(u,t.id,t.revision,p_token_hash,p_label,content,stamp,stamp+make_interval(hours=>p_expiry_hours)) returning * into s;
  return jsonb_build_object('id',s.id,'created_at',s.created_at,'expires_at',s.expires_at);
end;
$$;
-- Only the gated web server supplies p_owner_user_id, from verified claims.
-- Authenticated users cannot bypass the web gate by calling PostgREST directly.
revoke all on function public.create_transcript_share(uuid,uuid,text,text,text,integer) from public,anon,authenticated,service_role;
grant execute on function public.create_transcript_share(uuid,uuid,text,text,text,integer) to service_role;

create function public.list_transcript_shares(p_transcript_id uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if not public.account_is_active() or not exists (
    select 1 from public.transcripts t join public.transcription_jobs j on j.id=t.job_id
    where t.id=p_transcript_id and t.user_id=auth.uid() and j.deleted_at is null
  ) then raise exception 'not_found'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('id',s.id,'label',s.label,
    'created_at',s.created_at,'expires_at',s.expires_at,'revoked_at',s.revoked_at,
    'older_revision',s.source_revision<>t.revision) order by s.created_at desc),'[]'::jsonb)
    from public.transcript_shares s join public.transcripts t on t.id=s.transcript_id and t.user_id=s.user_id
    where s.transcript_id=p_transcript_id and s.user_id=auth.uid());
end;
$$;
revoke all on function public.list_transcript_shares(uuid) from public,anon,authenticated,service_role;
grant execute on function public.list_transcript_shares(uuid) to authenticated;

create function public.revoke_transcript_share(p_share_id uuid) returns boolean
language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  -- Idempotent, owner scoped, deliberately available while gates are OFF.
  update public.transcript_shares set revoked_at=coalesce(revoked_at,clock_timestamp())
    where id=p_share_id and user_id=auth.uid();
  return true;
end;
$$;
revoke all on function public.revoke_transcript_share(uuid) from public,anon,authenticated,service_role;
grant execute on function public.revoke_transcript_share(uuid) to authenticated;

-- The public shell also consumes the fixed global budget. No caller-selected
-- subject keys and no recipient identifiers are retained.
create function public.sharing_page_allowed() returns boolean
language plpgsql security definer set search_path = '' as $$
declare c private.sharing_control; minute timestamptz := date_trunc('minute',clock_timestamp());
begin
  select * into c from private.sharing_control where singleton for update;
  if not coalesce(c.enabled,false) or (c.request_minute=minute and c.requests>=600) then return false; end if;
  update private.sharing_control set request_minute=minute,
    requests=case when request_minute=minute then requests+1 else 1 end where singleton;
  return true;
end;
$$;
revoke all on function public.sharing_page_allowed() from public,anon,authenticated,service_role;
grant execute on function public.sharing_page_allowed() to service_role;

-- Verifier transport is server-only: NEVER grant this RPC to anon/authenticated.
create function public.resolve_transcript_share(p_share_id uuid,p_token_hash text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare s public.transcript_shares; control private.sharing_control;
  minute timestamptz := date_trunc('minute',clock_timestamp());
begin
  select * into control from private.sharing_control where singleton for update;
  if not coalesce(control.enabled,false) then return null; end if;
  if control.request_minute=minute and control.requests>=600 then return null; end if;
  update private.sharing_control set request_minute=minute,
    requests=case when request_minute=minute then requests+1 else 1 end where singleton;
  select * into s from public.transcript_shares where id=p_share_id for update;
  if s.id is null then return null; end if;
  if s.request_minute=minute and s.requests>=60 then return null; end if;
  update public.transcript_shares set request_minute=minute,
    requests=case when request_minute=minute then requests+1 else 1 end where id=s.id;
  if p_token_hash is null or p_token_hash !~ '^[0-9a-f]{64}$' or s.token_hash<>p_token_hash
    or s.revoked_at is not null or s.expires_at<=clock_timestamp()
    or not exists(select 1 from private.sharing_users where user_id=s.user_id and expires_at>clock_timestamp())
    or not exists(select 1 from public.profiles where id=s.user_id)
    or exists(select 1 from public.account_deletion_requests where user_id=s.user_id)
    or not exists(select 1 from public.transcripts t join public.transcription_jobs j on j.id=t.job_id and j.user_id=t.user_id
      where t.id=s.transcript_id and t.user_id=s.user_id and j.deleted_at is null and j.status='COMPLETED')
    then return null; end if;
  return s.snapshot||jsonb_build_object('expires_at',s.expires_at);
end;
$$;
revoke all on function public.resolve_transcript_share(uuid,text) from public,anon,authenticated,service_role;
grant execute on function public.resolve_transcript_share(uuid,text) to service_role;
