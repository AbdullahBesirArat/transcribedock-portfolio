-- S09 is a separate, disabled-by-default queue. No existing row is rewritten.
create table private.ai_settings (
  singleton boolean primary key default true check (singleton),
  enabled boolean not null default false,
  policy_version text not null default 'mock-policy-v1',
  daily_jobs integer not null default 20 check (daily_jobs between 1 and 100),
  daily_micro_usd bigint not null default 1000000 check (daily_micro_usd between 1 and 10000000),
  global_daily_micro_usd bigint not null default 10000000 check (global_daily_micro_usd between 1 and 100000000),
  minute_jobs integer not null default 10 check (minute_jobs between 1 and 30),
  user_concurrency integer not null default 2 check (user_concurrency between 1 and 4),
  global_concurrency integer not null default 4 check (global_concurrency between 1 and 16)
);
insert into private.ai_settings(singleton) values(true);
-- Global spend survives account deletion and contains no user identifier.
create table private.ai_global_usage_days (
  day date primary key,
  reserved_micro_usd bigint not null default 0 check(reserved_micro_usd>=0),
  spent_micro_usd bigint not null default 0 check(spent_micro_usd>=0)
);
create table private.ai_model_policies (
  policy_version text primary key,
  provider text not null check(provider in ('mock','openai')),
  model text not null check(model ~ '^[a-zA-Z0-9._-]{1,100}$'),
  enabled boolean not null default false,
  input_micro_usd_per_million bigint not null check(input_micro_usd_per_million between 1 and 1000000000),
  output_micro_usd_per_million bigint not null check(output_micro_usd_per_million between 1 and 1000000000),
  max_input_tokens integer not null check(max_input_tokens between 1 and 40000),
  max_output_tokens integer not null check(max_output_tokens between 1 and 2000),
  max_attempts integer not null check(max_attempts between 1 and 3)
);
-- Synthetic accounting rates, NOT a published provider price or entitlement.
insert into private.ai_model_policies values('mock-policy-v1','mock','mock-v1',true,1000000,1000000,40000,2000,3);
create table private.ai_usage_days (
  user_id uuid not null references auth.users(id) on delete cascade,
  day date not null,
  admitted integer not null default 0 check(admitted>=0),
  reserved_micro_usd bigint not null default 0 check(reserved_micro_usd>=0),
  spent_micro_usd bigint not null default 0 check(spent_micro_usd>=0),
  primary key(user_id,day)
);
create table public.ai_jobs (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  transcript_id uuid not null,
  source_revision bigint not null check(source_revision>=0),
  task text not null check(task='evidence_extract'),
  idempotency_key uuid not null,
  source_sha256 text not null check(source_sha256 ~ '^[0-9a-f]{64}$'),
  prompt_version text not null check(prompt_version='evidence-v1'),
  schema_version text not null check(schema_version='evidence-v1'),
  provider_api_version text not null default 'structured-v1' check(provider_api_version='structured-v1'),
  policy_version text not null,
  provider text not null,
  model text not null,
  input_price bigint not null check(input_price>0),
  output_price bigint not null check(output_price>0),
  max_input_tokens integer not null check(max_input_tokens between 1 and 40000),
  max_output_tokens integer not null check(max_output_tokens between 1 and 2000),
  max_attempts integer not null check(max_attempts between 1 and 3),
  attempt_cost_ceiling bigint not null check(attempt_cost_ceiling between 1 and 50000),
  reserved_remaining bigint not null check(reserved_remaining>=0),
  spent_micro_usd bigint not null default 0 check(spent_micro_usd>=0),
  budget_day date not null,
  status text not null default 'QUEUED' check(status in ('QUEUED','RUNNING','RETRY','SUCCEEDED','FAILED','CANCELLED','STALE')),
  attempts integer not null default 0 check(attempts between 0 and 3),
  error_code text check(error_code in ('ai_cancelled','ai_stale','ai_outcome_unknown','ai_invalid_output','ai_usage_exceeded','ai_provider_failed','ai_retry_exhausted','ai_disabled')),
  available_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique(id,user_id),
  unique(user_id,idempotency_key),
  -- Different idempotency keys cannot buy the same expensive logical request.
  unique(transcript_id,source_revision,task,prompt_version,schema_version),
  foreign key(transcript_id,user_id) references public.transcripts(id,user_id) on delete cascade
);
create index ai_jobs_queue_idx on public.ai_jobs(available_at,created_at,id) where status in ('QUEUED','RETRY','RUNNING');
create index ai_jobs_owner_idx on public.ai_jobs(user_id,created_at);
create table private.ai_idempotency_keys (
  user_id uuid not null,
  key uuid not null,
  job_id uuid not null,
  primary key(user_id,key),
  foreign key(job_id,user_id) references public.ai_jobs(id,user_id) on delete cascade
);
create table private.ai_sources (
  job_id uuid primary key,
  user_id uuid not null,
  segments jsonb not null check(jsonb_typeof(segments)='array' and octet_length(segments::text)<=24000),
  foreign key(job_id,user_id) references public.ai_jobs(id,user_id) on delete cascade
);
create table public.ai_results (
  job_id uuid primary key,
  user_id uuid not null,
  content jsonb not null check(jsonb_typeof(content)='object' and octet_length(content::text)<=64000),
  created_at timestamptz not null default now(),
  foreign key(job_id,user_id) references public.ai_jobs(id,user_id) on delete cascade
);
create table private.ai_leases (
  job_id uuid primary key references public.ai_jobs(id) on delete cascade,
  claim_hash bytea not null,
  expires_at timestamptz not null,
  dispatched boolean not null default false,
  settled boolean not null default false
);
create table private.ai_attempts (
  job_id uuid not null references public.ai_jobs(id) on delete cascade,
  attempt integer not null check(attempt between 1 and 3),
  opened_at timestamptz not null default now(),
  dispatched_at timestamptz,
  settled_at timestamptz,
  outcome text check(outcome in ('SUCCEEDED','FAILED','CANCELLED','STALE','RETRY','UNKNOWN')),
  input_tokens integer check(input_tokens>=0),
  output_tokens integer check(output_tokens>=0),
  cost_micro_usd bigint check(cost_micro_usd>=0),
  conservative_charge boolean,
  primary key(job_id,attempt)
);

alter table public.ai_jobs enable row level security;
alter table public.ai_results enable row level security;
alter table private.ai_sources enable row level security;
alter table private.ai_usage_days enable row level security;
alter table private.ai_idempotency_keys enable row level security;
create policy ai_jobs_owner_select on public.ai_jobs for select to authenticated using(user_id=(select auth.uid()));
create policy ai_results_owner_select on public.ai_results for select to authenticated using(user_id=(select auth.uid()) and exists(
  select 1 from public.ai_jobs j join public.transcripts t on t.id=j.transcript_id where j.id=ai_results.job_id and j.status='SUCCEEDED' and t.revision=j.source_revision
));
create policy ai_sources_owner_select on private.ai_sources for select to authenticated using(user_id=(select auth.uid()));
create policy ai_usage_owner_select on private.ai_usage_days for select to authenticated using(user_id=(select auth.uid()));
create policy ai_keys_owner_select on private.ai_idempotency_keys for select to authenticated using(user_id=(select auth.uid()));
revoke all on public.ai_jobs,public.ai_results,private.ai_settings,private.ai_model_policies,private.ai_usage_days,private.ai_sources,private.ai_leases,private.ai_attempts,private.ai_idempotency_keys,private.ai_global_usage_days from public,anon,authenticated,service_role;
grant select on public.ai_jobs,public.ai_results to authenticated;

create function private.ai_enabled() returns boolean language sql stable set search_path='' as $$
  select enabled from private.ai_settings where singleton
$$;
create function private.ai_job_json(j public.ai_jobs) returns jsonb language sql stable set search_path='' as $$
  select jsonb_build_object('id',j.id,'transcript_id',j.transcript_id,'revision',j.source_revision::text,
    'task',j.task,'status',j.status,'attempts',j.attempts,'prompt_version',j.prompt_version,'schema_version',j.schema_version,
    'provider',j.provider,'model',j.model,'spent_micro_usd',j.spent_micro_usd::text,'error_code',j.error_code,
    'stale',coalesce((select t.revision<>j.source_revision from public.transcripts t where t.id=j.transcript_id),true),
    'created_at',j.created_at,'updated_at',j.updated_at)
$$;

create function public.enqueue_ai_job(p_transcript_id uuid,p_expected_revision text,p_idempotency_key uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); t public.transcripts; j public.ai_jobs; cfg private.ai_settings;
  policy private.ai_model_policies; source jsonb; n integer; ceiling bigint; budget bigint; d date:=(now() at time zone 'UTC')::date;
begin
  if u is null then raise exception 'not_authenticated'; end if;
  -- Profile -> transcript -> settings -> job -> usage: shared lock order.
  perform 1 from public.profiles where id=u for update;
  if not found or not public.account_is_active() then raise exception 'account_deleting'; end if;
  select * into t from public.transcripts where id=p_transcript_id and user_id=u for update;
  if not found then raise exception 'not_found'; end if;
  select * into cfg from private.ai_settings where singleton for update;
  if not cfg.enabled then raise exception 'ai_disabled'; end if;
  if p_expected_revision is null or p_expected_revision!~'^(0|[1-9][0-9]{0,18})$' or p_idempotency_key is null then raise exception 'invalid_request'; end if;
  select job.* into j from private.ai_idempotency_keys k join public.ai_jobs job on job.id=k.job_id where k.user_id=u and k.key=p_idempotency_key;
  if found then
    if j.transcript_id<>t.id or j.source_revision::text<>p_expected_revision then raise exception 'idempotency_conflict'; end if;
    return private.ai_job_json(j);
  end if;
  if t.revision::text<>p_expected_revision then raise exception 'revision_conflict'; end if;
  select * into j from public.ai_jobs where transcript_id=t.id and source_revision=t.revision and task='evidence_extract' and prompt_version='evidence-v1' and schema_version='evidence-v1';
  if found then
    insert into private.ai_idempotency_keys values(u,p_idempotency_key,j.id);
    return private.ai_job_json(j);
  end if;
  if (select count(*) from public.ai_jobs where user_id=u and status in ('QUEUED','RUNNING','RETRY'))>=cfg.user_concurrency then raise exception 'ai_concurrency_limit'; end if;
  if (select count(*) from public.ai_jobs where user_id=u and created_at>now()-interval '1 minute')>=cfg.minute_jobs then raise exception 'ai_rate_limit'; end if;
  if t.segment_count not between 1 and 100 then raise exception 'ai_source_too_large'; end if;
  select jsonb_agg(jsonb_build_object('id',s.id,'index',s.segment_index,'start_ms',s.start_ms,'end_ms',s.end_ms,'text',s.text,'speaker',s.speaker) order by s.segment_index),count(*) into source,n
    from public.transcript_segments s where s.transcript_id=t.id and s.user_id=u;
  if n<>t.segment_count or octet_length(source::text)>24000 then raise exception 'ai_source_too_large'; end if;
  -- No client provider/model choice. A paid policy is an explicit separate release.
  select * into policy from private.ai_model_policies where enabled and policy_version=cfg.policy_version;
  if not found then raise exception 'ai_disabled'; end if;
  n:=octet_length(source::text)+4096;
  if n>policy.max_input_tokens then raise exception 'ai_source_too_large'; end if;
  ceiling:=ceil((n::numeric*policy.input_micro_usd_per_million+policy.max_output_tokens::numeric*policy.output_micro_usd_per_million)/1000000)::bigint;
  if ceiling not between 1 and 50000 then raise exception 'ai_budget_limit'; end if;
  budget:=ceiling*policy.max_attempts;
  insert into private.ai_global_usage_days(day) values(d) on conflict do nothing;
  perform 1 from private.ai_global_usage_days where day=d for update;
  if exists(select 1 from private.ai_global_usage_days where day=d and spent_micro_usd+reserved_micro_usd+budget>cfg.global_daily_micro_usd) then raise exception 'ai_budget_limit';end if;
  insert into private.ai_usage_days(user_id,day) values(u,d) on conflict do nothing;
  perform 1 from private.ai_usage_days where user_id=u and day=d for update;
  if exists(select 1 from private.ai_usage_days where user_id=u and day=d and (admitted>=cfg.daily_jobs or spent_micro_usd+reserved_micro_usd+budget>cfg.daily_micro_usd)) then raise exception 'ai_quota_limit'; end if;
  insert into public.ai_jobs(user_id,transcript_id,source_revision,task,idempotency_key,source_sha256,prompt_version,schema_version,policy_version,provider,model,input_price,output_price,max_input_tokens,max_output_tokens,max_attempts,attempt_cost_ceiling,reserved_remaining,budget_day)
    values(u,t.id,t.revision,'evidence_extract',p_idempotency_key,encode(extensions.digest(source::text,'sha256'),'hex'),'evidence-v1','evidence-v1',policy.policy_version,policy.provider,policy.model,policy.input_micro_usd_per_million,policy.output_micro_usd_per_million,n,policy.max_output_tokens,policy.max_attempts,ceiling,budget,d) returning * into j;
  insert into private.ai_sources values(j.id,u,source);
  insert into private.ai_idempotency_keys values(u,p_idempotency_key,j.id);
  update private.ai_global_usage_days set reserved_micro_usd=reserved_micro_usd+budget where day=d;
  update private.ai_usage_days set admitted=admitted+1,reserved_micro_usd=reserved_micro_usd+budget where user_id=u and day=d;
  return private.ai_job_json(j);
end $$;

create function public.read_ai_job(p_job_id uuid) returns jsonb language sql stable security definer set search_path='' as $$
  select private.ai_job_json(j)||jsonb_build_object('result',case when j.status='SUCCEEDED' and t.revision=j.source_revision then r.content else null end)
    from public.ai_jobs j join public.transcripts t on t.id=j.transcript_id left join public.ai_results r on r.job_id=j.id
    where j.id=p_job_id and j.user_id=auth.uid()
$$;

-- Terminal settlement is also used by content deletion. Unknown dispatched work
-- is charged at its pre-reserved ceiling; no prompt/result is retained in usage.
create function private.ai_close(p_job_id uuid,p_status text,p_code text,p_cost bigint default 0)
returns void language plpgsql set search_path='' as $$
declare j public.ai_jobs; charge bigint;
begin
  select * into j from public.ai_jobs where id=p_job_id for update;
  if not found or j.status in ('SUCCEEDED','FAILED','CANCELLED','STALE') then return; end if;
  charge:=least(greatest(p_cost,0),j.reserved_remaining);
  update private.ai_usage_days set reserved_micro_usd=reserved_micro_usd-j.reserved_remaining,spent_micro_usd=spent_micro_usd+charge where user_id=j.user_id and day=j.budget_day;
  update private.ai_global_usage_days set reserved_micro_usd=reserved_micro_usd-j.reserved_remaining,spent_micro_usd=spent_micro_usd+charge where day=j.budget_day;
  update public.ai_jobs set status=p_status,error_code=p_code,reserved_remaining=0,spent_micro_usd=spent_micro_usd+charge,updated_at=now() where id=j.id;
  delete from private.ai_leases where job_id=j.id;
end $$;

create function public.cancel_ai_job(p_job_id uuid) returns jsonb language plpgsql security definer set search_path='' as $$
declare j public.ai_jobs; charge bigint:=0;
begin
  perform 1 from public.profiles where id=auth.uid() for update;
  select * into j from public.ai_jobs where id=p_job_id and user_id=auth.uid();
  if not found then raise exception 'not_found'; end if;
  perform 1 from public.transcripts where id=j.transcript_id for update;
  select * into j from public.ai_jobs where id=j.id for update;
  if not found then raise exception 'not_found'; end if;
  if exists(select 1 from private.ai_leases where job_id=j.id and dispatched and not settled) then charge:=j.attempt_cost_ceiling; end if;
  update private.ai_attempts set settled_at=now(),outcome='CANCELLED',cost_micro_usd=charge,conservative_charge=(charge>0) where job_id=j.id and attempt=j.attempts and settled_at is null;
  perform private.ai_close(j.id,'CANCELLED','ai_cancelled',charge);
  select * into j from public.ai_jobs where id=j.id;
  return private.ai_job_json(j);
end $$;

create function private.ai_delete_settle() returns trigger language plpgsql security definer set search_path='' as $$
declare charge bigint:=0;
begin
  if old.reserved_remaining>0 then
    if exists(select 1 from private.ai_leases where job_id=old.id and dispatched and not settled) then charge:=old.attempt_cost_ceiling; end if;
    update private.ai_usage_days set reserved_micro_usd=reserved_micro_usd-old.reserved_remaining,spent_micro_usd=spent_micro_usd+charge where user_id=old.user_id and day=old.budget_day;
    update private.ai_global_usage_days set reserved_micro_usd=reserved_micro_usd-old.reserved_remaining,spent_micro_usd=spent_micro_usd+charge where day=old.budget_day;
  end if;
  return old;
end $$;
create trigger ai_deletion_settlement before delete on public.ai_jobs for each row execute function private.ai_delete_settle();

create function public.acquire_ai_job(p_claim_token uuid) returns jsonb language plpgsql security definer set search_path='' as $$
declare j public.ai_jobs; cfg private.ai_settings; source jsonb; expired private.ai_leases;
begin
  if p_claim_token is null then raise exception 'invalid_request'; end if;
  select * into j from public.ai_jobs where (status in ('QUEUED','RETRY') and available_at<=now()) or (status='RUNNING' and exists(select 1 from private.ai_leases l where l.job_id=ai_jobs.id and l.expires_at<=now())) order by case when status='RUNNING' then 0 else 1 end,created_at,id limit 1;
  if not found then return null; end if;
  perform 1 from public.profiles where id=j.user_id for update;
  perform 1 from public.transcripts where id=j.transcript_id for update;
  select * into cfg from private.ai_settings where singleton for update;
  if not cfg.enabled then return null; end if;
  select * into j from public.ai_jobs where id=j.id for update skip locked;
  if not found or j.status not in ('QUEUED','RETRY','RUNNING') then return null; end if;
  if j.status='RUNNING' then
    select * into expired from private.ai_leases where job_id=j.id;
    if expired.expires_at>now() then return null; end if;
    if expired.dispatched then
      update private.ai_attempts set outcome='UNKNOWN',settled_at=now(),cost_micro_usd=j.attempt_cost_ceiling,conservative_charge=true where job_id=j.id and attempt=j.attempts;
      perform private.ai_close(j.id,'FAILED','ai_outcome_unknown',j.attempt_cost_ceiling); return null;
    end if;
    update private.ai_attempts set outcome='RETRY',settled_at=now(),cost_micro_usd=0,conservative_charge=false where job_id=j.id and attempt=j.attempts;
  end if;
  if exists(select 1 from public.account_deletion_requests where user_id=j.user_id) then perform private.ai_close(j.id,'CANCELLED','ai_cancelled');return null;end if;
  if not exists(select 1 from public.transcripts where id=j.transcript_id and revision=j.source_revision) then perform private.ai_close(j.id,'STALE','ai_stale');return null;end if;
  if j.attempts>=j.max_attempts then perform private.ai_close(j.id,'FAILED','ai_retry_exhausted');return null;end if;
  if j.status<>'RUNNING' and (select count(*) from public.ai_jobs where status='RUNNING')>=cfg.global_concurrency then return null; end if;
  update public.ai_jobs set status='RUNNING',attempts=attempts+1,updated_at=now() where id=j.id returning * into j;
  insert into private.ai_leases(job_id,claim_hash,expires_at) values(j.id,extensions.digest(p_claim_token::text,'sha256'),now()+interval '120 seconds')
    on conflict(job_id) do update set claim_hash=excluded.claim_hash,expires_at=excluded.expires_at,dispatched=false,settled=false;
  insert into private.ai_attempts(job_id,attempt) values(j.id,j.attempts);
  select segments into source from private.ai_sources where job_id=j.id;
  return jsonb_build_object('id',j.id,'revision',j.source_revision::text,'source_sha256',j.source_sha256,'segments',source,'provider',j.provider,'model',j.model,'policy_version',j.policy_version,'prompt_version',j.prompt_version,'schema_version',j.schema_version,'provider_api_version',j.provider_api_version,'max_input_tokens',j.max_input_tokens,'max_output_tokens',j.max_output_tokens,'attempt',j.attempts);
end $$;

create function public.heartbeat_ai_job(p_job_id uuid,p_claim_token uuid) returns boolean language plpgsql security definer set search_path='' as $$
declare j public.ai_jobs;
begin
  select * into j from public.ai_jobs where id=p_job_id;
  if not found then return false; end if;
  perform 1 from public.profiles where id=j.user_id for update;
  perform 1 from public.transcripts where id=j.transcript_id for update;
  select * into j from public.ai_jobs where id=p_job_id for update;
  if not found or j.status<>'RUNNING' or not private.ai_enabled() or not exists(select 1 from public.transcripts where id=j.transcript_id and revision=j.source_revision) or exists(select 1 from public.account_deletion_requests where user_id=j.user_id) then return false; end if;
  update private.ai_leases set expires_at=now()+interval '120 seconds' where job_id=j.id and claim_hash=extensions.digest(p_claim_token::text,'sha256') and expires_at>now();
  return found;
end $$;

create function public.open_ai_dispatch(p_job_id uuid,p_claim_token uuid) returns boolean language plpgsql security definer set search_path='' as $$
declare j public.ai_jobs;
begin
  if not public.heartbeat_ai_job(p_job_id,p_claim_token) then return false; end if;
  select * into j from public.ai_jobs where id=p_job_id for update;
  if not exists(select 1 from private.ai_model_policies where policy_version=j.policy_version and enabled and provider=j.provider and model=j.model) then return false; end if;
  update private.ai_leases set dispatched=true where job_id=j.id and not dispatched;
  if not found then return false; end if;
  update private.ai_attempts set dispatched_at=now() where job_id=j.id and attempt=j.attempts;
  return true;
end $$;

create function private.ai_output_ok(p_output jsonb,p_source jsonb) returns boolean language plpgsql immutable set search_path='' as $$
declare item jsonb; evidence jsonb; segment jsonb;
begin
  if p_output is null or jsonb_typeof(p_output)<>'object' or not(p_output ?& array['version','items']) or (select count(*) from jsonb_object_keys(p_output))<>2 or p_output->>'version' is distinct from 'evidence-v1' or not(p_output ? 'items') or jsonb_typeof(p_output->'items')<>'array' or jsonb_array_length(p_output->'items') not between 1 and 20 or octet_length(p_output::text)>64000 then return false; end if;
  for item in select * from jsonb_array_elements(p_output->'items') loop
    if jsonb_typeof(item)<>'object' or not(item ?& array['text','evidence']) or (select count(*) from jsonb_object_keys(item))<>2 or jsonb_typeof(item->'text')<>'string' or char_length(item->>'text') not between 1 and 1000 or jsonb_typeof(item->'evidence')<>'array' or jsonb_array_length(item->'evidence') not between 1 and 5 then return false;end if;
    for evidence in select * from jsonb_array_elements(item->'evidence') loop
      if jsonb_typeof(evidence)<>'object' or not(evidence ?& array['segment_id','quote']) or (select count(*) from jsonb_object_keys(evidence))<>2 or jsonb_typeof(evidence->'segment_id')<>'string' or jsonb_typeof(evidence->'quote')<>'string' or char_length(evidence->>'quote') not between 1 and 1000 then return false;end if;
      select s into segment from jsonb_array_elements(p_source) s where s->>'id'=evidence->>'segment_id';
      if segment is null or position(evidence->>'quote' in segment->>'text')=0 then return false;end if;
    end loop;
  end loop;
  return true;
exception when others then return false;
end $$;

create function public.finish_ai_job(p_job_id uuid,p_claim_token uuid,p_outcome text,p_output jsonb default null,p_input_tokens integer default null,p_output_tokens integer default null)
returns boolean language plpgsql security definer set search_path='' as $$
declare j public.ai_jobs; l private.ai_leases; charge bigint:=0; code text; v_outcome text:=p_outcome; conservative boolean:=false; source jsonb;
begin
  select * into j from public.ai_jobs where id=p_job_id;
  if not found then return false;end if;
  perform 1 from public.profiles where id=j.user_id for update;
  perform 1 from public.transcripts where id=j.transcript_id for update;
  select * into j from public.ai_jobs where id=p_job_id for update;
  select * into l from private.ai_leases where job_id=j.id;
  if j.id is null or j.status<>'RUNNING' or l.job_id is null or l.expires_at<=now() or p_claim_token is null or l.claim_hash is distinct from extensions.digest(p_claim_token::text,'sha256') then return false; end if;
  if v_outcome is null or v_outcome not in ('SUCCEEDED','FAILED','RATE_LIMITED','CANCELLED') then raise exception 'invalid_request';end if;
  if l.dispatched then
    if p_input_tokens is not null and p_output_tokens is not null and p_input_tokens between 0 and j.max_input_tokens and p_output_tokens between 0 and j.max_output_tokens then
      charge:=ceil((p_input_tokens::numeric*j.input_price+p_output_tokens::numeric*j.output_price)/1000000)::bigint;
    elsif v_outcome<>'RATE_LIMITED' then charge:=j.attempt_cost_ceiling;conservative:=true;end if;
  elsif v_outcome='SUCCEEDED' then raise exception 'ai_not_dispatched';end if;
  if not private.ai_enabled() then v_outcome:='FAILED';code:='ai_disabled';
  elsif not exists(select 1 from public.transcripts where id=j.transcript_id and revision=j.source_revision) then v_outcome:='STALE';code:='ai_stale';
  elsif exists(select 1 from public.account_deletion_requests where user_id=j.user_id) then v_outcome:='CANCELLED';code:='ai_cancelled';
  elsif v_outcome='SUCCEEDED' then
    select segments into source from private.ai_sources where job_id=j.id;
    if conservative then v_outcome:='FAILED';code:='ai_usage_exceeded';
    elsif not private.ai_output_ok(p_output,source) then v_outcome:='FAILED';code:='ai_invalid_output';end if;
  elsif v_outcome='FAILED' then code:=case when conservative then 'ai_outcome_unknown' else 'ai_provider_failed' end;
  elsif v_outcome='CANCELLED' then code:='ai_cancelled';end if;
  -- Only an explicit non-billable 429 or an undispatched failure may retry.
  if (v_outcome='RATE_LIMITED' or (v_outcome='FAILED' and not l.dispatched and code='ai_provider_failed')) and j.attempts<j.max_attempts then
    update private.ai_attempts set outcome='RETRY',settled_at=now(),input_tokens=p_input_tokens,output_tokens=p_output_tokens,cost_micro_usd=charge,conservative_charge=conservative where job_id=j.id and attempt=j.attempts;
    update private.ai_usage_days set reserved_micro_usd=reserved_micro_usd-charge,spent_micro_usd=spent_micro_usd+charge where user_id=j.user_id and day=j.budget_day;
    update private.ai_global_usage_days set reserved_micro_usd=reserved_micro_usd-charge,spent_micro_usd=spent_micro_usd+charge where day=j.budget_day;
    update public.ai_jobs set status='RETRY',available_at=now()+make_interval(secs=>least(60,5*j.attempts)),reserved_remaining=reserved_remaining-charge,spent_micro_usd=spent_micro_usd+charge,updated_at=now() where id=j.id;
    delete from private.ai_leases where job_id=j.id;return true;
  end if;
  if v_outcome='RATE_LIMITED' then v_outcome:='FAILED';code:='ai_retry_exhausted';end if;
  update private.ai_attempts set outcome=v_outcome,settled_at=now(),input_tokens=case when p_input_tokens>=0 then p_input_tokens else null end,output_tokens=case when p_output_tokens>=0 then p_output_tokens else null end,cost_micro_usd=charge,conservative_charge=conservative where job_id=j.id and attempt=j.attempts;
  if v_outcome='SUCCEEDED' then insert into public.ai_results(job_id,user_id,content) values(j.id,j.user_id,p_output);end if;
  perform private.ai_close(j.id,v_outcome,code,charge);
  return true;
end $$;

-- Explicit grants, including revocation of PostgreSQL's default PUBLIC execute.
revoke all on function private.ai_enabled(),private.ai_job_json(public.ai_jobs),private.ai_close(uuid,text,text,bigint),private.ai_delete_settle(),private.ai_output_ok(jsonb,jsonb) from public,anon,authenticated,service_role;
revoke all on function public.enqueue_ai_job(uuid,text,uuid),public.read_ai_job(uuid),public.cancel_ai_job(uuid),public.acquire_ai_job(uuid),public.heartbeat_ai_job(uuid,uuid),public.open_ai_dispatch(uuid,uuid),public.finish_ai_job(uuid,uuid,text,jsonb,integer,integer) from public,anon,authenticated,service_role;
grant execute on function public.enqueue_ai_job(uuid,text,uuid),public.read_ai_job(uuid),public.cancel_ai_job(uuid) to authenticated;
grant execute on function public.acquire_ai_job(uuid),public.heartbeat_ai_job(uuid,uuid),public.open_ai_dispatch(uuid,uuid),public.finish_ai_job(uuid,uuid,text,jsonb,integer,integer) to service_role;
