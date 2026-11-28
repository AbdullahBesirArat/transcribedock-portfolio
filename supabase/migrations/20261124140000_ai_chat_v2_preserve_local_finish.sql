-- NOT APPLIED — requires explicit human approval
-- Restore the local-provider settlement rules on the chat-v2 finish body.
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
