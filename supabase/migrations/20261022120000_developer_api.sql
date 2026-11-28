-- S17 / 47: additive, default OFF. No old rows, policies or grants are changed.
create table private.developer_control(singleton boolean primary key default true check(singleton),enabled boolean not null default false,minute timestamptz not null default '-infinity',requests integer not null default 0);
insert into private.developer_control(singleton) values(true);
create table private.developer_users(
 user_id uuid primary key references public.profiles(id) on delete cascade, expires_at timestamptz not null,
 minute timestamptz not null default '-infinity', requests integer not null default 0,
 day date not null default current_date, day_requests integer not null default 0,
 total_requests bigint not null default 0, total_successes bigint not null default 0,
 management_minute timestamptz not null default '-infinity', management_requests integer not null default 0,
 audit_sequence bigint not null default 0
);
create table private.developer_keys(
 id uuid primary key, user_id uuid not null references public.profiles(id) on delete cascade,
 label text not null check(char_length(label) between 1 and 80 and label=btrim(label) and label !~ '[[:cntrl:]]'),
 verifier text not null unique check(verifier ~ '^[a-f0-9]{64}$'),
 scopes text[] not null check(cardinality(scopes) between 1 and 2 and scopes <@ array['jobs:read','transcripts:read']::text[]),
 job_id uuid, created_at timestamptz not null,expires_at timestamptz not null,revoked_at timestamptz,last_used_at timestamptz,
 requests bigint not null default 0,successes bigint not null default 0,
 foreign key(job_id,user_id) references public.transcription_jobs(id,user_id) on delete cascade,
 check(expires_at>created_at and expires_at<=created_at+interval '90 days')
);
create index developer_keys_owner on private.developer_keys(user_id,created_at);
-- Ring slots bound storage even under continuous abuse; never store bearer, verifier, text or URL.
create table private.developer_audit(
 user_id uuid not null references public.profiles(id) on delete cascade, slot integer not null check(slot between 0 and 999),
 sequence bigint not null,created_at timestamptz not null,request_id uuid not null,
 key_id uuid,operation text not null check(operation in ('create','revoke','list','jobs','job','result','invalid')),
 outcome text not null check(outcome in ('ok','unauthorized','forbidden','not_found','not_ready','revision_conflict','invalid_request','rate_limit')),
 primary key(user_id,slot)
);
do $$declare t text;begin
 foreach t in array array['developer_control','developer_users','developer_keys','developer_audit'] loop
 execute format('alter table private.%I enable row level security',t);
 execute format('revoke all on private.%I from public,anon,authenticated,service_role',t);
 execute format('create policy no_direct_access on private.%I for all using(false) with check(false)',t);
 end loop;
end;$$;
create function private.developer_allowed(u uuid) returns boolean language sql stable security definer set search_path='' as $$
 select coalesce((select enabled from private.developer_control where singleton),false)
 and exists(select 1 from private.developer_users where user_id=u and expires_at>now())
 and exists(select 1 from auth.users where id=u and deleted_at is null and email_confirmed_at is not null and (banned_until is null or banned_until<now()))
 and not exists(select 1 from public.account_deletion_requests where user_id=u);
$$;
revoke all on function private.developer_allowed(uuid) from public,anon,authenticated,service_role;
create function public.developer_available() returns boolean language sql stable security definer set search_path='' as $$select private.developer_allowed(auth.uid());$$;
revoke all on function public.developer_available() from public,anon,authenticated,service_role;
grant execute on function public.developer_available() to authenticated;
create function private.developer_record(u uuid,k uuid,op text,outcome text,r uuid) returns void language plpgsql security definer set search_path='' as $$
declare seq bigint;begin
 update private.developer_users set audit_sequence=audit_sequence+1 where user_id=u returning audit_sequence into seq;
 insert into private.developer_audit(user_id,slot,sequence,created_at,request_id,key_id,operation,outcome)
 values(u,(seq%1000)::integer,seq,clock_timestamp(),r,k,op,outcome)
 on conflict(user_id,slot) do update set sequence=excluded.sequence,created_at=excluded.created_at,request_id=excluded.request_id,key_id=excluded.key_id,operation=excluded.operation,outcome=excluded.outcome;
end;$$;
revoke all on function private.developer_record(uuid,uuid,text,text,uuid) from public,anon,authenticated,service_role;

-- Actor is verified cookie claims only; never a bearer-supplied identity.
create function public.developer_manage(p_actor uuid,p_operation text,p_id uuid default null,p_input jsonb default '{}'::jsonb,p_request uuid default null) returns jsonb language plpgsql security definer set search_path='' as $$
#variable_conflict use_column
declare issued timestamptz:=clock_timestamp(); m timestamptz:=date_trunc('minute',issued); j uuid; ss text[]; result jsonb; code text:='ok';
begin
 if not private.developer_allowed(p_actor) then return jsonb_build_object('error','disabled');end if;
 perform 1 from private.developer_users where user_id=p_actor for update;
 m:=date_trunc('minute',clock_timestamp());
 if not private.developer_allowed(p_actor) then return jsonb_build_object('error','disabled');end if;
 if exists(select 1 from private.developer_users where user_id=p_actor and management_minute=m and management_requests>=30) then return jsonb_build_object('error','rate_limit');end if;
 update private.developer_users set management_minute=m,management_requests=case when management_minute=m then management_requests+1 else 1 end where user_id=p_actor;
 if p_request is null or p_operation is null or p_operation not in ('create','revoke','list') then return jsonb_build_object('error','invalid_request');end if;
 if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>2048 then code:='invalid_request';
 elsif p_operation='create' then
  if p_id is null or p_input-array['label','verifier','scopes','days','job_id']<>'{}'::jsonb
   or coalesce(p_input->>'label','')='' or char_length(p_input->>'label')>80 or p_input->>'label'<>btrim(p_input->>'label') or p_input->>'label' ~ '[[:cntrl:]]'
   or coalesce(p_input->>'verifier','') !~ '^[a-f0-9]{64}$' or coalesce(p_input->>'days','') !~ '^([1-9]|[1-8][0-9]|90)$'
   or jsonb_typeof(p_input->'scopes') is distinct from 'array' then code:='invalid_request';
  else
   select array_agg(distinct x) into ss from jsonb_array_elements_text(p_input->'scopes') x;
   if ss is null or cardinality(ss)>2 or not ss <@ array['jobs:read','transcripts:read']::text[] then code:='invalid_request';
   elsif p_input->>'job_id' is not null and p_input->>'job_id' !~ '^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}$' then code:='invalid_request';
   else
    j:=(p_input->>'job_id')::uuid;
    if j is not null and not exists(select 1 from public.transcription_jobs where id=j and user_id=p_actor and deleted_at is null and not exists(select 1 from private.s12_job_options where job_id=j)) then code:='not_found';
    elsif (select count(*) from private.developer_keys where user_id=p_actor)>=50 or (select count(*) from private.developer_keys where user_id=p_actor and revoked_at is null and expires_at>issued)>=5 then code:='rate_limit';
    elsif exists(select 1 from private.developer_keys where id=p_id or verifier=p_input->>'verifier') then code:='invalid_request';
    else
     insert into private.developer_keys(id,user_id,label,verifier,scopes,job_id,created_at,expires_at)
     values(p_id,p_actor,p_input->>'label',p_input->>'verifier',ss,j,issued,issued+make_interval(days=>(p_input->>'days')::integer));
     result:=jsonb_build_object('id',p_id);
    end if;
   end if;
  end if;
 elsif p_input<>'{}'::jsonb then code:='invalid_request';
 elsif p_operation='revoke' then
  update private.developer_keys set revoked_at=coalesce(revoked_at,issued) where id=p_id and user_id=p_actor;
  if not found then code:='not_found';else result:=jsonb_build_object('id',p_id);end if;
 else
  result:=jsonb_build_object('keys',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'label',label,'scopes',scopes,'job_id',job_id,'created_at',created_at,'expires_at',expires_at,'revoked_at',revoked_at,'last_used_at',last_used_at,'requests',requests::text,'successes',successes::text) order by created_at desc),'[]'::jsonb) from private.developer_keys where user_id=p_actor),
   'usage',(select jsonb_build_object('requests',total_requests::text,'successes',total_successes::text) from private.developer_users where user_id=p_actor),
   'audit',(select coalesce(jsonb_agg(x.row order by x.sequence desc),'[]'::jsonb) from (select sequence,jsonb_build_object('request_id',request_id,'key_id',key_id,'operation',operation,'outcome',outcome,'created_at',created_at) row from private.developer_audit where user_id=p_actor order by sequence desc limit 100) x));
 end if;
 perform private.developer_record(p_actor,case when p_operation='list' then null else p_id end,p_operation,code,p_request);
 return case when code='ok' then result else jsonb_build_object('error',code) end;
end;$$;
revoke all on function public.developer_manage(uuid,text,uuid,jsonb,uuid) from public,anon,authenticated,service_role;
grant execute on function public.developer_manage(uuid,text,uuid,jsonb,uuid) to service_role;

-- Single transaction verifies key, scope, owner, current account state and snapshot.
create function public.developer_read(p_key uuid default null,p_verifier text default null,p_operation text default null,p_job uuid default null,p_input jsonb default '{}'::jsonb,p_request uuid default null) returns jsonb language plpgsql security definer set search_path='' as $$
#variable_conflict use_column
declare k private.developer_keys; u uuid; m timestamptz:=date_trunc('minute',clock_timestamp()); d date:=(clock_timestamp() at time zone 'UTC')::date;
 result jsonb; code text:='ok'; op text; from_index integer:=0; cursor_id uuid; t public.transcripts; st text; rev text;
begin
 -- Constant-size global abuse counter. No attacker-selected inserts or stored invalid credentials.
 perform 1 from private.developer_control where singleton for update;
 m:=date_trunc('minute',clock_timestamp());
 d:=(clock_timestamp() at time zone 'UTC')::date;
 if not coalesce((select enabled from private.developer_control where singleton),false) then return jsonb_build_object('error','disabled');end if;
 if exists(select 1 from private.developer_control where singleton and minute=m and requests>=600) then return jsonb_build_object('error','rate_limit');end if;
 update private.developer_control set minute=m,requests=case when minute=m then requests+1 else 1 end where singleton;
 select user_id into u from private.developer_keys where id=p_key;
 if u is null then return jsonb_build_object('error','unauthorized');end if;
 perform 1 from private.developer_users where user_id=u for update;
 select * into k from private.developer_keys where id=p_key;
 if k.verifier is distinct from p_verifier or k.revoked_at is not null or k.expires_at<=clock_timestamp() or not private.developer_allowed(u) then return jsonb_build_object('error','unauthorized');end if;
 op:=case when p_operation in ('jobs','job','result') then p_operation else 'invalid' end;
 if exists(select 1 from private.developer_users where user_id=u and ((minute=m and requests>=60) or (day=d and day_requests>=1000))) then code:='rate_limit';
 else
  update private.developer_users set minute=m,requests=case when minute=m then requests+1 else 1 end,day=d,day_requests=case when day=d then day_requests+1 else 1 end where user_id=u;
  if p_request is null or p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>512 or op='invalid' then code:='invalid_request';
  elsif not (case when op='result' then 'transcripts:read' else 'jobs:read' end)=any(k.scopes) then code:='forbidden';
  elsif op='jobs' then
   if p_input-array['after']<>'{}'::jsonb or (p_input->>'after' is not null and p_input->>'after' !~ '^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}$') then code:='invalid_request';
   else
    cursor_id:=(p_input->>'after')::uuid;
    result:=jsonb_build_object('jobs',(select coalesce(jsonb_agg(x.row order by x.id),'[]'::jsonb) from (select j.id,jsonb_build_object('id',j.id,'status',j.status,'created_at',j.created_at) row from public.transcription_jobs j where j.user_id=u and j.deleted_at is null and (k.job_id is null or j.id=k.job_id) and (cursor_id is null or j.id>cursor_id) and not exists(select 1 from private.s12_job_options where job_id=j.id) order by j.id limit 50) x));
   end if;
  elsif p_job is null or (k.job_id is not null and k.job_id<>p_job) then code:='not_found';
  else
   select status into st from public.transcription_jobs j where j.id=p_job and j.user_id=u and j.deleted_at is null and not exists(select 1 from private.s12_job_options where job_id=j.id);
   if st is null then code:='not_found';
   elsif op='job' then
    if p_input<>'{}'::jsonb then code:='invalid_request';
    else result:=(select jsonb_build_object('id',id,'status',status,'created_at',created_at) from public.transcription_jobs where id=p_job and user_id=u);end if;
   elsif st<>'COMPLETED' then code:='not_ready';
   elsif p_input-array['from','revision']<>'{}'::jsonb or (p_input->>'from' is not null and p_input->>'from' !~ '^(0|[1-9][0-9]{0,4}|100000)$') then code:='invalid_request';
   else
    from_index:=coalesce((p_input->>'from')::integer,0);rev:=p_input->>'revision';
    select * into t from public.transcripts where job_id=p_job and user_id=u for share;
    if t.id is null then code:='not_found';
    elsif (from_index>0 and rev is null) or (rev is not null and rev<>t.revision::text) then code:='revision_conflict';
    else
     -- At most 50 * 10,000 existing text characters: even six-byte JSON control
     -- escapes remain below 3.1 MB, within the web host's response boundary.
     result:=jsonb_build_object('job_id',p_job,'revision',t.revision::text,'segments',(select coalesce(jsonb_agg(x.row order by x.segment_index),'[]'::jsonb) from (select segment_index,jsonb_build_object('segment_index',segment_index,'start_ms',start_ms,'end_ms',end_ms,'text',text) row from public.transcript_segments where transcript_id=t.id and user_id=u and segment_index>=from_index order by segment_index limit 50) x));
    end if;
   end if;
  end if;
 end if;
 update private.developer_users set total_requests=total_requests+1,total_successes=total_successes+case when code='ok' then 1 else 0 end where user_id=u;
 update private.developer_keys set last_used_at=clock_timestamp(),requests=requests+1,successes=successes+case when code='ok' then 1 else 0 end where id=k.id;
 perform private.developer_record(u,k.id,op,code,coalesce(p_request,gen_random_uuid()));
 return case when code='ok' then result else jsonb_build_object('error',code) end;
end;$$;
revoke all on function public.developer_read(uuid,text,text,uuid,jsonb,uuid) from public,anon,authenticated,service_role;
grant execute on function public.developer_read(uuid,text,text,uuid,jsonb,uuid) to service_role;
