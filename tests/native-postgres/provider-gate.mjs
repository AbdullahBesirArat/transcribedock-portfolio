// SQL regression for the ledger transition hook. Fixtures roll back; this is
// trigger-level fault injection, not a claim or external-provider integration.
export function runProviderGate({ check, ja, a }) {
  check(
    "open/close RPC binds gate and replays completion once",
    `
    begin;
    do $$
    declare
      v_job uuid := gen_random_uuid();
      v_asset uuid := gen_random_uuid();
      v_claim uuid := gen_random_uuid();
      v_acquisition uuid := gen_random_uuid();
      v_response jsonb;
      v_key text := 'local_whisper_cpp:whisper.cpp-v1.9.5-local:rpc-regression';
    begin
      perform private.set_job_transition_context('user','fixture');
      insert into public.transcription_jobs(id,user_id,client_request_id) values(v_job,'${a}',gen_random_uuid());
      perform private.clear_job_transition_context();
      insert into public.media_assets(id,user_id,job_id,bucket_id,file_extension,object_path,original_filename,content_type,declared_size_bytes,size_bytes,storage_object_id,upload_completed_at)
        values(v_asset,'${a}',v_job,'user-media','wav','${a}/'||v_job||'/'||v_asset||'.wav','synthetic.wav','audio/wav',1000,1000,gen_random_uuid(),now());
      perform private.transition_job(v_job,'UPLOADING','user','fixture');
      perform private.transition_job(v_job,'QUEUED','user','fixture');
      v_response := public.acquire_next_transcription_job(v_acquisition,v_claim,'sql-regression',v_key,30,4);
      if not (v_response->>'acquired')::boolean then raise exception 'acquisition_failed'; end if;
      v_response := public.open_provider_request(v_job,v_claim,v_acquisition,0,0,v_key,'local_whisper_cpp','whisper.cpp-v1.9.5-local','sql-regression');
      if not (v_response->>'send_authorized')::boolean then raise exception 'open_refused'; end if;
      if not exists(select 1 from private.job_attempt_provider_requests r join public.job_attempts t on t.id=r.job_attempt_id where t.job_id=v_job and r.gate_key=v_key) then
        raise exception 'gate_binding_missing'; end if;
      begin
        perform public.open_provider_request(v_job,v_claim,v_acquisition,0,0,'local_whisper_cpp:whisper.cpp-v1.9.5-local:other','local_whisper_cpp','whisper.cpp-v1.9.5-local','sql-regression');
        raise exception 'expected_replay_gate_mismatch';
      exception when sqlstate 'P0001' then
        if sqlerrm <> 'invalid_request' then raise; end if;
      end;
      v_response := public.open_provider_request(v_job,v_claim,v_acquisition,0,0,v_key,'local_whisper_cpp','whisper.cpp-v1.9.5-local','sql-regression');
      if not (v_response->>'replayed')::boolean or not (v_response->>'send_authorized')::boolean then
        raise exception 'running_open_not_replayed'; end if;
      perform public.close_provider_request(v_job,v_claim,v_acquisition,0,'FAILED','429');
      v_response := public.open_provider_request(v_job,v_claim,v_acquisition,0,0,v_key,'local_whisper_cpp','whisper.cpp-v1.9.5-local','sql-regression');
      if not (v_response->>'already_closed')::boolean or (v_response->>'send_authorized')::boolean then
        raise exception 'closed_open_replay_authorized'; end if;
      v_response := public.close_provider_request(v_job,v_claim,v_acquisition,0,'FAILED','429');
      if not (v_response->>'replayed')::boolean then raise exception 'close_not_replayed'; end if;
      if not exists(select 1 from private.provider_gate where gate_key=v_key and state='OPEN' and consecutive_failures=1 and reason='RATE_LIMITED') then
        raise exception 'rate_failure_gate_incorrect'; end if;
      if not exists(select 1 from public.job_attempts where acquisition_id=v_acquisition and provider_request_count=1) then
        raise exception 'provider_counter_double_counted'; end if;
      perform public.fail_transcription_job(v_job,v_claim,'TRANSCRIPTION_RATE_LIMITED');
      perform public.settle_transcription_execution(v_job,v_claim,v_acquisition);
      perform public.settle_transcription_execution(v_job,v_claim,v_acquisition);
      if not exists(select 1 from public.transcription_jobs j join private.provider_gate g on g.gate_key=v_key
          where j.id=v_job and j.status='FAILED_RETRYABLE' and j.deferrals=1 and j.retry_budget_used=0
            and j.executions=1 and j.next_attempt_at>=g.blocked_until) then
        raise exception 'deferral_accounting_or_gate_backoff_incorrect'; end if;
      if not exists(select 1 from public.job_attempts where acquisition_id=v_acquisition
          and classification='DEFERRAL' and not counts_toward_retry_limit) then
        raise exception 'deferral_consumed_retry_budget'; end if;
    end;
    $$;
    select true;
    rollback;
  `,
  );
  check(
    "provider completion drives gate once, isolates accounts, and fences stale success",
    `
    begin;
    do $$
    declare
      v_attempt uuid := gen_random_uuid();
      v_execution uuid := gen_random_uuid();
      v_request uuid;
      v_other uuid;
      v_key text := 'local_whisper_cpp:whisper.cpp-v1.9.5-local:sql-regression';
      v_key_other text := 'local_whisper_cpp:whisper.cpp-v1.9.5-local:other-account';
      v_number integer;
    begin
      select coalesce(max(execution_number),0)+1 into v_number from public.job_attempts where job_id='${ja}';
      insert into public.job_attempts(id,job_id,user_id,acquisition_id,execution_number,execution_id)
        values(v_attempt,'${ja}','${a}',gen_random_uuid(),v_number,v_execution);
      insert into private.job_attempt_provider_requests(job_attempt_id,request_index,provider,provider_model,gate_key)
        values(v_attempt,0,'local_whisper_cpp','whisper.cpp-v1.9.5-local',v_key) returning id into v_request;
      update private.job_attempt_provider_requests set outcome='FAILED',status_class='5XX',ended_at=now() where id=v_request;
      if not exists(select 1 from private.provider_gate where gate_key=v_key and state='OPEN' and consecutive_failures=1 and blocked_until>now()) then
        raise exception 'provider_failure_did_not_open_gate'; end if;
      -- close_provider_request uses this same CAS on a replay, so it updates no row.
      update private.job_attempt_provider_requests set outcome='FAILED' where id=v_request and outcome='RUNNING';
      if (select consecutive_failures from private.provider_gate where gate_key=v_key)<>1 then
        raise exception 'replay_double_tripped_gate'; end if;
      insert into private.job_attempt_provider_requests(job_attempt_id,request_index,provider,provider_model,gate_key)
        values(v_attempt,1,'local_whisper_cpp','whisper.cpp-v1.9.5-local',v_key) returning id into v_request;
      update private.job_attempt_provider_requests set outcome='SUCCEEDED',status_class='2XX',ended_at=now() where id=v_request;
      if (select state from private.provider_gate where gate_key=v_key)<>'OPEN' then
        raise exception 'stale_success_closed_open_gate'; end if;
      update private.provider_gate set state='HALF_OPEN',probe_execution_id=v_execution,probe_started_at=now() where gate_key=v_key;
      if private.gate_admits(v_key,gen_random_uuid()) or not private.gate_admits(v_key,v_execution) then
        raise exception 'probe_admission_not_exclusive'; end if;
      insert into private.job_attempt_provider_requests(job_attempt_id,request_index,provider,provider_model,gate_key)
        values(v_attempt,2,'local_whisper_cpp','whisper.cpp-v1.9.5-local',v_key) returning id into v_request;
      update private.job_attempt_provider_requests set outcome='FAILED',status_class='2XX',ended_at=now() where id=v_request;
      if not exists(select 1 from private.provider_gate where gate_key=v_key and state='OPEN' and consecutive_failures=2 and probe_execution_id is null) then
        raise exception 'invalid_probe_did_not_reopen'; end if;
      update private.provider_gate set state='HALF_OPEN',probe_execution_id=v_execution,probe_started_at=now() where gate_key=v_key;
      insert into private.job_attempt_provider_requests(job_attempt_id,request_index,provider,provider_model,gate_key)
        values(v_attempt,3,'local_whisper_cpp','whisper.cpp-v1.9.5-local',v_key_other) returning id into v_other;
      update private.job_attempt_provider_requests set outcome='SUCCEEDED',status_class='2XX',ended_at=now() where id=v_other;
      if (select state from private.provider_gate where gate_key=v_key)<>'HALF_OPEN' then
        raise exception 'foreign_account_closed_probe'; end if;
      insert into private.job_attempt_provider_requests(job_attempt_id,request_index,provider,provider_model,gate_key)
        values(v_attempt,4,'local_whisper_cpp','whisper.cpp-v1.9.5-local',v_key) returning id into v_request;
      update private.job_attempt_provider_requests set outcome='SUCCEEDED',status_class='2XX',ended_at=now() where id=v_request;
      if not exists(select 1 from private.provider_gate where gate_key=v_key and state='CLOSED' and consecutive_failures=0 and probe_execution_id is null) then
        raise exception 'successful_probe_did_not_close'; end if;
      insert into private.job_attempt_provider_requests(job_attempt_id,request_index,provider,provider_model,gate_key)
        values(v_attempt,5,'local_whisper_cpp','whisper.cpp-v1.9.5-local',v_key) returning id into v_request;
      update private.job_attempt_provider_requests set outcome='FAILED',status_class='4XX',ended_at=now() where id=v_request;
      if (select state from private.provider_gate where gate_key=v_key)<>'CLOSED' then
        raise exception 'generic_rejection_tripped_gate'; end if;
    end;
    $$;
    select true;
    rollback;
  `,
  );
}
export function checkProviderGateUpgrade({ check, migration }) {
  check(
    "migration 54 preserves historical ledger and leaves account gates untouched",
    `
    begin;
    create temporary table old_requests (id uuid primary key, outcome text);
    do $$
    declare
      v_user uuid := gen_random_uuid();
      v_job uuid := gen_random_uuid();
      v_attempt uuid := gen_random_uuid();
      v_execution uuid := gen_random_uuid();
    begin
      insert into auth.users(id) values (v_user);
      perform private.set_job_transition_context('user','upgrade_fixture');
      insert into public.transcription_jobs(id,user_id,client_request_id)
        values(v_job,v_user,gen_random_uuid());
      perform private.clear_job_transition_context();
      insert into public.job_attempts(id,job_id,user_id,acquisition_id,execution_number,execution_id)
        values(v_attempt,v_job,v_user,gen_random_uuid(),1,v_execution);
      with inserted as (
        insert into private.job_attempt_provider_requests(
          job_attempt_id, request_index, provider, provider_model, outcome, status_class, ended_at
        ) values
          (v_attempt,0,'mock','fixture','RUNNING',null,null),
          (v_attempt,1,'mock','fixture','RUNNING',null,null),
          (v_attempt,2,'mock','fixture','SUCCEEDED','2XX',now()),
          (v_attempt,3,'mock','fixture','FAILED','429',now()),
          (v_attempt,4,'mock','fixture','UNCERTAIN','NETWORK',now())
        returning id, outcome
      ) insert into old_requests select * from inserted;
      insert into private.provider_gate(gate_key,state,blocked_until,reason,consecutive_failures,probe_execution_id,probe_started_at)
        values ('mock:fixture:account-a','HALF_OPEN',now(),'UNAVAILABLE',1,v_execution,now()),
               ('mock:fixture:account-b','OPEN',now() + interval '3 minutes','RATE_LIMITED',2,null,null);
    end $$;
    create temporary table old_gates as select * from private.provider_gate;
    ${migration}
    do $$
    begin
      if (select count(*) from private.job_attempt_provider_requests r join old_requests o using(id)
            where r.gate_key is null and r.outcome=o.outcome) <> 5 then
        raise exception 'migration changed historical ledger rows';
      end if;
      update private.job_attempt_provider_requests
        set outcome=case request_index when 0 then 'SUCCEEDED' else 'FAILED' end,
          status_class=case request_index when 0 then '2XX' else '429' end, ended_at=now()
        where id in (select id from old_requests) and outcome='RUNNING';
      -- A closed row is write-once (guard_japr_write): a replay must be refused and,
      -- because the trigger fires only on RUNNING -> terminal, can never re-close a gate.
      begin
        update private.job_attempt_provider_requests set outcome=outcome
          where id in (select id from old_requests);
        raise exception 'closed_historical_row_was_rewritten';
      exception when others then
        if sqlerrm <> 'provider_request_already_closed' then raise; end if;
      end;
      if exists(select * from private.provider_gate except select * from old_gates)
        or exists(select * from old_gates except select * from private.provider_gate)
        or (select count(*) from private.job_attempt_provider_requests r join old_requests o using(id)
          where r.gate_key is null and r.outcome <> 'RUNNING') <> 5 then
        raise exception 'historical close or replay mutated a gate or lost a request';
      end if;
    end $$;
    select true;
    rollback;
  `,
  );
}

export function checkProviderGateTriggerPrivileges({ check }) {
  check(
    "gate trigger is SECURITY DEFINER with empty search_path and no caller EXECUTE",
    `
    select p.prosecdef and p.proconfig @> array['search_path=""']
      and not has_function_privilege('anon',p.oid,'EXECUTE')
      and not has_function_privilege('authenticated',p.oid,'EXECUTE')
      and not has_function_privilege('service_role',p.oid,'EXECUTE')
      and not exists(select 1 from aclexplode(p.proacl) a
        where a.grantee=0 and a.privilege_type='EXECUTE')
      and not has_table_privilege('service_role','private.job_attempt_provider_requests','UPDATE')
    from pg_proc p where p.oid='private.complete_provider_gate_request()'::regprocedure
  `,
  );
}
