export function runAiSecurity({ sql, check, asUser, denial, a, b, ta, tb, ja, jb }) {
  const key = "50000000-0000-4000-8000-000000000001";
  const key2 = "50000000-0000-4000-8000-000000000002";
  const notes = (t = ta, k = key, rev = "0") =>
    `public.enqueue_ai_notes('${t}','${rev}','${k}','{"depth":"short","language":"en"}')`;
  const chat = (t = ta, k = key2, cid = "null", rev = "0") =>
    `public.enqueue_ai_chat('${t}','${rev}','${k}','{"question":"Synthetic question?","language":"en","mode":"chat"}',${cid})`;
  const stateQuery = `select md5(coalesce(string_agg(v::text,',' order by v::text),'')) from (
    select jsonb_build_array('jobs',to_jsonb(x)) v from public.ai_jobs x
    union all select jsonb_build_array('results',to_jsonb(x)) from public.ai_results x
    union all select jsonb_build_array('conversations',to_jsonb(x)) from public.ai_conversations x
    union all select jsonb_build_array('keys',to_jsonb(x)) from private.ai_idempotency_keys x
    union all select jsonb_build_array('windows',to_jsonb(x)) from private.ai_job_windows x
    union all select jsonb_build_array('usage',to_jsonb(x)) from private.ai_usage_days x
    union all select jsonb_build_array('days',to_jsonb(x)) from private.ai_global_usage_days x
    union all select jsonb_build_array('months',to_jsonb(x)) from private.ai_global_usage_months x
    union all select jsonb_build_array('consent',to_jsonb(x)) from private.ai_chat_users x
    union all select jsonb_build_array('pilot',to_jsonb(x)) from private.ai_pilot_users x
    union all select jsonb_build_array('attempts',to_jsonb(x)) from private.ai_attempts x
    union all select jsonb_build_array('leases',to_jsonb(x)) from private.ai_leases x
    union all select jsonb_build_array('transcripts',to_jsonb(x)) from public.transcripts x
    union all select jsonb_build_array('segments',to_jsonb(x)) from public.transcript_segments x
    union all select jsonb_build_array('revisions',to_jsonb(x)) from public.transcript_revisions x
    union all select jsonb_build_array('revision_segments',to_jsonb(x)) from public.transcript_revision_segments x
  ) s`;
  let negatives = 0;
  function reject(label, statement, message, user = a, code = "P0001") {
    const before = sql(stateQuery);
    sql(asUser(denial(statement, code, message), user));
    check(`${label}; SQLSTATE=${code}; exact AI state preserved`, stateQuery, before);
    negatives++;
  }
  check(
    "AI application role is non-owner, non-superuser, NOBYPASSRLS",
    asUser(
      "select not rolsuper and not rolbypassrls and row_security_active('public.ai_jobs') and current_user<>pg_get_userbyid((select relowner from pg_class where oid='public.ai_jobs'::regclass)) from pg_roles where rolname=current_user",
    ),
  );
  check(
    "default gates closed",
    asUser("select not public.ai_pilot_access() and not public.ai_chat_available()"),
  );
  reject("Notes missing pilot consent", `perform ${notes()}`, "ai_disabled");
  reject("Q&A missing approval/consent", `perform ${chat()}`, "ai_disabled");
  reject(
    "unauthenticated consent",
    "perform public.set_ai_chat_consent(true,'ai-chat-openai-v1')",
    "not_authenticated",
    "",
  );
  reject(
    "private consent table not writable",
    "update private.ai_chat_users set consent_version='ai-chat-openai-v1'",
    null,
    a,
    "42501",
  );
  reject(
    "worker claim unavailable to authenticated",
    "perform public.acquire_ai_job(gen_random_uuid())",
    null,
    a,
    "42501",
  );
  reject(
    "private enqueue base unavailable",
    `perform private.ai_pilot_enqueue_notes_base('${ta}','0','${key}','{}',false)`,
    null,
    a,
    "42501",
  );
  sql(`begin;
    update private.ai_settings set enabled=true;
    update private.ai_chat_settings set enabled=true;
    update private.ai_pilot_control set beta_starts_at=now()-interval '1 hour',beta_expires_at=now()+interval '167 hours';
    insert into private.ai_pilot_users(user_id,beta_approved_at) values('${a}',now()-interval '1 hour'),('${b}',now()-interval '1 hour');
    insert into private.ai_chat_users(user_id,approved_at) values('${a}',now()-interval '1 hour'),('${b}',now()-interval '1 hour');
    commit;`);
  reject("approval alone cannot enqueue Notes", `perform ${notes()}`, "ai_disabled");
  reject(
    "invalid beta consent version",
    "perform public.set_ai_beta_consent(true,'wrong')",
    "invalid_request",
  );
  // Persist only the synthetic caller's consent, via the real application RPC.
  for (const u of [a, b]) {
    sql(
      `begin;set local role authenticated;set local request.jwt.claim.sub='${u}';select public.set_ai_beta_consent(true,'ai-beta-openai-v1');commit;`,
    );
  }
  reject("beta consent does not imply chat consent", `perform ${chat()}`, "ai_disabled");
  reject("cross-user Notes transcript", `perform ${notes(tb)}`, "not_found");
  reject("stale Notes revision", `perform ${notes(ta, key, "1")}`, "revision_conflict");
  check(
    "Local Notes use the normal lease and retry path with zero monetary settlement",
    `begin;
    update private.ai_settings set policy_version='local-policy-v1';
    set local role authenticated;set local request.jwt.claim.sub='${a}';
    select ${notes()}->>'provider'='local';
    select count(*)=1 and bool_and(input_price=0 and output_price=0
      and attempt_cost_ceiling=0 and reserved_remaining=0) from public.ai_jobs;
    reset role;
    select admitted=1 and reserved_micro_usd=0 from private.ai_usage_days where user_id='${a}';
    set local role service_role;
    select public.acquire_ai_job('${key}')->>'model'='qwen3-4b-instruct-2507-q4_k_m';
    reset role;
    select set_config('test.local_ai_job',(select id::text from public.ai_jobs),true) is not null;
    set local role service_role;
    select public.open_ai_dispatch(current_setting('test.local_ai_job')::uuid,'${key}');
    select public.finish_ai_job(current_setting('test.local_ai_job')::uuid,'${key}','RATE_LIMITED');
    reset role;
    select status='RETRY' and reserved_remaining=0 and spent_micro_usd=0 from public.ai_jobs;
    select outcome='RETRY' and cost_micro_usd=0 from private.ai_attempts;
    update public.ai_jobs set available_at=now() where status='RETRY';
    set local role service_role;
    select public.acquire_ai_job('${key2}')->>'provider'='local';
    select public.open_ai_dispatch(current_setting('test.local_ai_job')::uuid,'${key2}');
    select public.finish_ai_job(current_setting('test.local_ai_job')::uuid,'${key2}','INVALID_OUTPUT');
    reset role;
    select status='FAILED' and error_code='ai_invalid_output' and spent_micro_usd=0 from public.ai_jobs;
    rollback;`,
    "t\nt\nt\nt\nt\nt\nt\nt\nt\nt\nt\nt\nt",
  );
  check(
    "Notes enqueue and duplicate key/logical request reuse one job",
    asUser(`
    select ${notes()}->>'id' = ${notes()}->>'id';
    select count(*)=1 from public.ai_jobs;
    select ${notes(ta, key2)}->>'id' = ${notes()}->>'id'`),
    "t\nt\nt",
  );
  for (const u of [a, b]) {
    sql(
      `begin;set local role authenticated;set local request.jwt.claim.sub='${u}';select public.set_ai_chat_consent(true,'ai-chat-openai-v1');commit;`,
    );
  }
  reject(
    "invalid chat consent version",
    "perform public.set_ai_chat_consent(true,'wrong')",
    "invalid_request",
  );
  reject("cross-user Q&A transcript", `perform ${chat(tb)}`, "not_found");
  reject(
    "stale Q&A revision rolls back conversation",
    `perform ${chat(ta, key2, "null", "1")}`,
    "revision_conflict",
  );
  // Leave two users' real queued chat jobs for RLS, read and revoke probes.
  for (const [u, t] of [
    [a, ta],
    [b, tb],
  ]) {
    sql(
      `begin;set local role authenticated;set local request.jwt.claim.sub='${u}';select ${chat(t)};commit;`,
    );
  }
  const jidA = sql(`select id from public.ai_jobs where user_id='${a}'`);
  const jidB = sql(`select id from public.ai_jobs where user_id='${b}'`);
  const cidB = sql(`select conversation_id from public.ai_jobs where user_id='${b}'`);
  // Use real enqueued snapshots, not invented source arrays: a valid citation
  // must fail if only its ID is replaced with another tenant's real segment.
  const sourceA = JSON.parse(
    sql(`select segments from private.ai_job_windows where job_id='${jidA}' and window_index=0`),
  );
  const sourceB = JSON.parse(
    sql(`select segments from private.ai_job_windows where job_id='${jidB}' and window_index=0`),
  );
  const segmentA = sourceA[0];
  const evidenceA = {
    segment_id: segmentA.id,
    segment_index: segmentA.index,
    quote: segmentA.text,
  };
  const groundedA = { text: segmentA.text, evidence: [evidenceA] };
  const chatOutput = {
    version: "chat-v1",
    language: "en",
    items: [{ ...groundedA, score: 90, evidence: [{ ...evidenceA, start_ms: segmentA.start_ms }] }],
  };
  const notesOutput = {
    version: "notes-v1",
    language: "en",
    summary: { depth: "short", items: [groundedA] },
    key_points: [],
    decisions: [],
    action_items: [],
    suggested_titles: ["Synthetic"],
    suggested_tags: [],
    chapters: [
      {
        title: "Synthetic",
        start_ms: segmentA.start_ms,
        end_ms: segmentA.end_ms,
        evidence: [evidenceA],
      },
    ],
  };
  const jsonLiteral = (value) => `'${JSON.stringify(value).replaceAll("'", "''")}'::jsonb`;
  for (const [name, output, options] of [
    ["ai_chat_ok", chatOutput, { language: "en", mode: "chat" }],
    ["ai_notes_ok", notesOutput, { language: "en", depth: "short" }],
  ]) {
    const foreign = JSON.parse(JSON.stringify(output).replaceAll(segmentA.id, sourceB[0].id));
    check(
      `${name} accepts own snapshot and rejects real foreign segment ID`,
      `select private.${name}(${jsonLiteral(output)},${jsonLiteral(sourceA)},${jsonLiteral(options)});
       select not private.${name}(${jsonLiteral(foreign)},${jsonLiteral(sourceA)},${jsonLiteral(options)})`,
      "t\nt",
    );
  }
  for (const u of [a, b]) {
    check(
      "AI jobs/conversations RLS select exactly own row",
      asUser(
        `select count(*)=1 and bool_and(user_id='${u}') from public.ai_jobs;select count(*)=1 and bool_and(user_id='${u}') from public.ai_conversations`,
        u,
      ),
      "t\nt",
    );
  }
  check("own Q&A RPC read", asUser(`select public.read_ai_job('${jidA}')->>'id'='${jidA}'`));
  check("cross-user Q&A RPC read NULL", asUser(`select public.read_ai_job('${jidB}') is null`));
  reject("cross-user conversation reference", `perform ${chat(ta, key, `'${cidB}'`)}`, "not_found");
  reject("cross-user cancellation", `perform public.cancel_ai_job('${jidB}')`, "not_found");
  for (const table of ["ai_jobs", "ai_results", "ai_conversations"]) {
    reject(
      `${table} INSERT forbidden`,
      `insert into public.${table} default values`,
      null,
      a,
      "42501",
    );
    reject(
      `${table} UPDATE forbidden`,
      `update public.${table} set user_id='${b}'`,
      null,
      a,
      "42501",
    );
    reject(`${table} DELETE forbidden`, `delete from public.${table}`, null, a, "42501");
  }
  reject(
    "idempotency key cannot change question",
    `perform public.enqueue_ai_chat('${ta}','0','${key2}','{"question":"Changed?","language":"en","mode":"chat"}')`,
    "idempotency_conflict",
  );
  check(
    "Q&A duplicate request creates no second conversation/job",
    asUser(
      `select ${chat()}->>'id'='${jidA}';select count(*)=1 from public.ai_jobs;select count(*)=1 from public.ai_conversations`,
    ),
    "t\nt\nt",
  );
  check(
    "consent withdrawal cancels own job, hides content and leaves B intact",
    asUser(
      `select not (public.set_ai_chat_consent(false,'ai-chat-openai-v1')->>'enabled')::boolean;select public.read_ai_job('${jidA}') is null;select count(*)=0 from public.ai_jobs`,
    ) + `\nselect status='QUEUED' from public.ai_jobs where id='${jidB}';`,
    "t\nt\nt\nt",
  );
  check(
    "withdrawal transaction rollback restored queue",
    `select count(*)=2 and bool_and(status='QUEUED') from public.ai_jobs`,
  );
  check(
    "identity session does not leak",
    "select auth.uid() is null and current_user='fixture_owner'",
  );
  check(
    "SECURITY DEFINER public AI entrypoints pin empty search_path",
    `select count(*)>0 and bool_and(prosecdef and 'search_path=""'=any(proconfig)) from pg_proc where pronamespace='public'::regnamespace and proname in ('enqueue_ai_chat','enqueue_ai_notes','set_ai_chat_consent','read_ai_job')`,
  );
  check(
    "temp shadow table cannot redirect qualified Q&A RPC",
    asUser(
      `create temp table ai_jobs(id uuid);select public.read_ai_job('${jidA}')->>'id'='${jidA}'`,
    ),
  );
  check(
    "later revision edit records history and rejects stale edit",
    asUser(`
    select public.edit_transcript_segment((select id from public.transcript_segments where transcript_id='${ta}'),0,'Later synthetic edit')->>'revision'='1';
    select public.edit_transcript_segment((select id from public.transcript_segments where transcript_id='${ta}'),0,'Stale edit')->>'code'='conflict';
    select count(*)=1 from public.transcript_revisions where transcript_id='${ta}'`),
    "t\nt\nt",
  );
  const foreignSegment = sql(
    `select id from public.transcript_segments where transcript_id='${tb}'`,
  );
  check(
    "revision history and details isolate two populated tenants",
    `begin;
    set local role authenticated;set local request.jwt.claim.sub='${a}';
    select public.edit_transcript_segment((select id from public.transcript_segments where transcript_id='${ta}'),0,'History A')->>'revision'='1';
    set local request.jwt.claim.sub='${b}';
    select public.edit_transcript_segment('${foreignSegment}',0,'History B')->>'revision'='1';
    set local request.jwt.claim.sub='${a}';
    select count(*)=1 and bool_and(user_id='${a}') from public.transcript_revisions;
    select count(*)=1 and bool_and(user_id='${a}') from public.transcript_revision_segments;
    select public.read_transcript_revisions('${jb}') is null;
    select public.read_transcript_revision_detail('${jb}','1') is null;
    select public.read_transcript_revision_detail('${ja}','1') is not null;
    ${denial(`perform public.restore_transcript_revision('${jb}','1','1')`, "P0001", "not_found")};
    ${denial(`perform public.replace_in_transcript('${jb}','History','forged','1')`, "P0001", "not_found")};
    reset role;
    select count(*)=2 and bool_and(revision=1) from public.transcript_revisions;
    select count(*)=2 and bool_and(text in ('History A','History B')) from public.transcript_segments;
    rollback;`,
    Array(9).fill("t").join("\n"),
  );
  for (const table of [
    "transcripts",
    "transcript_segments",
    "transcript_revisions",
    "transcript_revision_segments",
  ]) {
    for (const statement of [
      `insert into public.${table} default values`,
      `update public.${table} set user_id='${b}'`,
      `delete from public.${table}`,
    ]) {
      reject(`${table} direct DML ACL denied`, statement, null, a, "42501");
    }
  }
  for (const statement of [
    `perform public.edit_transcript_segment('${foreignSegment}',0,'forged')`,
    `perform public.read_transcript_page('${jb}')`,
    `perform public.read_transcript_revisions('${jb}')`,
    `perform public.read_transcript_revision_detail('${jb}','1')`,
    `perform public.restore_transcript_revision('${jb}','1','0')`,
    `perform public.replace_in_transcript('${jb}','Synthetic','forged','0')`,
  ]) {
    sql(asUser(denial(statement, "42501"), "", "anon"));
  }
  console.log("PASS anonymous editor/export/history RPC EXECUTE revoked; SQLSTATE=42501 (6 calls)");
  reject(
    "later revision cross-user segment cannot mutate history",
    `perform public.edit_transcript_segment('${foreignSegment}',0,'forged')`,
    "not_found",
  );
  const token = "60000000-0000-4000-8000-000000000001";
  // Worker capability tests are separate from authenticated authorization tests.
  check(
    "worker skips revoked A and claims only eligible B",
    `begin;
    update private.ai_chat_users set consented_at=null,consent_version=null where user_id='${a}';
    set local role service_role;
    select public.acquire_ai_job('${token}')->>'id'='${jidB}';
    rollback;`,
  );
  check(
    "worker wrong claim token cannot heartbeat or dispatch",
    `begin;
    update private.ai_chat_users set consented_at=null,consent_version=null where user_id='${a}';
    set local role service_role;
    select public.acquire_ai_job('${token}')->>'id'='${jidB}';
    select not public.heartbeat_ai_job('${jidB}','${key}');
    select not public.open_ai_dispatch('${jidB}','${key}');
    rollback;`,
    "t\nt\nt",
  );
  check(
    "worker cannot claim when both chat consents revoked",
    `begin;
    update private.ai_chat_users set consented_at=null,consent_version=null;
    set local role service_role;
    select public.acquire_ai_job('${token}') is null;
    rollback;`,
  );
  check(
    "worker skips cancelled A and claims queued B",
    `begin;
    set local role authenticated;set local request.jwt.claim.sub='${a}';
    do $$ begin perform public.cancel_ai_job('${jidA}');end $$;
    set local role service_role;
    select public.acquire_ai_job('${token}')->>'id'='${jidB}';
    rollback;`,
  );
  check(
    "worker cannot claim cancelled jobs",
    `begin;
    set local role authenticated;set local request.jwt.claim.sub='${a}';
    do $$ begin perform public.cancel_ai_job('${jidA}');end $$;
    set local request.jwt.claim.sub='${b}';
    do $$ begin perform public.cancel_ai_job('${jidB}');end $$;
    set local role service_role;
    select public.acquire_ai_job('${token}') is null;
    reset role;
    select count(*)=2 and bool_and(status='CANCELLED' and reserved_remaining=0) from public.ai_jobs;
    rollback;`,
    "t\nt",
  );
  check(
    "NULL worker token cannot heartbeat or dispatch and preserves claimed state",
    `begin;
    update private.ai_chat_users set consented_at=null,consent_version=null where user_id='${a}';
    set local role service_role;
    select public.acquire_ai_job('${token}')->>'id'='${jidB}';
    reset role;
    create temp table capability_state as ${stateQuery};
    set local role service_role;
    select not public.heartbeat_ai_job('${jidB}',null);
    select not public.open_ai_dispatch('${jidB}',null);
    reset role;
    with current_state as (${stateQuery}) select md5=(select md5 from capability_state) from current_state;
    rollback;`,
    "t\nt\nt\nt",
  );
  check(
    "withdrawal actually settles own queue without cancelling B",
    asUser(`
    do $$ begin perform public.set_ai_chat_consent(false,'ai-chat-openai-v1');end $$;
    reset role;
    select status='CANCELLED' and reserved_remaining=0 from public.ai_jobs where id='${jidA}';
    select status='QUEUED' and reserved_remaining>0 from public.ai_jobs where id='${jidB}'`),
    "t\nt",
  );
  check(
    "beta withdrawal hides existing chat and blocks Notes admission",
    asUser(`
    do $$ begin perform public.set_ai_beta_consent(false,'ai-beta-openai-v1');end $$;
    ${denial(`perform ${notes()}`, "P0001", "ai_disabled")};
    select public.read_ai_job('${jidA}') is null;
    select count(*)=0 from public.ai_jobs`),
    "t\nt",
  );
  // Withdrawal must block admission, including replay of a formerly valid key.
  sql(
    asUser(`
    do $$ begin perform public.set_ai_chat_consent(false,'ai-chat-openai-v1');end $$;
    ${denial(`perform ${chat()}`, "P0001", "ai_disabled")}`),
  );
  console.log("PASS Q&A withdrawal rejects enqueue/replay SQLSTATE=P0001 ai_disabled");
  // Owner creates terminal result fixtures, not a claim of provider completion.
  sql(`update public.ai_jobs set status='SUCCEEDED';
    insert into public.ai_results(job_id,user_id,content) select id,user_id,'{"synthetic":true}'::jsonb from public.ai_jobs;`);
  for (const u of [a, b]) {
    check(
      "result RLS exposes only own current-revision result",
      asUser(`select count(*)=1 and bool_and(user_id='${u}') from public.ai_results`, u),
    );
  }
  check(
    "stale transcript revision hides result via RLS and RPC",
    `begin;
    update public.transcripts set revision=revision+1 where id='${ta}';
    set local role authenticated;set local request.jwt.claim.sub='${a}';
    select count(*)=0 from public.ai_results;
    select public.read_ai_job('${jidA}')->'result'='null'::jsonb;
    rollback;`,
    "t\nt",
  );
  check(
    "AI state checks survive rollback of worker/revoke/stale scenarios",
    `select count(*)=2 and bool_and(status='SUCCEEDED' and attempts=0) from public.ai_jobs`,
  );
  console.log(
    `REAL_SQL_RLS_PASS scoped AI policies; negative state checks=${negatives}; identity remains emulated`,
  );
  console.log(
    "SKIP managed Auth/Storage/PostgREST, signed HTTP export and real provider I/O (all migrations apply; per-feature RLS tests exist only for the listed areas)",
  );
}
