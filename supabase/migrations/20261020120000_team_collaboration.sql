-- S15 / migration 45: opt-in collaboration. Existing ownership/RLS/RPCs stay intact.
create table private.team_control (
  singleton boolean primary key default true check (singleton),
  enabled boolean not null default false
);
insert into private.team_control(singleton) values (true);
create table private.team_users (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  expires_at timestamptz not null,
  request_minute timestamptz not null default '-infinity',
  requests integer not null default 0 check (requests >= 0)
);
create table private.team_workspaces (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references public.profiles(id) on delete cascade,
  name text not null check (char_length(name) between 1 and 80 and name=btrim(name) and name !~ '[[:cntrl:]]'),
  created_at timestamptz not null default clock_timestamp()
);
create table private.team_members (
  workspace_id uuid not null references private.team_workspaces(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  role text not null check (role in ('owner','editor','viewer')),
  primary key (workspace_id,user_id)
);
create index team_workspaces_owner on private.team_workspaces(owner_id);
create unique index team_one_owner on private.team_members(workspace_id) where role='owner';
create index team_members_user on private.team_members(user_id,workspace_id);
create table private.team_invites (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references private.team_workspaces(id) on delete cascade,
  email text not null check (email=lower(btrim(email)) and char_length(email) between 3 and 254 and email !~ '[[:cntrl:]]'),
  role text not null check (role in ('editor','viewer')),
  token_hash text not null check (token_hash ~ '^[0-9a-f]{64}$'),
  created_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz not null,
  revoked_at timestamptz,
  accepted_at timestamptz,
  accepted_by uuid references public.profiles(id) on delete set null,
  check (expires_at>created_at and expires_at<=created_at+interval '7 days')
);
create index team_invites_workspace on private.team_invites(workspace_id,created_at);
create index team_invites_recipient on private.team_invites(accepted_by);
create table private.team_transcripts (
  workspace_id uuid not null references private.team_workspaces(id) on delete cascade,
  transcript_id uuid not null,
  source_owner uuid not null,
  primary key (workspace_id,transcript_id),
  foreign key (transcript_id,source_owner) references public.transcripts(id,user_id) on delete cascade,
  foreign key (workspace_id,source_owner) references private.team_members(workspace_id,user_id) on delete cascade
);
create table private.team_comments (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null,
  transcript_id uuid not null,
  author_id uuid not null references public.profiles(id) on delete cascade,
  source_revision bigint not null check (source_revision>=0),
  segment_index integer check (segment_index>=0),
  body text not null check (char_length(body) between 1 and 2000 and body=btrim(body)),
  version integer not null default 0 check (version>=0),
  created_at timestamptz not null default clock_timestamp(),
  foreign key (workspace_id,transcript_id) references private.team_transcripts(workspace_id,transcript_id) on delete cascade
);
create index team_transcripts_source on private.team_transcripts(transcript_id,source_owner);
create index team_comments_source on private.team_comments(workspace_id,transcript_id,created_at);
create index team_comments_author on private.team_comments(author_id,created_at);
-- Application roles have no direct table privileges, including service_role.
-- Access is only through the two explicitly scoped, fail-closed RPCs below.
do $$declare t text;begin
  foreach t in array array['team_control','team_users','team_workspaces','team_members','team_invites','team_transcripts','team_comments'] loop
    execute format('alter table private.%I enable row level security',t);
    execute format('revoke all on private.%I from public,anon,authenticated,service_role',t);
    execute format('create policy no_direct_access on private.%I for all using (false) with check (false)',t);
  end loop;
end;$$;

create function private.team_account_allowed(u uuid) returns boolean
language sql stable security definer set search_path='' as $$
  select u is not null
    and exists(select 1 from private.team_users where user_id=u and expires_at>now())
    and exists(select 1 from auth.users where id=u and email_confirmed_at is not null and (banned_until is null or banned_until<now()))
    and not exists(select 1 from public.account_deletion_requests where user_id=u);
$$;
revoke all on function private.team_account_allowed(uuid) from public,anon,authenticated,service_role;
create function public.team_available() returns boolean
language sql stable security definer set search_path='' as $$
  select coalesce((select enabled from private.team_control where singleton),false)
    and private.team_account_allowed(auth.uid());
$$;
revoke all on function public.team_available() from public,anon,authenticated,service_role;
grant execute on function public.team_available() to authenticated;

-- Narrow server boundary. p_actor comes ONLY from verified session claims, never client input.
-- Every operation rechecks gates, account, membership and source access in PostgreSQL.
create function public.team_command(p_actor uuid,p_operation text,p_workspace uuid default null,p_item uuid default null,p_input jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
#variable_conflict use_column
declare w private.team_workspaces; m text; inv private.team_invites; t public.transcripts;
  c private.team_comments; label text; v_body text; mail text; role_name text; rev text; issued_at timestamptz;
  n integer; start_at integer; anchor integer; minute timestamptz:=date_trunc('minute',clock_timestamp());
  keys text[];
begin
  if not coalesce((select enabled from private.team_control where singleton),false)
    or not private.team_account_allowed(p_actor) then return jsonb_build_object('error','team_disabled'); end if;
  -- Fixed per-approved-account counter, including invalid requests (denials return, not raise).
  perform 1 from private.team_users where user_id=p_actor for update;
  if exists(select 1 from private.team_users where user_id=p_actor and request_minute=minute and requests>=60)
    then return jsonb_build_object('error','team_limit'); end if;
  update private.team_users set request_minute=minute,requests=case when request_minute=minute then requests+1 else 1 end where user_id=p_actor;
  keys:=case p_operation when 'create' then array['name'] when 'invite' then array['email','role','hours','token_hash']
    when 'accept' then array['token_hash'] when 'member' then array['role'] when 'transcript' then array['from']
    when 'comment' then array['revision','segment','body'] when 'edit_comment' then array['version','body']
    when 'workspaces' then array[]::text[] when 'workspace' then array[]::text[] when 'sources' then array[]::text[]
    when 'revoke_invite' then array[]::text[] when 'remove_member' then array[]::text[] when 'share' then array[]::text[]
    when 'unshare' then array[]::text[] when 'delete_comment' then array[]::text[] when 'archive' then array[]::text[] else null end;
  if keys is null or p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>8192 or p_input-keys<>'{}'::jsonb
    then return jsonb_build_object('error','invalid_request'); end if;
  if p_operation='workspaces' then
    return (select coalesce(jsonb_agg(jsonb_build_object('id',x.id,'name',x.name,'role',x.role) order by x.created_at),'[]'::jsonb)
      from (select w.id,w.name,w.created_at,m.role from private.team_members m join private.team_workspaces w on w.id=m.workspace_id
        where m.user_id=p_actor and private.team_account_allowed(w.owner_id) order by w.created_at limit 20) x);
  end if;
  if p_operation='sources' then
    return (select coalesce(jsonb_agg(jsonb_build_object('id',x.id,'title',x.title)),'[]'::jsonb) from
      (select t.id,a.original_filename title from public.transcripts t join public.transcription_jobs j on j.id=t.job_id and j.user_id=t.user_id
        join public.media_assets a on a.job_id=j.id and a.user_id=j.user_id where t.user_id=p_actor and j.status='COMPLETED' and j.deleted_at is null
        order by t.created_at desc limit 100) x);
  end if;
  if p_operation='create' then
    label:=p_input->>'name';
    if label is null or char_length(label) not between 1 and 80 or label<>btrim(label) or label ~ '[[:cntrl:]]'
      then return jsonb_build_object('error','invalid_request'); end if;
    if (select count(*) from private.team_workspaces where owner_id=p_actor)>=3
      or (select count(*) from private.team_members where user_id=p_actor)>=20 then return jsonb_build_object('error','team_limit'); end if;
    insert into private.team_workspaces(owner_id,name) values(p_actor,label) returning * into w;
    insert into private.team_members values(w.id,p_actor,'owner'); return jsonb_build_object('id',w.id);
  end if;
  if p_operation='accept' then
    select workspace_id into p_workspace from private.team_invites where id=p_item;
  end if;
  -- Parent lock serializes membership changes, acceptance, revocation and grants.
  select * into w from private.team_workspaces where id=p_workspace for update;
  if w.id is null or not private.team_account_allowed(w.owner_id) then return jsonb_build_object('error',case when p_operation='accept' then 'invite_unavailable' else 'not_found' end); end if;
  if p_operation='accept' then
    select * into inv from private.team_invites where id=p_item and workspace_id=w.id for update;
    select lower(btrim(email)) into mail from auth.users where id=p_actor and email_confirmed_at is not null;
    if inv.id is null or inv.email is distinct from mail or inv.revoked_at is not null or inv.accepted_at is not null
      or inv.expires_at<=clock_timestamp() or p_input->>'token_hash' is distinct from inv.token_hash
      then return jsonb_build_object('error','invite_unavailable'); end if;
    if exists(select 1 from private.team_members where workspace_id=w.id and user_id=p_actor)
      then return jsonb_build_object('error','invite_unavailable'); end if;
    if (select count(*) from private.team_members where workspace_id=w.id)>=20 or (select count(*) from private.team_members where user_id=p_actor)>=20
      then return jsonb_build_object('error','team_limit'); end if;
    insert into private.team_members values(w.id,p_actor,inv.role);
    update private.team_invites set accepted_at=clock_timestamp(),accepted_by=p_actor where id=inv.id; return jsonb_build_object('id',w.id);
  end if;
  select role into m from private.team_members where workspace_id=w.id and user_id=p_actor;
  if m is null then return jsonb_build_object('error','not_found'); end if;
  if p_operation='workspace' then
    return jsonb_build_object('id',w.id,'name',w.name,'role',m,'actor',p_actor,
      'members',(select coalesce(jsonb_agg(jsonb_build_object('id',tm.user_id,'role',tm.role,'label',case when tm.user_id=p_actor then 'You' when tm.user_id=w.owner_id then 'Workspace owner' when w.owner_id=p_actor then coalesce((select i.email from private.team_invites i where i.workspace_id=w.id and i.accepted_by=tm.user_id order by i.accepted_at desc limit 1),'Member '||left(tm.user_id::text,8)) else 'Member '||left(tm.user_id::text,8) end) order by tm.role,tm.user_id),'[]'::jsonb) from private.team_members tm where tm.workspace_id=w.id),
      'invites',case when w.owner_id=p_actor then (select coalesce(jsonb_agg(jsonb_build_object('id',id,'email',email,'role',role,'expires_at',expires_at,'expired',expires_at<=clock_timestamp(),'revoked_at',revoked_at,'accepted_at',accepted_at) order by created_at desc),'[]'::jsonb) from private.team_invites where workspace_id=w.id) else '[]'::jsonb end,
      'transcripts',(select coalesce(jsonb_agg(jsonb_build_object('id',t.id,'title',a.original_filename,'source_owner',s.source_owner)),'[]'::jsonb)
        from private.team_transcripts s join public.transcripts t on t.id=s.transcript_id and t.user_id=s.source_owner
        join public.transcription_jobs j on j.id=t.job_id and j.user_id=t.user_id join public.media_assets a on a.job_id=j.id and a.user_id=j.user_id
        where s.workspace_id=w.id and j.status='COMPLETED' and j.deleted_at is null and private.team_account_allowed(s.source_owner)));
  end if;
  if p_operation in ('invite','revoke_invite','member','remove_member','archive') then
    if w.owner_id<>p_actor then return jsonb_build_object('error','forbidden'); end if;
    if p_operation='archive' then delete from private.team_workspaces where id=w.id; return '{}'::jsonb; end if;
    if p_operation='invite' then
      mail:=p_input->>'email'; role_name:=p_input->>'role';
      if mail is null or mail<>lower(btrim(mail)) or char_length(mail) not between 3 and 254 or mail !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$'
        or role_name is null or role_name not in ('editor','viewer') or coalesce(p_input->>'hours','') not in ('24','168')
        or coalesce(p_input->>'token_hash','') !~ '^[0-9a-f]{64}$' then return jsonb_build_object('error','invalid_request'); end if;
      if (select count(*) from private.team_invites where workspace_id=w.id)>=50 then return jsonb_build_object('error','team_limit'); end if;
      issued_at:=clock_timestamp();
      insert into private.team_invites(workspace_id,email,role,token_hash,created_at,expires_at) values(w.id,mail,role_name,p_input->>'token_hash',issued_at,issued_at+make_interval(hours=>(p_input->>'hours')::integer)) returning * into inv;
      return jsonb_build_object('id',inv.id);
    end if;
    if p_operation='revoke_invite' then
      update private.team_invites set revoked_at=coalesce(revoked_at,clock_timestamp()) where id=p_item and workspace_id=w.id; return '{}'::jsonb;
    end if;
    if p_item=w.owner_id or not exists(select 1 from private.team_members where workspace_id=w.id and user_id=p_item)
      then return jsonb_build_object('error','forbidden'); end if;
    if p_operation='remove_member' then
      delete from private.team_members where workspace_id=w.id and user_id=p_item; -- contribution grants/comments cascade
    else
      role_name:=p_input->>'role'; if role_name is null or role_name not in ('editor','viewer') then return jsonb_build_object('error','invalid_request'); end if;
      update private.team_members set role=role_name where workspace_id=w.id and user_id=p_item;
    end if; return '{}'::jsonb;
  end if;
  if p_operation='share' then
    if m not in ('owner','editor') then return jsonb_build_object('error','forbidden'); end if;
    select t.* into t from public.transcripts t join public.transcription_jobs j on j.id=t.job_id and j.user_id=t.user_id
      where t.id=p_item and t.user_id=p_actor and j.status='COMPLETED' and j.deleted_at is null for update of t;
    if t.id is null then return jsonb_build_object('error','not_found'); end if;
    if (select count(*) from private.team_transcripts where workspace_id=w.id)>=50 then return jsonb_build_object('error','team_limit'); end if;
    insert into private.team_transcripts values(w.id,t.id,p_actor) on conflict do nothing; return '{}'::jsonb;
  end if;
  if p_operation='unshare' then
    delete from private.team_transcripts where workspace_id=w.id and transcript_id=p_item and (source_owner=p_actor or w.owner_id=p_actor);
    return '{}'::jsonb;
  end if;
  if p_operation in ('edit_comment','delete_comment') then
    select * into c from private.team_comments where id=p_item and workspace_id=w.id;
    if c.id is null then return jsonb_build_object('error','not_found'); end if;
    p_item:=c.transcript_id;
  end if;
  select x.* into t from private.team_transcripts s join public.transcripts x on x.id=s.transcript_id and x.user_id=s.source_owner
    join public.transcription_jobs j on j.id=x.job_id and j.user_id=x.user_id
    where s.workspace_id=w.id and s.transcript_id=p_item and j.status='COMPLETED' and j.deleted_at is null and private.team_account_allowed(s.source_owner) for update of x;
  if t.id is null then return jsonb_build_object('error','not_found'); end if;
  if p_operation='transcript' then
    if coalesce(p_input->>'from','0') !~ '^(0|[1-9][0-9]{0,6})$' then return jsonb_build_object('error','invalid_request'); end if;
    start_at:=coalesce((p_input->>'from')::integer,0);
    return jsonb_build_object('id',t.id,'title',(select original_filename from public.media_assets where job_id=t.job_id and user_id=t.user_id),
      'revision',t.revision::text,'segment_count',t.segment_count,'from',start_at,
      'segments',(select coalesce(jsonb_agg(jsonb_build_object('index',segment_index,'start_ms',start_ms,'end_ms',end_ms,'text',text) order by segment_index),'[]'::jsonb) from public.transcript_segments where transcript_id=t.id and user_id=t.user_id and segment_index>=start_at and segment_index<start_at+100),
      'comments',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'author',author_id,'revision',source_revision::text,'segment',segment_index,'body',body,'version',version,'created_at',created_at) order by created_at,id),'[]'::jsonb) from private.team_comments where workspace_id=w.id and transcript_id=t.id));
  end if;
  if m not in ('owner','editor') then return jsonb_build_object('error','forbidden'); end if;
  if p_operation='delete_comment' then
    if c.author_id<>p_actor and w.owner_id<>p_actor then return jsonb_build_object('error','forbidden'); end if;
    delete from private.team_comments where id=c.id; return '{}'::jsonb;
  end if;
  v_body:=p_input->>'body';
  if v_body is null or char_length(v_body) not between 1 and 2000 or v_body<>btrim(v_body) then return jsonb_build_object('error','invalid_request'); end if;
  if p_operation='edit_comment' then
    if c.author_id<>p_actor then return jsonb_build_object('error','forbidden'); end if;
    if coalesce(p_input->>'version','') !~ '^(0|[1-9][0-9]{0,8})$' then return jsonb_build_object('error','invalid_request'); end if;
    if c.version<>(p_input->>'version')::integer then return jsonb_build_object('error','comment_conflict'); end if;
    update private.team_comments set body=v_body,version=version+1 where id=c.id; return '{}'::jsonb;
  end if;
  if p_operation<>'comment' then return jsonb_build_object('error','invalid_request'); end if;
  rev:=p_input->>'revision';
  if rev is null or rev !~ '^(0|[1-9][0-9]{0,18})$' or length(rev)=19 and rev>'9223372036854775807' then return jsonb_build_object('error','invalid_request'); end if;
  if t.revision<>rev::bigint then return jsonb_build_object('error','revision_conflict'); end if;
  if p_input->>'segment' is not null then
    if p_input->>'segment' !~ '^(0|[1-9][0-9]{0,6})$' then return jsonb_build_object('error','invalid_request'); end if;
    anchor:=(p_input->>'segment')::integer;
    if not exists(select 1 from public.transcript_segments where transcript_id=t.id and user_id=t.user_id and segment_index=anchor) then return jsonb_build_object('error','invalid_request'); end if;
  end if;
  if (select count(*) from private.team_comments where workspace_id=w.id and transcript_id=t.id)>=200
    or (select count(*) from private.team_comments where workspace_id=w.id)>=1000
    or (select count(*) from private.team_comments where author_id=p_actor and created_at>clock_timestamp()-interval '1 day')>=200 then return jsonb_build_object('error','team_limit'); end if;
  insert into private.team_comments(workspace_id,transcript_id,author_id,source_revision,segment_index,body) values(w.id,t.id,p_actor,t.revision,anchor,v_body);
  return '{}'::jsonb;
end;
$$;
revoke all on function public.team_command(uuid,text,uuid,uuid,jsonb) from public,anon,authenticated,service_role;
grant execute on function public.team_command(uuid,text,uuid,uuid,jsonb) to service_role;
