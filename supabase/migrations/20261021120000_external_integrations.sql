-- S16 / 46. Additive, empty and OFF. Canonical transcript permissions are unchanged.
create table private.integration_control(singleton boolean primary key default true check(singleton),enabled boolean not null default false);
insert into private.integration_control(singleton) values(true);
create table private.integration_users(user_id uuid primary key references public.profiles(id) on delete cascade,expires_at timestamptz not null,minute timestamptz not null default '-infinity',requests integer not null default 0);
create table private.integration_connections(
 id uuid primary key, user_id uuid not null references public.profiles(id) on delete cascade,
 provider text not null check(provider in ('google_drive','notion')), target uuid,
 credential text, state text not null check(state in ('active','revoked','reconnect')),
 created_at timestamptz not null default clock_timestamp(),unique(user_id,provider),
 check(credential is null or (length(credential) between 40 and 16384 and credential ~ '^v1\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$')),
 check((provider='notion' and target is not null) or (provider='google_drive' and target is null)),
 check(state<>'active' or credential is not null)
);
create table private.integration_oauth(
 state_hash text primary key check(state_hash ~ '^[a-f0-9]{64}$'),
 user_id uuid not null references public.profiles(id) on delete cascade,
 expires_at timestamptz not null default clock_timestamp()+interval '10 minutes',consumed_at timestamptz
);
create index integration_oauth_user on private.integration_oauth(user_id);
create table private.integration_exports(
 id uuid primary key,user_id uuid not null references public.profiles(id) on delete cascade,
 connection_id uuid not null references private.integration_connections(id) on delete cascade,
 transcript_id uuid not null, revision bigint not null,
 state text not null check(state in ('queued','sending','succeeded','rejected','unknown','cancelled')),
 error text check(error in ('auth','permission','rate_limit','invalid','provider_unavailable','revision_conflict','disconnected')),
 remote_id text check(length(remote_id)<=128),created_at timestamptz not null default clock_timestamp(),started_at timestamptz,
 retry_at timestamptz,attempts integer not null default 0 check(attempts between 0 and 3),
 consent_version text not null check(consent_version='transcript-text-v1'),
 foreign key(transcript_id,user_id) references public.transcripts(id,user_id) on delete cascade
);
create index integration_exports_user on private.integration_exports(user_id,created_at);
create index integration_exports_connection on private.integration_exports(connection_id,state);
do $$declare t text;begin
 foreach t in array array['integration_control','integration_users','integration_connections','integration_oauth','integration_exports'] loop
 execute format('alter table private.%I enable row level security',t);
 execute format('revoke all on private.%I from public,anon,authenticated,service_role',t);
 execute format('create policy no_direct_access on private.%I for all using(false) with check(false)',t);
 end loop;
end;$$;
create function private.integration_account_allowed(u uuid) returns boolean
language sql stable security definer set search_path='' as $$
 select coalesce((select enabled from private.integration_control where singleton),false)
 and exists(select 1 from private.integration_users where user_id=u and expires_at>now())
 and exists(select 1 from auth.users where id=u and email_confirmed_at is not null and (banned_until is null or banned_until<now()))
 and not exists(select 1 from public.account_deletion_requests where user_id=u);
$$;
revoke all on function private.integration_account_allowed(uuid) from public,anon,authenticated,service_role;
create function public.integrations_available() returns boolean
language sql stable security definer set search_path='' as $$select private.integration_account_allowed(auth.uid());$$;
revoke all on function public.integrations_available() from public,anon,authenticated,service_role;
grant execute on function public.integrations_available() to authenticated;

-- Only the server may call this boundary; p_actor is derived from verified session claims.
-- Never return internal credentials/dispatch payloads from a browser-facing action.
create function public.integration_command(p_actor uuid,p_operation text,p_item uuid default null,p_input jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
#variable_conflict use_column
declare c private.integration_connections; e private.integration_exports; t public.transcripts;
 keys text[]; v_provider text; v_credential text; v_target uuid; v_text text; v_title text;
 v_revision text; v_minute timestamptz:=date_trunc('minute',clock_timestamp());
begin
 if not private.integration_account_allowed(p_actor) then return jsonb_build_object('error','integration_disabled');end if;
 perform 1 from private.integration_users where user_id=p_actor for update;
 if exists(select 1 from private.integration_users where user_id=p_actor and minute=v_minute and requests>=60) then return jsonb_build_object('error','rate_limit');end if;
 update private.integration_users set minute=v_minute,requests=case when minute=v_minute then requests+1 else 1 end where user_id=p_actor;
 keys:=case p_operation when 'list' then array[]::text[] when 'sources' then array[]::text[]
 when 'oauth_start' then array['hash'] when 'oauth_consume' then array['hash']
 when 'connect' then array['provider','credential','target'] when 'disconnect' then array[]::text[]
 when 'prepare' then array['connection','transcript','revision','consent'] when 'claim' then array[]::text[]
 when 'credential' then array['credential'] when 'finish' then array['state','error','remote_id','retry_after']
 when 'retry' then array[]::text[] else null end;
 if keys is null or p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>20000 or p_input-keys<>'{}'::jsonb then return jsonb_build_object('error','invalid_request');end if;
 if p_operation='list' then
  update private.integration_exports set state='unknown',error='provider_unavailable' where user_id=p_actor and state='sending' and started_at<clock_timestamp()-interval '1 minute';
  return jsonb_build_object('connections',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'provider',provider,'state',state,'target',target) order by provider),'[]'::jsonb) from private.integration_connections where user_id=p_actor),
   'exports',(select coalesce(jsonb_agg(x.row order by x.created_at desc),'[]'::jsonb) from (select created_at,jsonb_build_object('id',id,'connection',connection_id,'transcript',transcript_id,'revision',revision::text,'state',state,'error',error,'created_at',created_at,'retry_at',retry_at,'attempts',attempts) row from private.integration_exports where user_id=p_actor order by created_at desc limit 30) x));
 end if;
 if p_operation='sources' then
  return (select coalesce(jsonb_agg(jsonb_build_object('id',id,'revision',revision::text,'title',title) order by created_at desc),'[]'::jsonb) from
   (select t.id,t.revision,t.created_at,a.original_filename title from public.transcripts t join public.transcription_jobs j on j.id=t.job_id and j.user_id=t.user_id join public.media_assets a on a.job_id=j.id and a.user_id=j.user_id where t.user_id=p_actor and j.status='COMPLETED' and j.deleted_at is null order by t.created_at desc limit 100) x);
 end if;
 if p_operation in ('oauth_start','oauth_consume') then
  if coalesce(p_input->>'hash','') !~ '^[a-f0-9]{64}$' then return jsonb_build_object('error','invalid_request');end if;
  if p_operation='oauth_start' then
   delete from private.integration_oauth where user_id=p_actor and expires_at<clock_timestamp()-interval '1 day';
   if (select count(*) from private.integration_oauth where user_id=p_actor and expires_at>clock_timestamp() and consumed_at is null)>=5 then return jsonb_build_object('error','rate_limit');end if;
   insert into private.integration_oauth(state_hash,user_id) values(p_input->>'hash',p_actor);return '{}'::jsonb;
  end if;
  update private.integration_oauth set consumed_at=clock_timestamp() where state_hash=p_input->>'hash' and user_id=p_actor and consumed_at is null and expires_at>clock_timestamp();
  if not found then return jsonb_build_object('error','oauth_invalid');end if;return '{}'::jsonb;
 end if;
 if p_operation='connect' then
  v_provider:=p_input->>'provider';v_credential:=p_input->>'credential';
  if p_item is null or v_provider is null or v_provider not in ('google_drive','notion') or v_credential is null or length(v_credential) not between 40 and 16384 or v_credential !~ '^v1\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$' then return jsonb_build_object('error','invalid_request');end if;
  if v_provider='notion' then
   if coalesce(p_input->>'target','') !~ '^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}$' then return jsonb_build_object('error','invalid_request');end if;v_target:=(p_input->>'target')::uuid;
  elsif p_input->>'target' is not null then return jsonb_build_object('error','invalid_request');end if;
  select * into c from private.integration_connections where user_id=p_actor and provider=v_provider for update;
  if c.id is not null and (c.id<>p_item or c.state<>'revoked' or exists(select 1 from private.integration_exports where connection_id=c.id and state='sending' and started_at>clock_timestamp()-interval '1 minute')) then return jsonb_build_object('error','connection_busy');end if;
  if exists(select 1 from private.integration_connections where id=p_item and user_id<>p_actor) then return jsonb_build_object('error','not_found');end if;
  insert into private.integration_connections(id,user_id,provider,target,credential,state) values(p_item,p_actor,v_provider,v_target,v_credential,'active') on conflict(user_id,provider) do update set credential=excluded.credential,target=excluded.target,state='active';
  return jsonb_build_object('id',p_item);
 end if;
 if p_operation='disconnect' then
  select * into c from private.integration_connections where id=p_item and user_id=p_actor for update;
  if c.id is null then return jsonb_build_object('error','not_found');end if;
  update private.integration_connections set credential=null,state='revoked' where id=c.id;
  update private.integration_exports set state=case when state='sending' then 'unknown' else 'cancelled' end,error='disconnected' where connection_id=c.id and state in ('queued','sending','rejected');
  update private.integration_oauth set consumed_at=clock_timestamp() where user_id=p_actor and consumed_at is null;
  return jsonb_build_object('id',c.id,'provider',c.provider,'credential',c.credential);
 end if;
 if p_operation='prepare' then
  if p_item is null or coalesce(p_input->>'connection','') !~ '^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}$' or coalesce(p_input->>'transcript','') !~ '^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}$' or p_input->>'consent' is distinct from 'transcript-text-v1' then return jsonb_build_object('error','consent_required');end if;
  v_revision:=p_input->>'revision';if v_revision is null or v_revision !~ '^(0|[1-9][0-9]{0,18})$' or length(v_revision)=19 and v_revision>'9223372036854775807' then return jsonb_build_object('error','invalid_request');end if;
  select * into c from private.integration_connections where id=(p_input->>'connection')::uuid and user_id=p_actor for update;
  if c.id is null or c.state<>'active' then return jsonb_build_object('error','not_found');end if;
  select * into e from private.integration_exports where id=p_item;
  if e.id is not null then
   if e.user_id<>p_actor then return jsonb_build_object('error','not_found');end if;
   if e.connection_id<>c.id or e.transcript_id<>(p_input->>'transcript')::uuid or e.revision<>v_revision::bigint then return jsonb_build_object('error','request_conflict');end if;
   return jsonb_build_object('id',e.id,'state',e.state);
  end if;
  select t.* into t from public.transcripts t join public.transcription_jobs j on j.id=t.job_id and j.user_id=t.user_id where t.id=(p_input->>'transcript')::uuid and t.user_id=p_actor and j.status='COMPLETED' and j.deleted_at is null for update of t;
  if t.id is null then return jsonb_build_object('error','not_found');end if;
  if t.revision<>v_revision::bigint then return jsonb_build_object('error','revision_conflict');end if;
  if (select count(*) from private.integration_exports where user_id=p_actor and created_at>clock_timestamp()-interval '1 day')>=20 then return jsonb_build_object('error','rate_limit');end if;
  insert into private.integration_exports(id,user_id,connection_id,transcript_id,revision,state,consent_version) values(p_item,p_actor,c.id,t.id,t.revision,'queued','transcript-text-v1');
  return jsonb_build_object('id',p_item,'state','queued');
 end if;
 select * into e from private.integration_exports where id=p_item and user_id=p_actor for update;
 if e.id is null then return jsonb_build_object('error','not_found');end if;
 select * into c from private.integration_connections where id=e.connection_id and user_id=p_actor for update;
 if c.id is null or c.state<>'active' then return jsonb_build_object('error','not_found');end if;
 if p_operation='retry' then
  if e.state<>'rejected' or e.attempts>=3 then return jsonb_build_object('error','not_retryable');end if;
  if e.retry_at>clock_timestamp() then return jsonb_build_object('error','rate_limit');end if;
  update private.integration_exports set state='queued',error=null where id=e.id;return jsonb_build_object('id',e.id,'state','queued');
 end if;
 if p_operation='claim' then
  if e.state<>'queued' then return jsonb_build_object('id',e.id,'state',e.state);end if;
  if e.attempts>=3 then return jsonb_build_object('error','not_retryable');end if;
  if exists(select 1 from private.integration_exports where connection_id=c.id and state='sending' and started_at>clock_timestamp()-interval '1 minute') then return jsonb_build_object('error','connection_busy');end if;
  select t.* into t from public.transcripts t join public.transcription_jobs j on j.id=t.job_id and j.user_id=t.user_id where t.id=e.transcript_id and t.user_id=p_actor and j.status='COMPLETED' and j.deleted_at is null for update of t;
  if t.id is null then return jsonb_build_object('error','not_found');end if;
  if t.revision<>e.revision then return jsonb_build_object('error','revision_conflict');end if;
  select string_agg(s.text,E'\n' order by s.segment_index) into v_text from public.transcript_segments s where s.transcript_id=t.id and s.user_id=p_actor;
  if v_text is null or char_length(v_text)>80000 then return jsonb_build_object('error','export_too_large');end if;
  select left(original_filename,200) into v_title from public.media_assets where job_id=t.job_id and user_id=p_actor;
  update private.integration_exports set state='sending',started_at=clock_timestamp(),error=null,attempts=attempts+1 where id=e.id;
  return jsonb_build_object('id',e.id,'state','sending','connection',c.id,'provider',c.provider,'target',c.target,'credential',c.credential,'title',v_title,'text',v_text);
 end if;
 if e.state<>'sending' then return jsonb_build_object('error','not_retryable');end if;
 if p_operation='credential' then
  v_credential:=p_input->>'credential';if v_credential is null or length(v_credential) not between 40 and 16384 or v_credential !~ '^v1\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$' then return jsonb_build_object('error','invalid_request');end if;
  update private.integration_connections set credential=v_credential where id=c.id;return '{}'::jsonb;
 end if;
 if p_operation='finish' then
  if coalesce(p_input->>'state','') not in ('succeeded','rejected','unknown') or coalesce(p_input->>'remote_id','') !~ '^[A-Za-z0-9_-]{0,128}$' or p_input->>'error' is not null and p_input->>'error' not in ('auth','permission','rate_limit','invalid','provider_unavailable') then return jsonb_build_object('error','invalid_request');end if;
  if coalesce(p_input->>'retry_after','0') !~ '^[0-9]{1,5}$' or coalesce(p_input->>'retry_after','0')::integer>86400 or (p_input->>'state'='succeeded' and (coalesce(p_input->>'remote_id','')='' or p_input->>'error' is not null)) then return jsonb_build_object('error','invalid_request');end if;
  update private.integration_exports set state=p_input->>'state',error=p_input->>'error',remote_id=p_input->>'remote_id',retry_at=case when p_input->>'error'='rate_limit' then clock_timestamp()+make_interval(secs=>greatest(1,coalesce(p_input->>'retry_after','60')::integer)) else null end where id=e.id;
  if p_input->>'error'='auth' then update private.integration_connections set state='reconnect',credential=null where id=c.id;end if;
  return jsonb_build_object('id',e.id,'state',p_input->>'state');
 end if;
 return jsonb_build_object('error','invalid_request');
end;
$$;
revoke all on function public.integration_command(uuid,text,uuid,jsonb) from public,anon,authenticated,service_role;
grant execute on function public.integration_command(uuid,text,uuid,jsonb) to service_role;
