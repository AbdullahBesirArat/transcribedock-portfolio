-- S04 additive organization. Jobs remain the existing library identity.
-- Same non-control whitespace set as JavaScript trim; raw controls are rejected.
create function private.library_name(p_name text) returns text
language sql immutable set search_path='' as $$
  select btrim(p_name,U&' \00A0\1680\2000\2001\2002\2003\2004\2005\2006\2007\2008\2009\200A\2028\2029\202F\205F\3000\FEFF');
$$;
revoke all on function private.library_name(text) from public, anon, authenticated;
grant execute on function private.library_name(text) to service_role;
create table public.library_folders (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  name text not null check (char_length(name) between 1 and 80 and name = private.library_name(name) and name !~ '[[:cntrl:]]' and name !~ U&'[\0080-\009F]'),
  normalized_name text generated always as (lower(private.library_name(name))) stored,
  created_at timestamptz not null default now(),
  unique(id,user_id), unique(user_id,normalized_name)
);
create table public.library_tags (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  name text not null check (char_length(name) between 1 and 40 and name = private.library_name(name) and name !~ '[[:cntrl:]]' and name !~ U&'[\0080-\009F]'),
  normalized_name text generated always as (lower(private.library_name(name))) stored,
  color text not null default 'gray' check (color in ('gray','blue','green','amber','red','purple')),
  created_at timestamptz not null default now(),
  unique(id,user_id), unique(user_id,normalized_name)
);
create table public.job_folders (
  job_id uuid primary key, user_id uuid not null, folder_id uuid not null,
  foreign key(job_id,user_id) references public.transcription_jobs(id,user_id) on delete cascade,
  foreign key(folder_id,user_id) references public.library_folders(id,user_id) on delete cascade
);
create table public.job_tags (
  job_id uuid not null, user_id uuid not null, tag_id uuid not null,
  primary key(job_id,tag_id),
  foreign key(job_id,user_id) references public.transcription_jobs(id,user_id) on delete cascade,
  foreign key(tag_id,user_id) references public.library_tags(id,user_id) on delete cascade
);
create index job_folders_owner_folder_idx on public.job_folders(user_id,folder_id,job_id);
create index job_tags_owner_tag_idx on public.job_tags(user_id,tag_id,job_id);
alter table public.library_folders enable row level security;
alter table public.library_tags enable row level security;
alter table public.job_folders enable row level security;
alter table public.job_tags enable row level security;
revoke all on public.library_folders, public.library_tags, public.job_folders, public.job_tags from public, anon, authenticated, service_role;
grant select on public.library_folders, public.library_tags, public.job_folders, public.job_tags to authenticated;
grant all on public.library_folders, public.library_tags, public.job_folders, public.job_tags to service_role;
create policy folders_read_own on public.library_folders for select to authenticated
  using (user_id=(select auth.uid()) and (select public.account_is_active()));
create policy tags_read_own on public.library_tags for select to authenticated
  using (user_id=(select auth.uid()) and (select public.account_is_active()));
create policy job_folders_read_own on public.job_folders for select to authenticated
  using (user_id=(select auth.uid()) and (select public.account_is_active())
    and exists(select 1 from public.transcription_jobs j where j.id=job_id and j.user_id=auth.uid()));
create policy job_tags_read_own on public.job_tags for select to authenticated
  using (user_id=(select auth.uid()) and (select public.account_is_active())
    and exists(select 1 from public.transcription_jobs j where j.id=job_id and j.user_id=auth.uid()));

-- Profile-first lock composes with S02's account deletion inventory, and
-- serializes per-owner duplicate/cap/delete-assignment races without a new lock service.
create function private.lock_library_owner() returns uuid
language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid();
begin
  if u is null then raise exception 'not_authenticated'; end if;
  perform 1 from public.profiles where id=u for update;
  if not found or not public.account_is_active() then raise exception 'account_deleting'; end if;
  return u;
end;
$$;
revoke all on function private.lock_library_owner() from public, anon, authenticated, service_role;

create function public.manage_library_label(p_kind text,p_action text,p_id uuid,p_name text,p_color text)
returns uuid language plpgsql security definer set search_path='' as $$
declare u uuid:=private.lock_library_owner(); result uuid; n text:=private.library_name(p_name);
begin
  if p_kind is null or p_kind not in ('folder','tag') or p_action is null or p_action not in ('create','rename','delete')
    or (p_action='create' and p_id is not null) or (p_action<>'create' and p_id is null) then
    raise exception 'invalid_request';
  end if;
  if p_action<>'delete' and (n is null or char_length(n) not between 1 and case when p_kind='folder' then 80 else 40 end
    or p_name ~ '[[:cntrl:]]' or p_name ~ U&'[\0080-\009F]') then raise exception 'invalid_name'; end if;
  if p_kind='tag' and p_action<>'delete' and (p_color is null or p_color not in ('gray','blue','green','amber','red','purple')) then
    raise exception 'invalid_color';
  end if;
  if p_kind='folder' then
    if p_action='create' then
      if (select count(*) from public.library_folders where user_id=u)>=200 then raise exception 'label_limit'; end if;
      insert into public.library_folders(user_id,name) values(u,n) returning id into result;
    elsif p_action='rename' then
      update public.library_folders set name=n where id=p_id and user_id=u returning id into result;
    else
      delete from public.library_folders where id=p_id and user_id=u returning id into result;
    end if;
  else
    if p_action='create' then
      if (select count(*) from public.library_tags where user_id=u)>=200 then raise exception 'label_limit'; end if;
      insert into public.library_tags(user_id,name,color) values(u,n,p_color) returning id into result;
    elsif p_action='rename' then
      update public.library_tags set name=n,color=p_color where id=p_id and user_id=u returning id into result;
    else
      delete from public.library_tags where id=p_id and user_id=u returning id into result;
    end if;
  end if;
  if result is null then raise exception 'not_found'; end if;
  return result;
end;
$$;
revoke all on function public.manage_library_label(text,text,uuid,text,text) from public, anon, authenticated, service_role;
grant execute on function public.manage_library_label(text,text,uuid,text,text) to authenticated;

create function public.organize_library_item(p_job_id uuid,p_operation text,p_folder_id uuid,p_tag_id uuid)
returns void language plpgsql security definer set search_path='' as $$
declare u uuid:=private.lock_library_owner();
begin
  if p_operation is null or p_operation not in ('move','attach','detach')
    or (p_operation='move' and p_tag_id is not null)
    or (p_operation<>'move' and (p_tag_id is null or p_folder_id is not null)) then raise exception 'invalid_request'; end if;
  perform 1 from public.transcription_jobs where id=p_job_id and user_id=u and deleted_at is null for update;
  if not found then raise exception 'not_found'; end if;
  if p_operation='move' then
    if p_folder_id is null then
      delete from public.job_folders where job_id=p_job_id and user_id=u;
    else
      perform 1 from public.library_folders where id=p_folder_id and user_id=u;
      if not found then raise exception 'not_found'; end if;
      insert into public.job_folders(job_id,user_id,folder_id) values(p_job_id,u,p_folder_id)
        on conflict(job_id) do update set folder_id=excluded.folder_id;
    end if;
  else
    perform 1 from public.library_tags where id=p_tag_id and user_id=u;
    if not found then raise exception 'not_found'; end if;
    if p_operation='detach' then
      delete from public.job_tags where job_id=p_job_id and tag_id=p_tag_id and user_id=u;
    elsif not exists(select 1 from public.job_tags where job_id=p_job_id and tag_id=p_tag_id) then
      if (select count(*) from public.job_tags where job_id=p_job_id)>=20 then raise exception 'tag_limit'; end if;
      insert into public.job_tags(job_id,user_id,tag_id) values(p_job_id,u,p_tag_id);
    end if;
  end if;
end;
$$;
revoke all on function public.organize_library_item(uuid,text,uuid,uuid) from public, anon, authenticated, service_role;
grant execute on function public.organize_library_item(uuid,text,uuid,uuid) to authenticated;

create function private.clean_deleted_job_organization() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  delete from public.job_folders where job_id=new.id;
  delete from public.job_tags where job_id=new.id;
  return new;
end;
$$;
revoke all on function private.clean_deleted_job_organization() from public, anon, authenticated, service_role;
create trigger clean_deleted_job_organization after update of deleted_at on public.transcription_jobs
  for each row when(old.deleted_at is null and new.deleted_at is not null)
  execute function private.clean_deleted_job_organization();

create function public.read_library_organization() returns jsonb
language plpgsql stable security invoker set search_path='' as $$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  return jsonb_build_object(
    'folders',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name) order by normalized_name,id)
      from public.library_folders where user_id=auth.uid()),'[]'::jsonb),
    'tags',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name,'color',color) order by normalized_name,id)
      from public.library_tags where user_id=auth.uid()),'[]'::jsonb));
end;
$$;
revoke all on function public.read_library_organization() from public, anon, authenticated, service_role;
grant execute on function public.read_library_organization() to authenticated;

-- Required extra arguments keep PostgREST's old four-argument call unambiguous.
-- The existing S03 function and grants are intentionally untouched.
create function public.read_dashboard(p_search text,p_status text,p_sort text,p_page integer,
  p_folder uuid,p_tag uuid,p_unfiled boolean)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare result jsonb;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if p_search is null or char_length(p_search)>200
    or p_status is null or p_status not in ('','active','COMPLETED','FAILED','UPLOADING','FAILED_RETRYABLE')
    or p_sort is null or p_sort not in ('newest','oldest','longest','shortest')
    or p_page is null or p_page not between 1 and 100000
    or p_unfiled is null or (p_unfiled and p_folder is not null) then raise exception 'invalid_request'; end if;
  with owned as materialized (
    select j.id,j.status,j.failure_code,j.created_at,j.updated_at,a.original_filename,a.duration_ms,t.provider,t.language,
      t.id as transcript_id,f.folder_id
    from public.transcription_jobs j
    left join public.media_assets a on a.job_id=j.id and a.user_id=j.user_id
    left join public.transcripts t on t.job_id=j.id and t.user_id=j.user_id
    left join public.job_folders f on f.job_id=j.id and f.user_id=j.user_id
    where j.user_id=auth.uid()
  ), matched as materialized (
    select o.* from owned o where
      (p_status='' or o.status::text=p_status or (p_status='active' and o.status not in ('COMPLETED','FAILED','CREATED','UPLOADING')))
      and (p_folder is null or o.folder_id=p_folder)
      and (not p_unfiled or o.folder_id is null)
      and (p_tag is null or exists(select 1 from public.job_tags jt where jt.job_id=o.id and jt.user_id=auth.uid() and jt.tag_id=p_tag))
      and (p_search='' or strpos(lower(coalesce(o.original_filename,'')),lower(p_search))>0
        or exists(select 1 from public.transcript_segments s where s.transcript_id=o.transcript_id and s.user_id=auth.uid()
          and strpos(lower(s.text),lower(p_search))>0))
  ), page as materialized (
    select * from matched order by
      case when p_sort='newest' then created_at end desc,
      case when p_sort='oldest' then created_at end asc,
      case when p_sort='longest' then duration_ms end desc nulls last,
      case when p_sort='shortest' then duration_ms end asc nulls last,
      created_at desc,id asc limit 25 offset((p_page-1)*25)
  ), enriched as (
    select p.id,p.status,p.failure_code,p.created_at,p.updated_at,p.original_filename,p.duration_ms,p.provider,p.language,
      case when f.id is null then null else jsonb_build_object('id',f.id,'name',f.name) end as folder,
      coalesce((select jsonb_agg(jsonb_build_object('id',t.id,'name',t.name,'color',t.color) order by t.normalized_name,t.id)
        from public.job_tags jt join public.library_tags t on t.id=jt.tag_id and t.user_id=jt.user_id
        where jt.job_id=p.id and jt.user_id=auth.uid()),'[]'::jsonb) as tags,
      hit.segment_index as match_segment,hit.start_ms as match_start_ms,hit.snippet as match_snippet
    from page p left join public.library_folders f on f.id=p.folder_id and f.user_id=auth.uid()
    left join lateral (
      select s.segment_index,s.start_ms,substring(s.text from greatest(1,strpos(lower(s.text),lower(p_search))-60) for 240) as snippet
      from public.transcript_segments s where p_search<>'' and s.transcript_id=p.transcript_id and s.user_id=auth.uid()
        and strpos(lower(s.text),lower(p_search))>0 order by s.segment_index limit 1
    ) hit on true
  )
  select jsonb_build_object(
    'rows',coalesce((select jsonb_agg(to_jsonb(e) order by
      case when p_sort='newest' then e.created_at end desc,
      case when p_sort='oldest' then e.created_at end asc,
      case when p_sort='longest' then e.duration_ms end desc nulls last,
      case when p_sort='shortest' then e.duration_ms end asc nulls last,
      e.created_at desc,e.id asc) from enriched e),'[]'::jsonb),
    'matched',(select count(*) from matched),'total',(select count(*) from owned),
    'completed',(select count(*) from owned where status='COMPLETED'),
    'active',(select count(*) from owned where status not in ('COMPLETED','FAILED','CREATED','UPLOADING')),
    'attention',(select count(*) from owned where status in ('FAILED','UPLOADING')),
    'state_key',(select coalesce(md5(string_agg(id::text||status::text||updated_at::text,',' order by id)),'')
      from owned where status not in ('COMPLETED','FAILED','CREATED','UPLOADING'))
  ) into result;
  return result;
end;
$$;
revoke all on function public.read_dashboard(text,text,text,integer,uuid,uuid,boolean) from public, anon, authenticated, service_role;
grant execute on function public.read_dashboard(text,text,text,integer,uuid,uuid,boolean) to authenticated;
