-- Independent S11 approval and personal provider-data consent. No enrollment.
create table private.ai_chat_users (
  user_id uuid primary key references auth.users(id) on delete cascade,
  approved_at timestamptz not null default now(),
  consented_at timestamptz,
  consent_version text,
  constraint ai_chat_consent_pair check (
    (consented_at is null and consent_version is null) or
    (consented_at is not null and consent_version is not null
      and consented_at>=approved_at and consent_version='ai-chat-openai-v1'))
);
alter table private.ai_chat_users enable row level security;
create policy ai_chat_users_no_direct_access on private.ai_chat_users for all
  to authenticated using(false) with check(false);
revoke all on private.ai_chat_users from public,anon,authenticated,service_role;

create function private.ai_chat_eligible(p_user_id uuid) returns boolean
language sql stable security definer set search_path='' as $$
 select private.ai_pilot_allowed(p_user_id) and exists(select 1 from private.ai_chat_users
   where user_id=p_user_id and approved_at<=now())
$$;
create function private.ai_chat_allowed(p_user_id uuid) returns boolean
language sql stable security definer set search_path='' as $$
 select private.ai_chat_eligible(p_user_id) and private.ai_enabled()
   and coalesce((select enabled from private.ai_chat_settings where singleton),false)
   and exists(select 1 from private.ai_chat_users where user_id=p_user_id
     and consent_version='ai-chat-openai-v1' and consented_at>=approved_at and consented_at<=now())
$$;
revoke all on function private.ai_chat_eligible(uuid),private.ai_chat_allowed(uuid)
  from public,anon,authenticated,service_role;

create function public.ai_chat_beta_status() returns jsonb
language sql stable security definer set search_path='' as $$
 select jsonb_build_object('eligible',private.ai_chat_eligible(auth.uid()),
   'consented',private.ai_chat_eligible(auth.uid()) and exists(select 1 from private.ai_chat_users
      where user_id=auth.uid() and consent_version='ai-chat-openai-v1' and consented_at>=approved_at and consented_at<=now()),
   'enabled',private.ai_chat_allowed(auth.uid()),'expires_at',case when private.ai_chat_eligible(auth.uid())
      then (select beta_expires_at from private.ai_pilot_control where singleton) else null end)
$$;
create function public.set_ai_chat_consent(p_accept boolean,p_version text) returns jsonb
language plpgsql security definer set search_path='' as $$
begin
 if auth.uid() is null then raise exception 'not_authenticated';end if;
 if p_accept is null or p_version is distinct from 'ai-chat-openai-v1' then raise exception 'invalid_request';end if;
 perform 1 from public.profiles where id=auth.uid() for update;
 if p_accept and not private.ai_chat_eligible(auth.uid()) then raise exception 'ai_disabled';end if;
 update private.ai_chat_users set consented_at=case when p_accept then now() else null end,
   consent_version=case when p_accept then p_version else null end where user_id=auth.uid();
 if not found then raise exception 'ai_disabled';end if;
 if not p_accept then
   perform public.cancel_ai_job(id) from public.ai_jobs where user_id=auth.uid()
     and task='ai_chat' and status in ('QUEUED','RETRY','RUNNING');
 end if;
 return public.ai_chat_beta_status();
end $$;
revoke all on function public.ai_chat_beta_status(),public.set_ai_chat_consent(boolean,text)
 from public,anon,authenticated,service_role;
grant execute on function public.ai_chat_beta_status(),public.set_ai_chat_consent(boolean,text) to authenticated;

-- Cancellation must remain possible after withdrawal without exposing stored
-- questions or conversation context through the returned job document.
create or replace function public.cancel_ai_job(p_job_id uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare result jsonb; chat boolean;
begin
 select task='ai_chat' into chat from public.ai_jobs where id=p_job_id and user_id=auth.uid();
 result:=private.ai_pilot_cancel_job_base(p_job_id);
 if not private.ai_pilot_allowed(auth.uid()) or (chat and not private.ai_chat_allowed(auth.uid()))
   then return null;end if;
 return result;
end $$;

create or replace function private.ai_pilot_acquire_job_base(p_claim_token uuid) returns jsonb language plpgsql security definer set search_path='' as $$
declare j public.ai_jobs; cfg private.ai_settings; source jsonb; expired private.ai_leases; windows jsonb;
begin
  if p_claim_token is null then raise exception 'invalid_request'; end if;
  select * into j from public.ai_jobs where (status in ('QUEUED','RETRY') and available_at<=now()
    and (task<>'ai_chat' or private.ai_chat_allowed(user_id)))
    or (status='RUNNING' and exists(select 1 from private.ai_leases l where l.job_id=ai_jobs.id and l.expires_at<=now()))
    order by case when status='RUNNING' then 0 else 1 end,created_at,id limit 1;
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
      update private.ai_attempts set outcome='UNKNOWN',settled_at=now(),cost_micro_usd=j.attempt_cost_ceiling,
        conservative_charge=true where job_id=j.id and attempt=j.attempts;
      perform private.ai_close(j.id,'FAILED','ai_outcome_unknown',j.attempt_cost_ceiling); return null;
    end if;
    update private.ai_attempts set outcome='RETRY',settled_at=now(),cost_micro_usd=0,conservative_charge=false
      where job_id=j.id and attempt=j.attempts;
  end if;
  -- Expired dispatched leases above must settle even when S11 is closed.
  if j.task='ai_chat' and not private.ai_chat_allowed(j.user_id) then
    perform private.ai_close(j.id,'CANCELLED','ai_cancelled');return null;end if;
  if exists(select 1 from public.account_deletion_requests where user_id=j.user_id) then
    perform private.ai_close(j.id,'CANCELLED','ai_cancelled');return null;end if;
  if not exists(select 1 from public.transcripts where id=j.transcript_id and revision=j.source_revision) then
    perform private.ai_close(j.id,'STALE','ai_stale');return null;end if;
  if j.attempts>=j.max_attempts then perform private.ai_close(j.id,'FAILED','ai_retry_exhausted');return null;end if;
  if j.status<>'RUNNING' and (select count(*) from public.ai_jobs where status='RUNNING')>=cfg.global_concurrency
    then return null; end if;
  update public.ai_jobs set status='RUNNING',attempts=attempts+1,windows_done=0,updated_at=now()
    where id=j.id returning * into j;
  update private.ai_job_windows set status='PENDING',result=null where job_id=j.id;
  insert into private.ai_leases(job_id,claim_hash,expires_at)
    values(j.id,extensions.digest(p_claim_token::text,'sha256'),now()+interval '120 seconds')
    on conflict(job_id) do update set claim_hash=excluded.claim_hash,expires_at=excluded.expires_at,
      dispatched=false,settled=false;
  insert into private.ai_attempts(job_id,attempt) values(j.id,j.attempts);
  select segments into source from private.ai_sources where job_id=j.id;
  select jsonb_agg(jsonb_build_object('window_index',w.window_index,'first_segment_index',w.first_segment_index,
      'last_segment_index',w.last_segment_index,'segment_count',w.segment_count,'segments',w.segments)
      order by w.window_index) into windows from private.ai_job_windows w where w.job_id=j.id;
  return jsonb_build_object('id',j.id,'revision',j.source_revision::text,'source_sha256',j.source_sha256,
    'task',j.task,'options',j.options,'segments',source,'windows',windows,
    'window_count',j.window_count,'coverage_segments',j.coverage_segments,
    'provider',j.provider,'model',j.model,'policy_version',j.policy_version,
    'prompt_version',j.prompt_version,'schema_version',j.schema_version,
    'provider_api_version',j.provider_api_version,'max_input_tokens',j.max_input_tokens,
    'max_output_tokens',j.max_output_tokens,'attempt',j.attempts);
end $$;

create or replace function public.acquire_ai_job(p_claim_token uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare result jsonb; j public.ai_jobs;
begin
  result:=private.ai_pilot_acquire_job_base(p_claim_token);
  if result is null then return null; end if;
  select * into j from public.ai_jobs where id=(result->>'id')::uuid;
  if (j.task='ai_chat' and not private.ai_chat_allowed(j.user_id))
    or not private.ai_pilot_allowed(j.user_id) or j.budget_day<>(now() at time zone 'UTC')::date then
    -- No provider dispatch has happened; release the reservation without I/O.
    update private.ai_attempts set settled_at=now(),outcome='CANCELLED',cost_micro_usd=0,
      conservative_charge=false where job_id=j.id and attempt=j.attempts;
    perform private.ai_close(j.id,'CANCELLED','ai_cancelled');
    return null;
  end if;
  return result;
end $$;

create or replace function public.enqueue_ai_chat(p_transcript_id uuid, p_expected_revision text,
  p_idempotency_key uuid, p_options jsonb, p_conversation_id uuid default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); t public.transcripts; j public.ai_jobs; cfg private.ai_settings;
  policy private.ai_model_policies; question text; mode text; language text; key text; cid uuid; context text:=''; prior public.ai_jobs;
  source jsonb; total integer; windows integer:=0; covered integer:=0;
  idx integer:=0; window_rows jsonb:=jsonb_build_array(); current jsonb:=jsonb_build_array();
  current_bytes integer:=0; first_index integer; seg jsonb; ceiling bigint; budget bigint;
  input_units integer; d date:=(now() at time zone 'UTC')::date;
begin
  if u is null then raise exception 'not_authenticated'; end if;
  if not private.ai_chat_allowed(u) then raise exception 'ai_disabled';end if;
  perform 1 from public.profiles where id=u for update;
  if not found or not public.account_is_active() then raise exception 'account_deleting'; end if;
  if not private.ai_chat_allowed(u) then raise exception 'ai_disabled';end if;
  select * into t from public.transcripts where id=p_transcript_id and user_id=u for update;
  if not found then raise exception 'not_found'; end if;
  select * into cfg from private.ai_settings where singleton for update;
  if not cfg.enabled then raise exception 'ai_disabled'; end if;
  if p_expected_revision is null or p_expected_revision !~ '^(0|[1-9][0-9]{0,18})$' or p_idempotency_key is null
     then raise exception 'invalid_request'; end if;
  question:=btrim(p_options->>'question'); language:=p_options->>'language'; mode:=p_options->>'mode';
  if p_options is null or jsonb_typeof(p_options)<>'object' or (select count(*) from jsonb_object_keys(p_options))<>3
    or not(p_options ?& array['question','language','mode']) or jsonb_typeof(p_options->'question')<>'string'
    or jsonb_typeof(p_options->'language')<>'string' or jsonb_typeof(p_options->'mode')<>'string'
    or char_length(question) not between 1 and 1000 or question ~ '[[:cntrl:]]'
    or language not in ('tr','en') or mode not in ('chat','search') then raise exception 'invalid_request';end if;
  -- Replaying a key must not create a second conversation, even after a lost response.
  select job.* into j from private.ai_idempotency_keys k join public.ai_jobs job on job.id=k.job_id where k.user_id=u and k.key=p_idempotency_key;
  if found then
    if j.task<>'ai_chat' or j.transcript_id<>t.id or j.source_revision::text<>p_expected_revision
      or j.options->>'question'<>question or j.options->>'language'<>language or j.options->>'mode'<>mode
      or (p_conversation_id is not null and j.conversation_id<>p_conversation_id) then raise exception 'idempotency_conflict';end if;
    return private.ai_job_json(j);
  end if;
  cid:=p_conversation_id;
  if cid is null then
    if (select count(*) from public.ai_conversations where user_id=u and transcript_id=t.id)>=100 then raise exception 'ai_quota_limit';end if;
    insert into public.ai_conversations(user_id,transcript_id,title) values(u,t.id,left(question,80)) returning id into cid;
  else
    perform 1 from public.ai_conversations where id=cid and user_id=u and transcript_id=t.id for update;
    if not found then raise exception 'not_found';end if;
  end if;
  if (select count(*) from public.ai_jobs where conversation_id=cid)>=100 then raise exception 'ai_quota_limit';end if;
  select * into prior from public.ai_jobs where conversation_id=cid and source_revision=t.revision
    and status='SUCCEEDED' and options->>'mode'='chat' order by created_at desc,id desc limit 1;
  if found and mode='chat' then
    select left(prior.options->>'question',1000)||E'\n'||left(coalesce(string_agg(i->>'text',E'\n'),''),999)
      into context from public.ai_results r,jsonb_array_elements(r.content->'items') i where r.job_id=prior.id;
    context:=coalesce(context,'');
  end if;
  key:='chat:'||left(encode(extensions.digest(cid::text||p_idempotency_key::text,'sha256'),'hex'),40);

  if t.revision::text<>p_expected_revision then raise exception 'revision_conflict'; end if;

  if (select count(*) from public.ai_jobs where user_id=u and status in ('QUEUED','RUNNING','RETRY'))>=cfg.user_concurrency
    then raise exception 'ai_concurrency_limit'; end if;
  if (select count(*) from public.ai_jobs where user_id=u and created_at>now()-interval '1 minute')>=cfg.minute_jobs
    then raise exception 'ai_rate_limit'; end if;
  if t.segment_count<1 then raise exception 'ai_source_empty'; end if;

  select jsonb_agg(jsonb_build_object('id',s.id,'index',s.segment_index,'start_ms',s.start_ms,
      'end_ms',s.end_ms,'text',s.text,'speaker',s.speaker) order by s.segment_index), count(*)
    into source, total
    from public.transcript_segments s where s.transcript_id=t.id and s.user_id=u;
  if total is null or total<>t.segment_count then raise exception 'ai_source_changed'; end if;

  select * into policy from private.ai_model_policies where enabled and policy_version=cfg.policy_version;
  if not found then raise exception 'ai_disabled'; end if;

  -- Pack segments into ordered windows bounded by count and canonical bytes.
  for seg in select value from jsonb_array_elements(source) loop
    if octet_length(seg::text)>20000 then raise exception 'ai_source_too_large';end if;
    if jsonb_array_length(current)>0 and (jsonb_array_length(current)>=100
       or current_bytes+octet_length(seg::text)>20000) then
      windows := windows+1;
      window_rows := window_rows || jsonb_build_array(jsonb_build_object(
        'i',idx,'first',first_index,'last',(current->-1->>'index')::integer,
        'n',jsonb_array_length(current),'segments',current));
      idx := idx+1; current := jsonb_build_array(); current_bytes := 0;
    end if;
    if jsonb_array_length(current)=0 then first_index := (seg->>'index')::integer; end if;
    current := current || jsonb_build_array(seg);
    current_bytes := current_bytes + octet_length(seg::text);
    if windows+1 > 40 then raise exception 'ai_source_too_large'; end if;
  end loop;
  if jsonb_array_length(current)>0 then
    windows := windows+1;
    window_rows := window_rows || jsonb_build_array(jsonb_build_object(
      'i',idx,'first',first_index,'last',(current->-1->>'index')::integer,
      'n',jsonb_array_length(current),'segments',current));
  end if;
  if windows<1 or windows>40 then raise exception 'ai_source_too_large'; end if;
  select coalesce(sum((w->>'n')::integer),0) into covered from jsonb_array_elements(window_rows) w;
  -- The windows must account for every segment, or nothing is admitted.
  if covered<>total then raise exception 'ai_coverage_incomplete'; end if;

  -- Conservative accounting: every window call plus a bounded output allowance.
  input_units := octet_length(source::text) + (4096+octet_length(question)+octet_length(context))*windows;
  if input_units > policy.max_input_tokens*windows then raise exception 'ai_source_too_large'; end if;
  ceiling := ceil((input_units::numeric*policy.input_micro_usd_per_million
    + (policy.max_output_tokens::numeric*windows)*policy.output_micro_usd_per_million)/1000000)::bigint;
  if ceiling not between 1 and 50000 then raise exception 'ai_budget_limit'; end if;
  -- A question has one paid attempt; retrying a failed turn is an explicit new
  -- admission, never an automatic replay of uncertain provider work.
  budget := ceiling;

  insert into private.ai_usage_days(user_id,day) values(u,d) on conflict do nothing;
  perform 1 from private.ai_usage_days where user_id=u and day=d for update;
  insert into private.ai_global_usage_days(day) values(d) on conflict do nothing;
  perform 1 from private.ai_global_usage_days where day=d for update;
  if exists(select 1 from private.ai_global_usage_days where day=d
    and spent_micro_usd+reserved_micro_usd+budget>cfg.global_daily_micro_usd) then raise exception 'ai_budget_limit'; end if;
  if exists(select 1 from private.ai_usage_days where user_id=u and day=d
    and (admitted>=cfg.daily_jobs or spent_micro_usd+reserved_micro_usd+budget>cfg.daily_micro_usd))
    then raise exception 'ai_quota_limit'; end if;

  insert into public.ai_jobs(user_id,transcript_id,source_revision,task,idempotency_key,source_sha256,
      prompt_version,schema_version,policy_version,provider,model,input_price,output_price,
      max_input_tokens,max_output_tokens,max_attempts,attempt_cost_ceiling,reserved_remaining,budget_day,
      options,options_key,window_count,coverage_segments,conversation_id)
    values(u,t.id,t.revision,'ai_chat',p_idempotency_key,
      encode(extensions.digest(source::text,'sha256'),'hex'),'chat-v1','chat-v1',
      policy.policy_version,policy.provider,policy.model,policy.input_micro_usd_per_million,
      policy.output_micro_usd_per_million,policy.max_input_tokens,policy.max_output_tokens,
      1,ceiling,budget,d,
      jsonb_build_object('question',question,'language',language,'mode',mode,'conversation_id',cid,'context',context),key,windows,covered,cid)
    returning * into j;
  insert into private.ai_job_windows(job_id,user_id,window_index,first_segment_index,last_segment_index,segment_count,segments)
    select j.id,u,(w->>'i')::integer,(w->>'first')::integer,(w->>'last')::integer,(w->>'n')::integer,w->'segments'
      from jsonb_array_elements(window_rows) w;
  insert into private.ai_idempotency_keys values(u,p_idempotency_key,j.id);
  update private.ai_global_usage_days set reserved_micro_usd=reserved_micro_usd+budget where day=d;
  update private.ai_usage_days set admitted=admitted+1,reserved_micro_usd=reserved_micro_usd+budget
    where user_id=u and day=d;
  return private.ai_job_json(j);
end $$;

create or replace function public.finish_ai_job(p_job_id uuid,p_claim_token uuid,p_outcome text,
  p_output jsonb default null,p_input_tokens integer default null,p_output_tokens integer default null)
returns boolean language plpgsql security definer set search_path='' as $$
declare j public.ai_jobs; l private.ai_leases; charge bigint:=0; code text; v_outcome text:=p_outcome;
  conservative boolean:=false; source jsonb; done integer; covered integer;
begin
  select * into j from public.ai_jobs where id=p_job_id;
  if not found then return false;end if;
  perform 1 from public.profiles where id=j.user_id for update;
  perform 1 from public.transcripts where id=j.transcript_id for update;
  select * into j from public.ai_jobs where id=p_job_id for update;
  select * into l from private.ai_leases where job_id=j.id;
  if j.id is null or j.status<>'RUNNING' or l.job_id is null or l.expires_at<=now() or p_claim_token is null
     or l.claim_hash is distinct from extensions.digest(p_claim_token::text,'sha256') then return false; end if;
  if v_outcome is null or v_outcome not in ('SUCCEEDED','FAILED','RATE_LIMITED','CANCELLED') then raise exception 'invalid_request';end if;
  if l.dispatched then
    if p_input_tokens is not null and p_output_tokens is not null
       and p_input_tokens between 0 and j.max_input_tokens*j.window_count
       and p_output_tokens between 0 and j.max_output_tokens*j.window_count then
      charge:=ceil((p_input_tokens::numeric*j.input_price+p_output_tokens::numeric*j.output_price)/1000000)::bigint;
    elsif v_outcome<>'RATE_LIMITED' then charge:=j.attempt_cost_ceiling;conservative:=true;end if;
  elsif v_outcome='SUCCEEDED' then raise exception 'ai_not_dispatched';end if;
  if not private.ai_enabled() or (j.task='ai_chat' and not private.ai_chat_allowed(j.user_id)) then v_outcome:='FAILED';code:='ai_disabled';
  elsif not exists(select 1 from public.transcripts where id=j.transcript_id and revision=j.source_revision) then
    v_outcome:='STALE';code:='ai_stale';
  elsif exists(select 1 from public.account_deletion_requests where user_id=j.user_id) then
    v_outcome:='CANCELLED';code:='ai_cancelled';
  elsif v_outcome='SUCCEEDED' then
    if conservative then v_outcome:='FAILED';code:='ai_usage_exceeded';
    elsif j.task in ('ai_notes','ai_chat') then
      select count(*),coalesce(sum(segment_count),0) into done,covered
        from private.ai_job_windows where job_id=j.id and status='DONE';
      if done<>j.window_count or covered<>j.coverage_segments then v_outcome:='FAILED';code:='ai_coverage_incomplete';
      else
        select jsonb_agg(s order by (s->>'index')::integer) into source
          from private.ai_job_windows w, jsonb_array_elements(w.segments) s where w.job_id=j.id;
        if not (case when j.task='ai_chat' then private.ai_chat_ok(p_output,source,j.options) else private.ai_notes_ok(p_output,source,j.options) end) then v_outcome:='FAILED';code:='ai_invalid_output';end if;
      end if;
    else
      select segments into source from private.ai_sources where job_id=j.id;
      if not private.ai_output_ok(p_output,source) then v_outcome:='FAILED';code:='ai_invalid_output';end if;
    end if;
  elsif v_outcome='FAILED' then code:=case when conservative then 'ai_outcome_unknown' else 'ai_provider_failed' end;
  elsif v_outcome='CANCELLED' then code:='ai_cancelled';end if;
  if (v_outcome='RATE_LIMITED' or (v_outcome='FAILED' and not l.dispatched and code='ai_provider_failed'))
     and j.attempts<j.max_attempts then
    update private.ai_attempts set outcome='RETRY',settled_at=now(),input_tokens=p_input_tokens,
      output_tokens=p_output_tokens,cost_micro_usd=charge,conservative_charge=conservative
      where job_id=j.id and attempt=j.attempts;
    update private.ai_usage_days set reserved_micro_usd=reserved_micro_usd-charge,
      spent_micro_usd=spent_micro_usd+charge where user_id=j.user_id and day=j.budget_day;
    update private.ai_global_usage_days set reserved_micro_usd=reserved_micro_usd-charge,
      spent_micro_usd=spent_micro_usd+charge where day=j.budget_day;
    update public.ai_jobs set status='RETRY',available_at=now()+make_interval(secs=>least(60,5*j.attempts)),
      reserved_remaining=reserved_remaining-charge,spent_micro_usd=spent_micro_usd+charge,updated_at=now()
      where id=j.id;
    delete from private.ai_leases where job_id=j.id;return true;
  end if;
  if v_outcome='RATE_LIMITED' then v_outcome:='FAILED';code:='ai_retry_exhausted';end if;
  update private.ai_attempts set outcome=v_outcome,settled_at=now(),
    input_tokens=case when p_input_tokens>=0 then p_input_tokens else null end,
    output_tokens=case when p_output_tokens>=0 then p_output_tokens else null end,
    cost_micro_usd=charge,conservative_charge=conservative where job_id=j.id and attempt=j.attempts;
  if v_outcome='SUCCEEDED' then insert into public.ai_results(job_id,user_id,content) values(j.id,j.user_id,p_output);end if;
  perform private.ai_close(j.id,v_outcome,code,charge);
  return true;
end $$;

create or replace function public.heartbeat_ai_job(p_job_id uuid,p_claim_token uuid) returns boolean
language plpgsql security definer set search_path='' as $$
begin
 if not exists(select 1 from public.ai_jobs j where j.id=p_job_id and private.ai_pilot_allowed(j.user_id)
   and j.budget_day=(now() at time zone 'UTC')::date
   and (j.task<>'ai_chat' or private.ai_chat_allowed(j.user_id))) then return false;end if;
 return private.ai_pilot_heartbeat_job_base(p_job_id,p_claim_token);
end $$;

revoke all on function private.ai_pilot_acquire_job_base(uuid) from public,anon,authenticated,service_role;

create or replace function public.ai_chat_available() returns boolean
language sql stable security definer set search_path='' as $$
 select private.ai_chat_allowed(auth.uid())
$$;
create or replace function public.read_ai_job(p_job_id uuid) returns jsonb
language sql stable security definer set search_path='' as $$
 select case when private.ai_pilot_allowed(auth.uid()) and exists(
   select 1 from public.ai_jobs j where j.id=p_job_id and j.user_id=auth.uid()
     and (j.task<>'ai_chat' or private.ai_chat_allowed(auth.uid())))
   then private.ai_pilot_read_job_base(p_job_id) else null end
$$;
-- Existing restrictive job/conversation/result RLS and history delegate to
-- ai_chat_available(), so they now enforce the same individual S11 consent.
