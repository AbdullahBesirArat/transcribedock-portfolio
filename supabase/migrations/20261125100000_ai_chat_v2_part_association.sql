-- NOT APPLIED — requires explicit human approval
create or replace function private.ai_chat_v2_ok(p_output jsonb,p_source jsonb,p_options jsonb)
returns boolean language plpgsql immutable set search_path='' as $$
declare
  entry jsonb;
  part_id text;
  missing_ids text[] := array[]::text[];
  v1_items jsonb := '[]'::jsonb;
begin
  if p_output is null or jsonb_typeof(p_output)<>'object' or octet_length(p_output::text)>64000
    or not(p_output ?& array['version','language','items','missing_parts'])
    or (select count(*) from jsonb_object_keys(p_output))<>4
    or p_output->>'version' is distinct from 'chat-v2'
    or jsonb_typeof(p_output->'items')<>'array'
    or jsonb_typeof(p_output->'missing_parts')<>'array'
    or jsonb_array_length(p_output->'missing_parts')>4 then return false; end if;

  for entry in select value from jsonb_array_elements(p_output->'missing_parts') loop
    if jsonb_typeof(entry)<>'object' or not(entry ?& array['part','label'])
      or (select count(*) from jsonb_object_keys(entry))<>2
      or jsonb_typeof(entry->'part')<>'string'
      or (entry->>'part') not in ('p1','p2','p3','p4')
      or jsonb_typeof(entry->'label')<>'string'
      or char_length(entry->>'label') not between 1 and 300 then return false; end if;
    part_id := entry->>'part';
    if part_id=any(missing_ids) then return false; end if;
    missing_ids := array_append(missing_ids,part_id);
  end loop;

  for entry in select value from jsonb_array_elements(p_output->'items') loop
    if jsonb_typeof(entry)<>'object' or not(entry ?& array['text','score','evidence','part'])
      or (select count(*) from jsonb_object_keys(entry))<>4 then return false; end if;
    if entry->'part'<>'null'::jsonb then
      part_id := entry->>'part';
      if jsonb_typeof(entry->'part')<>'string' or part_id not in ('p1','p2','p3','p4')
        or part_id=any(missing_ids) then return false; end if;
    end if;
    v1_items := v1_items || jsonb_build_array(entry - 'part');
  end loop;

  -- Keep the v1 checks for language, citations, source binding and search mode.
  return private.ai_chat_ok(
    (p_output - 'missing_parts') || jsonb_build_object('version','chat-v1','items',v1_items),
    p_source,p_options
  );
exception when others then return false;
end $$;
revoke all on function private.ai_chat_v2_ok(jsonb,jsonb,jsonb) from public,anon,authenticated,service_role;
