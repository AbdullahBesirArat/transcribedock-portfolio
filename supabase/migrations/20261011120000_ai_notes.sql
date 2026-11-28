-- S10 AI Notes. Additive: the S09 queue, worker RPCs, leases, budgets and
-- accounting are reused. Widening a CHECK keeps every existing row valid and
-- reads no data; no committed migration file is edited.
alter table public.ai_jobs drop constraint ai_jobs_task_check;
alter table public.ai_jobs add constraint ai_jobs_task_check
  check (task in ('evidence_extract','ai_notes'));
alter table public.ai_jobs drop constraint ai_jobs_prompt_version_check;
alter table public.ai_jobs add constraint ai_jobs_prompt_version_check
  check (prompt_version in ('evidence-v1','notes-v1'));
alter table public.ai_jobs drop constraint ai_jobs_schema_version_check;
alter table public.ai_jobs add constraint ai_jobs_schema_version_check
  check (schema_version in ('evidence-v1','notes-v1'));
alter table public.ai_jobs drop constraint ai_jobs_error_code_check;
alter table public.ai_jobs add constraint ai_jobs_error_code_check
  check (error_code in ('ai_cancelled','ai_stale','ai_outcome_unknown','ai_invalid_output',
    'ai_usage_exceeded','ai_provider_failed','ai_retry_exhausted','ai_disabled','ai_coverage_incomplete'));

-- Options are operator-bounded: the client picks depth and language only.
alter table public.ai_jobs add column options jsonb not null default '{}'::jsonb
  check (jsonb_typeof(options)='object' and octet_length(options::text)<=200);
alter table public.ai_jobs add column options_key text not null default ''
  check (options_key ~ '^[a-z0-9:_-]{0,60}$');
alter table public.ai_jobs add column window_count integer not null default 1
  check (window_count between 1 and 40);
alter table public.ai_jobs add column windows_done integer not null default 0
  check (windows_done >= 0);
alter table public.ai_jobs add column coverage_segments integer not null default 0
  check (coverage_segments >= 0);
alter table public.ai_jobs add column superseded_at timestamptz;
alter table public.ai_jobs add constraint ai_jobs_windows_done_bound
  check (windows_done <= window_count);

-- Depth and language now belong to the logical request, so short and detailed
-- notes are distinct work. A superseded row releases its slot for regeneration.
alter table public.ai_jobs drop constraint ai_jobs_transcript_id_source_revision_task_prompt_version_s_key;
create unique index ai_jobs_logical_request_idx on public.ai_jobs
  (transcript_id, source_revision, task, prompt_version, schema_version, options_key)
  where superseded_at is null;

-- Ordered, bounded windows covering the whole transcript. The composite owner
-- foreign key makes a cross-owner window impossible by schema, not convention.
create table private.ai_job_windows (
  job_id uuid not null,
  user_id uuid not null,
  window_index integer not null check(window_index between 0 and 39),
  first_segment_index integer not null check(first_segment_index>=0),
  last_segment_index integer not null check(last_segment_index>=0),
  segment_count integer not null check(segment_count between 1 and 100),
  segments jsonb not null check(jsonb_typeof(segments)='array' and octet_length(segments::text)<=24000),
  status text not null default 'PENDING' check(status in ('PENDING','DONE')),
  result jsonb,
  primary key(job_id, window_index),
  check(last_segment_index >= first_segment_index),
  foreign key(job_id,user_id) references public.ai_jobs(id,user_id) on delete cascade
);
alter table private.ai_job_windows enable row level security;
create policy ai_windows_owner_select on private.ai_job_windows for select to authenticated
  using(user_id=(select auth.uid()));
revoke all on private.ai_job_windows from public,anon,authenticated,service_role;

-- Structured-output validation, independent of the TypeScript validator.
-- Grounding only: it proves every claim cites a real supplied segment and
-- quotes it exactly. It does not judge semantic truth.
create function private.ai_notes_ok(p_output jsonb, p_source jsonb, p_options jsonb)
returns boolean language plpgsql immutable set search_path='' as $$
declare item jsonb; evidence jsonb; segment jsonb; chapter jsonb; previous bigint:=-1;
  cited text; quoted boolean; depth text; max_items integer;
begin
  if p_output is null or jsonb_typeof(p_output)<>'object' or octet_length(p_output::text)>200000 then return false; end if;
  if not (p_output ?& array['version','language','summary','key_points','decisions','action_items','suggested_titles','suggested_tags','chapters'])
     or (select count(*) from jsonb_object_keys(p_output))<>9 then return false; end if;
  if p_output->>'version' is distinct from 'notes-v1' then return false; end if;
  if p_output->>'language' not in ('tr','en') then return false; end if;
  depth := coalesce(p_options->>'depth','standard');
  if depth not in ('short','standard','detailed') then return false; end if;
  if jsonb_typeof(p_output->'summary')<>'object'
     or not (p_output->'summary' ?& array['depth','items'])
     or (select count(*) from jsonb_object_keys(p_output->'summary'))<>2
     or p_output->'summary'->>'depth' is distinct from depth then return false; end if;
  max_items := case depth when 'short' then 3 when 'standard' then 7 else 14 end;
  if jsonb_typeof(p_output->'summary'->'items')<>'array'
     or jsonb_array_length(p_output->'summary'->'items') not between 1 and max_items then return false; end if;

  -- Every factual list shares one grounding rule.
  for item in
    select value from jsonb_array_elements(p_output->'summary'->'items')
    union all select value from jsonb_array_elements(p_output->'key_points')
    union all select value from jsonb_array_elements(p_output->'decisions')
    union all select value from jsonb_array_elements(p_output->'action_items')
  loop
    if jsonb_typeof(item)<>'object' or jsonb_typeof(item->'text')<>'string'
       or char_length(item->>'text') not between 1 and 600
       or jsonb_typeof(item->'evidence')<>'array'
       or jsonb_array_length(item->'evidence') not between 1 and 5 then return false; end if;
    for evidence in select value from jsonb_array_elements(item->'evidence') loop
      if jsonb_typeof(evidence)<>'object' or not(evidence ?& array['segment_id','segment_index','quote'])
         or (select count(*) from jsonb_object_keys(evidence))<>3
         or jsonb_typeof(evidence->'segment_id')<>'string' or jsonb_typeof(evidence->'quote')<>'string'
         or jsonb_typeof(evidence->'segment_index')<>'number'
         or char_length(evidence->>'quote') not between 1 and 600 then return false; end if;
      select s into segment from jsonb_array_elements(p_source) s where s->>'id'=evidence->>'segment_id';
      -- A wrong position is as invalid as a fabricated id.
      if segment is null or position(evidence->>'quote' in segment->>'text')=0
         or (segment->>'index')::integer<>(evidence->>'segment_index')::integer then return false; end if;
    end loop;
    -- An attributed person or deadline must be quoted from this item's own
    -- cited segments, so none of them can be invented.
    foreach cited in array array['owner','due','decided_by'] loop
      if item ? cited and jsonb_typeof(item->cited)<>'null' then
        if jsonb_typeof(item->cited)<>'string' or char_length(item->>cited) not between 1 and 120 then return false; end if;
        quoted := false;
        for evidence in select value from jsonb_array_elements(item->'evidence') loop
          select s into segment from jsonb_array_elements(p_source) s where s->>'id'=evidence->>'segment_id';
          if segment is not null and (position(item->>cited in segment->>'text')>0
             or segment->>'speaker' is not distinct from item->>cited) then quoted := true; end if;
        end loop;
        if not quoted then return false; end if;
      end if;
    end loop;
  end loop;

  -- Only the declared optional keys may appear on each item shape.
  if exists(select 1 from jsonb_array_elements(p_output->'summary'->'items') i
            where (select count(*) from jsonb_object_keys(i.value))<>2) then return false; end if;
  if exists(select 1 from jsonb_array_elements(p_output->'key_points') i
            where (select count(*) from jsonb_object_keys(i.value))<>2) then return false; end if;
  if exists(select 1 from jsonb_array_elements(p_output->'decisions') i
            where (select count(*) from jsonb_object_keys(i.value))<>3 or not (i.value ? 'decided_by')) then return false; end if;
  if exists(select 1 from jsonb_array_elements(p_output->'action_items') i
            where (select count(*) from jsonb_object_keys(i.value))<>4
               or not (i.value ?& array['owner','due'])) then return false; end if;

  if jsonb_typeof(p_output->'key_points')<>'array' or jsonb_array_length(p_output->'key_points')>20
     or jsonb_typeof(p_output->'decisions')<>'array' or jsonb_array_length(p_output->'decisions')>20
     or jsonb_typeof(p_output->'action_items')<>'array' or jsonb_array_length(p_output->'action_items')>20 then return false; end if;

  -- Suggestions carry no evidence, so they are bounded plain labels only.
  if jsonb_typeof(p_output->'suggested_titles')<>'array' or jsonb_array_length(p_output->'suggested_titles') not between 1 and 5
     or exists(select 1 from jsonb_array_elements(p_output->'suggested_titles') t
               where jsonb_typeof(t.value)<>'string' or char_length(t.value #>> '{}') not between 1 and 120) then return false; end if;
  if jsonb_typeof(p_output->'suggested_tags')<>'array' or jsonb_array_length(p_output->'suggested_tags')>10
     or exists(select 1 from jsonb_array_elements(p_output->'suggested_tags') t
               where jsonb_typeof(t.value)<>'string' or char_length(t.value #>> '{}') not between 1 and 40) then return false; end if;

  -- Chapters must land on real segment boundaries and move strictly forward.
  if jsonb_typeof(p_output->'chapters')<>'array' or jsonb_array_length(p_output->'chapters') not between 1 and 40 then return false; end if;
  for chapter in select value from jsonb_array_elements(p_output->'chapters') loop
    if jsonb_typeof(chapter)<>'object' or not(chapter ?& array['title','start_ms','end_ms','evidence'])
       or (select count(*) from jsonb_object_keys(chapter))<>4
       or jsonb_typeof(chapter->'title')<>'string' or char_length(chapter->>'title') not between 1 and 120
       or jsonb_typeof(chapter->'start_ms')<>'number' or jsonb_typeof(chapter->'end_ms')<>'number'
       or (chapter->>'start_ms')::bigint >= (chapter->>'end_ms')::bigint
       or (chapter->>'start_ms')::bigint <= previous then return false; end if;
    previous := (chapter->>'start_ms')::bigint;
    if not exists(select 1 from jsonb_array_elements(p_source) s where (s->>'start_ms')::bigint=(chapter->>'start_ms')::bigint)
       or not exists(select 1 from jsonb_array_elements(p_source) s where (s->>'end_ms')::bigint=(chapter->>'end_ms')::bigint) then return false; end if;
    if jsonb_typeof(chapter->'evidence')<>'array' or jsonb_array_length(chapter->'evidence') not between 1 and 5 then return false; end if;
    for evidence in select value from jsonb_array_elements(chapter->'evidence') loop
      if jsonb_typeof(evidence)<>'object' or not(evidence ?& array['segment_id','segment_index','quote'])
         or (select count(*) from jsonb_object_keys(evidence))<>3 then return false; end if;
      select s into segment from jsonb_array_elements(p_source) s where s->>'id'=evidence->>'segment_id';
      if segment is null or position(evidence->>'quote' in segment->>'text')=0
         or (segment->>'index')::integer<>(evidence->>'segment_index')::integer then return false; end if;
    end loop;
  end loop;
  return true;
exception when others then return false;
end $$;

-- The whole transcript is captured as ordered windows. Coverage is asserted,
-- never assumed, and an uncoverable transcript is refused rather than truncated.
create function public.enqueue_ai_notes(p_transcript_id uuid, p_expected_revision text,
  p_idempotency_key uuid, p_options jsonb, p_force boolean default false)
returns jsonb language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); t public.transcripts; j public.ai_jobs; cfg private.ai_settings;
  policy private.ai_model_policies; depth text; language text; key text; existing uuid;
  source jsonb; total integer; bytes integer; windows integer:=0; covered integer:=0;
  idx integer:=0; window_rows jsonb:=jsonb_build_array(); current jsonb:=jsonb_build_array();
  current_bytes integer:=0; first_index integer; seg jsonb; ceiling bigint; budget bigint;
  input_units integer; d date:=(now() at time zone 'UTC')::date;
begin
  if u is null then raise exception 'not_authenticated'; end if;
  perform 1 from public.profiles where id=u for update;
  if not found or not public.account_is_active() then raise exception 'account_deleting'; end if;
  select * into t from public.transcripts where id=p_transcript_id and user_id=u for update;
  if not found then raise exception 'not_found'; end if;
  select * into cfg from private.ai_settings where singleton for update;
  if not cfg.enabled then raise exception 'ai_disabled'; end if;
  if p_expected_revision is null or p_expected_revision !~ '^(0|[1-9][0-9]{0,18})$' or p_idempotency_key is null
     then raise exception 'invalid_request'; end if;
  depth := coalesce(p_options->>'depth','standard');
  language := coalesce(p_options->>'language','en');
  if depth not in ('short','standard','detailed') or language not in ('tr','en')
     or p_options is null or jsonb_typeof(p_options)<>'object'
     or (select count(*) from jsonb_object_keys(p_options))>2 then raise exception 'invalid_request'; end if;
  key := 'notes:'||depth||':'||language;

  select job.* into j from private.ai_idempotency_keys k join public.ai_jobs job on job.id=k.job_id
    where k.user_id=u and k.key=p_idempotency_key;
  if found then
    if j.transcript_id<>t.id or j.source_revision::text<>p_expected_revision or j.options_key<>key
      then raise exception 'idempotency_conflict'; end if;
    return private.ai_job_json(j);
  end if;
  if t.revision::text<>p_expected_revision then raise exception 'revision_conflict'; end if;

  select id into existing from public.ai_jobs where transcript_id=t.id and source_revision=t.revision
    and task='ai_notes' and prompt_version='notes-v1' and schema_version='notes-v1'
    and options_key=key and superseded_at is null;
  if existing is not null then
    select * into j from public.ai_jobs where id=existing;
    -- Regeneration must be explicit, and only a settled request may be replaced.
    if not p_force then
      insert into private.ai_idempotency_keys values(u,p_idempotency_key,j.id);
      return private.ai_job_json(j);
    end if;
    if j.status not in ('SUCCEEDED','FAILED','CANCELLED','STALE') then raise exception 'ai_in_progress'; end if;
    update public.ai_jobs set superseded_at=now(), updated_at=now() where id=j.id;
  end if;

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
  input_units := octet_length(source::text) + 4096*windows;
  if input_units > policy.max_input_tokens*windows then raise exception 'ai_source_too_large'; end if;
  ceiling := ceil((input_units::numeric*policy.input_micro_usd_per_million
    + (policy.max_output_tokens::numeric*windows)*policy.output_micro_usd_per_million)/1000000)::bigint;
  if ceiling not between 1 and 50000 then raise exception 'ai_budget_limit'; end if;
  budget := ceiling*policy.max_attempts;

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
      options,options_key,window_count,coverage_segments)
    values(u,t.id,t.revision,'ai_notes',p_idempotency_key,
      encode(extensions.digest(source::text,'sha256'),'hex'),'notes-v1','notes-v1',
      policy.policy_version,policy.provider,policy.model,policy.input_micro_usd_per_million,
      policy.output_micro_usd_per_million,policy.max_input_tokens,policy.max_output_tokens,
      policy.max_attempts,ceiling,budget,d,
      jsonb_build_object('depth',depth,'language',language),key,windows,covered)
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

-- One reader serves both tasks: the notes fields are additive.
create or replace function private.ai_job_json(j public.ai_jobs) returns jsonb language sql stable set search_path='' as $$
  select jsonb_build_object('id',j.id,'transcript_id',j.transcript_id,'revision',j.source_revision::text,
    'task',j.task,'status',j.status,'attempts',j.attempts,'prompt_version',j.prompt_version,
    'schema_version',j.schema_version,'provider',j.provider,'model',j.model,
    'spent_micro_usd',j.spent_micro_usd::text,'error_code',j.error_code,
    'stale',coalesce((select t.revision<>j.source_revision from public.transcripts t where t.id=j.transcript_id),true),
    'created_at',j.created_at,'updated_at',j.updated_at,
    'options',j.options,'window_count',j.window_count,'windows_done',j.windows_done,
    'coverage_segments',j.coverage_segments,'superseded',(j.superseded_at is not null))
$$;

-- Notes claim the same lease as S09 and additionally receive their windows.
create or replace function public.acquire_ai_job(p_claim_token uuid) returns jsonb language plpgsql security definer set search_path='' as $$
declare j public.ai_jobs; cfg private.ai_settings; source jsonb; expired private.ai_leases; windows jsonb;
begin
  if p_claim_token is null then raise exception 'invalid_request'; end if;
  select * into j from public.ai_jobs where (status in ('QUEUED','RETRY') and available_at<=now())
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

-- Per-window partial results, validated against that window's own segments.
create function public.save_ai_window(p_job_id uuid, p_claim_token uuid, p_window_index integer, p_output jsonb)
returns boolean language plpgsql security definer set search_path='' as $$
declare j public.ai_jobs; l private.ai_leases; w private.ai_job_windows;
begin
  select * into j from public.ai_jobs where id=p_job_id;
  if not found or j.task<>'ai_notes' then return false; end if;
  perform 1 from public.profiles where id=j.user_id for update;
  perform 1 from public.transcripts where id=j.transcript_id for update;
  select * into j from public.ai_jobs where id=p_job_id for update;
  select * into l from private.ai_leases where job_id=j.id;
  if j.status<>'RUNNING' or l.job_id is null or l.expires_at<=now() or not l.dispatched
     or p_claim_token is null or l.claim_hash is distinct from extensions.digest(p_claim_token::text,'sha256')
     then return false; end if;
  select * into w from private.ai_job_windows where job_id=j.id and window_index=p_window_index for update;
  if not found or w.status='DONE' then return false; end if;
  if not private.ai_notes_ok(p_output,w.segments,j.options) then return false; end if;
  update private.ai_job_windows set status='DONE',result=p_output where job_id=j.id and window_index=p_window_index;
  update public.ai_jobs set windows_done=(select count(*) from private.ai_job_windows
    where job_id=j.id and status='DONE'),updated_at=now() where id=j.id;
  return true;
end $$;

-- Publication re-checks the revision, the coverage and the grounding of the
-- merged result against the union of every window's segments.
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
  if not private.ai_enabled() then v_outcome:='FAILED';code:='ai_disabled';
  elsif not exists(select 1 from public.transcripts where id=j.transcript_id and revision=j.source_revision) then
    v_outcome:='STALE';code:='ai_stale';
  elsif exists(select 1 from public.account_deletion_requests where user_id=j.user_id) then
    v_outcome:='CANCELLED';code:='ai_cancelled';
  elsif v_outcome='SUCCEEDED' then
    if conservative then v_outcome:='FAILED';code:='ai_usage_exceeded';
    elsif j.task='ai_notes' then
      select count(*),coalesce(sum(segment_count),0) into done,covered
        from private.ai_job_windows where job_id=j.id and status='DONE';
      if done<>j.window_count or covered<>j.coverage_segments then v_outcome:='FAILED';code:='ai_coverage_incomplete';
      else
        select jsonb_agg(s order by (s->>'index')::integer) into source
          from private.ai_job_windows w, jsonb_array_elements(w.segments) s where w.job_id=j.id;
        if not private.ai_notes_ok(p_output,source,j.options) then v_outcome:='FAILED';code:='ai_invalid_output';end if;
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

-- Reopening the editor must restore the notes the owner already has, including
-- a stale one, so a reload never hides existing work or invites a duplicate
-- paid generation. Staleness is withheld exactly as read_ai_job withholds it.
create function public.latest_ai_notes(p_transcript_id uuid) returns jsonb language sql stable security definer set search_path='' as $$
  select private.ai_job_json(j)||jsonb_build_object('result',
      case when j.status='SUCCEEDED' and t.revision=j.source_revision then r.content else null end)
    from public.ai_jobs j
    join public.transcripts t on t.id=j.transcript_id
    left join public.ai_results r on r.job_id=j.id
    where j.transcript_id=p_transcript_id and j.user_id=auth.uid()
      and j.task='ai_notes' and j.superseded_at is null
    order by j.created_at desc, j.id desc
    limit 1
$$;

revoke all on function private.ai_notes_ok(jsonb,jsonb,jsonb) from public,anon,authenticated,service_role;
revoke all on function public.latest_ai_notes(uuid) from public,anon,authenticated,service_role;
grant execute on function public.latest_ai_notes(uuid) to authenticated;
revoke all on function public.enqueue_ai_notes(uuid,text,uuid,jsonb,boolean),
  public.save_ai_window(uuid,uuid,integer,jsonb) from public,anon,authenticated,service_role;
grant execute on function public.enqueue_ai_notes(uuid,text,uuid,jsonb,boolean) to authenticated;
grant execute on function public.save_ai_window(uuid,uuid,integer,jsonb) to service_role;
