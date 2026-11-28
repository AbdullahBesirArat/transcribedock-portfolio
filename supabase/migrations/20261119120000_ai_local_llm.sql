-- Local jobs retain admission, lease, consent and token accounting. Their
-- reserved and settled monetary amounts are exactly zero.
alter table private.ai_model_policies
  drop constraint ai_model_policies_provider_check,
  drop constraint ai_model_policies_input_micro_usd_per_million_check,
  drop constraint ai_model_policies_output_micro_usd_per_million_check,
  add constraint ai_model_policies_provider_check check (provider in ('mock', 'openai', 'local')),
  add constraint ai_model_policies_prices_check check (
    (provider = 'local' and input_micro_usd_per_million = 0 and output_micro_usd_per_million = 0)
    or (provider <> 'local' and input_micro_usd_per_million between 1 and 1000000000
        and output_micro_usd_per_million between 1 and 1000000000)
  );

alter table public.ai_jobs
  drop constraint ai_jobs_input_price_check,
  drop constraint ai_jobs_output_price_check,
  drop constraint ai_jobs_attempt_cost_ceiling_check,
  add constraint ai_jobs_prices_check check (
    (provider = 'local' and input_price = 0 and output_price = 0 and attempt_cost_ceiling = 0)
    or (provider <> 'local' and input_price > 0 and output_price > 0
        and attempt_cost_ceiling between 1 and 50000)
  );

-- Operator selection through ai_settings.policy_version is still required.
insert into private.ai_model_policies (
  policy_version, provider, model, enabled, input_micro_usd_per_million,
  output_micro_usd_per_million, max_input_tokens, max_output_tokens, max_attempts
) values ('local-policy-v1','local','qwen3-4b-instruct-2507-q4_k_m',true,0,0,40000,2000,3);

-- Change only the ceiling guard in the existing admission functions. Preserve
-- the function owner, grants, search_path and all gating and source capture.
do $$
declare
  fn regprocedure;
  definition text;
  guard constant text := 'if ceiling not between 1 and 50000 then';
begin
  foreach fn in array array[
    'private.ai_pilot_enqueue_job_base(uuid,text,uuid)'::regprocedure,
    'private.ai_pilot_enqueue_notes_base(uuid,text,uuid,jsonb,boolean)'::regprocedure,
    'public.enqueue_ai_chat(uuid,text,uuid,jsonb,uuid)'::regprocedure,
    'public.enqueue_ai_translation(uuid,text,uuid,jsonb)'::regprocedure
  ] loop
    definition := pg_get_functiondef(fn);
    if (length(definition) - length(replace(definition, guard, ''))) <> length(guard) then
      raise exception 'Unexpected AI admission function body for %', fn;
    end if;
    execute replace(definition, guard,
      'if ceiling not between (case when policy.provider = ''local'' then 0 else 1 end) and 50000 then');
  end loop;
end $$;

-- Preserve exact worker validation errors for local jobs. Paid outcomes and
-- all finish-time capability, source, usage and output checks stay in place.
do $$
declare
  definition text := pg_get_functiondef(
    'public.finish_ai_job(uuid,uuid,text,jsonb,integer,integer)'::regprocedure
  );
  outcome_guard constant text :=
    'if v_outcome is null or v_outcome not in (''SUCCEEDED'',''FAILED'',''RATE_LIMITED'',''CANCELLED'') then raise exception ''invalid_request'';end if;';
  failure_branch constant text :=
    'elsif v_outcome=''FAILED'' then code:=case when conservative then ''ai_outcome_unknown'' else ''ai_provider_failed'' end;';
begin
  if (length(definition) - length(replace(definition, outcome_guard, ''))) <> length(outcome_guard)
    or (length(definition) - length(replace(definition, failure_branch, ''))) <> length(failure_branch)
  then
    raise exception 'Unexpected AI finish function body';
  end if;
  definition := replace(definition, outcome_guard, $body$
    if j.provider='local' and v_outcome in ('INVALID_OUTPUT','COVERAGE_INCOMPLETE') then
      code:=case v_outcome when 'INVALID_OUTPUT' then 'ai_invalid_output' else 'ai_coverage_incomplete' end;
      v_outcome:='FAILED';
    elsif v_outcome is null or v_outcome not in ('SUCCEEDED','FAILED','RATE_LIMITED','CANCELLED') then
      raise exception 'invalid_request';
    end if;
  $body$);
  execute replace(definition, failure_branch, $body$
    elsif v_outcome='FAILED' then
      code:=coalesce(code,case when conservative then 'ai_outcome_unknown' else 'ai_provider_failed' end);
  $body$);
end $$;
