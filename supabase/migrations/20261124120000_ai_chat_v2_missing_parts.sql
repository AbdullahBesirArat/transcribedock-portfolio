-- NOT APPLIED — requires explicit human approval; additive; rollback = drop function + restore settle RPC from 2026101x
-- Restore public.finish_ai_job from 20261018120000_ai_translation.sql before
-- dropping the validator and optionally removing the dormant setting column.
alter table private.ai_settings add column chat_v2_enabled boolean not null default false;

create function private.ai_chat_v2_ok(p_output jsonb,p_source jsonb,p_options jsonb) returns boolean
language plpgsql immutable set search_path='' as $$
declare part jsonb;
begin
  if p_output is null or jsonb_typeof(p_output)<>'object' or octet_length(p_output::text)>64000
    or not(p_output ?& array['version','language','items','missing_parts'])
    or (select count(*) from jsonb_object_keys(p_output))<>4
    or p_output->>'version' is distinct from 'chat-v2'
    or jsonb_typeof(p_output->'missing_parts')<>'array'
    or jsonb_array_length(p_output->'missing_parts')>4 then return false;end if;

  for part in select value from jsonb_array_elements(p_output->'missing_parts') loop
    if jsonb_typeof(part)<>'object' or not(part ? 'label')
      or (select count(*) from jsonb_object_keys(part))<>1
      or jsonb_typeof(part->'label')<>'string'
      or char_length(part->>'label') not between 1 and 300 then return false;end if;
  end loop;

  -- Delegate all shared item, evidence, source, language and search-mode checks.
  return private.ai_chat_ok(
    (p_output - 'missing_parts') || jsonb_build_object('version','chat-v1'),
    p_source,p_options
  );
exception when others then return false;
end $$;
revoke all on function private.ai_chat_v2_ok(jsonb,jsonb,jsonb) from public,anon,authenticated,service_role;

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
  if not private.ai_enabled() or ((j.task='ai_chat' and not private.ai_chat_allowed(j.user_id)) or (j.task='ai_translation' and not private.ai_translation_allowed(j.user_id))) then v_outcome:='FAILED';code:='ai_disabled';
  elsif not exists(select 1 from public.transcripts where id=j.transcript_id and revision=j.source_revision) then
    v_outcome:='STALE';code:='ai_stale';
  elsif exists(select 1 from public.account_deletion_requests where user_id=j.user_id) then
    v_outcome:='CANCELLED';code:='ai_cancelled';
  elsif v_outcome='SUCCEEDED' then
    if conservative then v_outcome:='FAILED';code:='ai_usage_exceeded';
    elsif j.task in ('ai_notes','ai_chat','ai_translation') then
      select count(*),coalesce(sum(segment_count),0) into done,covered
        from private.ai_job_windows where job_id=j.id and status='DONE';
      if done<>j.window_count or covered<>j.coverage_segments then v_outcome:='FAILED';code:='ai_coverage_incomplete';
      else
        select jsonb_agg(s order by (s->>'index')::integer) into source
          from private.ai_job_windows w, jsonb_array_elements(w.segments) s where w.job_id=j.id;
        if not (case when j.task='ai_translation' then private.ai_translation_ok(p_output,source,j.options) when j.task='ai_chat' then
          case when p_output->>'version'='chat-v2' and coalesce(
            (select chat_v2_enabled from private.ai_settings where singleton),false
          ) then private.ai_chat_v2_ok(p_output,source,j.options)
          else private.ai_chat_ok(p_output,source,j.options) end
         else private.ai_notes_ok(p_output,source,j.options) end) then v_outcome:='FAILED';code:='ai_invalid_output';end if;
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
