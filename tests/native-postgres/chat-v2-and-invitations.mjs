export const finishAcl = `select json_build_array(proowner, proacl)::text from pg_proc
  where oid='public.finish_ai_job(uuid,uuid,text,jsonb,integer,integer)'::regprocedure`;

const json = (value) => `'${JSON.stringify(value).replaceAll("'", "''")}'::jsonb`;

export function runChatV2AndInvitations({ check, denial, a, ta, sa, sb }) {
  const claim = "51000000-0000-4000-8000-000000000001";
  const job = "current_setting('test.finish_job')::uuid";
  const setup = ({ enabled = false, provider = "mock", task = "chat", sourceEdit = false } = {}) => `
    begin;
    update private.ai_settings set enabled=true, chat_v2_enabled=${enabled},
      policy_version='${provider}-policy-v1';
    update private.ai_chat_settings set enabled=true;
    update private.ai_pilot_control set beta_starts_at=now()-interval '1 hour',
      beta_expires_at=now()+interval '167 hours';
    insert into private.ai_pilot_users(user_id,beta_approved_at) values ('${a}',now());
    insert into private.ai_chat_users(user_id,approved_at) values ('${a}',now());
    set local role authenticated;
    set local request.jwt.claim.sub='${a}';
    do $$
    begin
      perform public.set_ai_beta_consent(true,'ai-beta-openai-v1');
      perform public.set_ai_chat_consent(true,'ai-chat-openai-v1');
      ${sourceEdit ? `if (public.edit_transcript_segment('${sa}',0,repeat(chr(128512),600))->>'ok')
        is distinct from 'true' then raise exception 'fixture source edit failed'; end if;` : ""}
      perform set_config('test.finish_job', public.enqueue_ai_${task}(
        '${ta}','${sourceEdit ? 1 : 0}','${claim}',${json(task === "chat"
          ? { question: "Synthetic question?", language: "en", mode: "chat" }
          : { depth: "short", language: "en" })})->>'id',true);
    end $$;
    set local role service_role;
    select (public.acquire_ai_job('${claim}')->>'provider')='${provider}';
    select public.open_ai_dispatch(${job},'${claim}');
  `;
  const finish = (outcome, output = "null") =>
    `public.finish_ai_job(${job},'${claim}','${outcome}',${output},1,1)`;

  const citation = { segment_id: sa, segment_index: 0, start_ms: 0, quote: "Synthetic A" };
  const legacy = {
    version: "chat-v1",
    language: "en",
    items: [{ text: "Synthetic A", score: 90, evidence: [citation] }],
  };
  const v2 = {
    ...legacy,
    version: "chat-v2",
    items: legacy.items.map((item) => ({ ...item, part: null })),
    missing_parts: ["x", "x".repeat(300), "Synthetic B", "Another synthetic topic"]
      .map((label, index) => ({ part: `p${index + 1}`, label })),
  };
  // The v1 form remains under 64000 serialized bytes. Adding valid v2
  // labels crosses the limit without breaking any item or citation rules.
  const wideText = String.fromCodePoint(128512).repeat(600);
  const wideLegacy = {
    ...legacy,
    items: Array.from({ length: 8 }, (_, index) => ({
      text: wideText,
      score: 90,
      evidence: Array.from({ length: index === 0 ? 3 : 2 }, () => ({ ...citation, quote: wideText })),
    })),
  };
  const wideV2 = {
    ...wideLegacy,
    version: "chat-v2",
    items: wideLegacy.items.map((item) => ({ ...item, part: null })),
    missing_parts: v2.missing_parts.map(({ part }) => ({ part, label: wideText.slice(0, 600) })),
  };
  const answered = { ...v2.items[0], part: "p1" };
  const withItem = (item) => ({ ...v2, items: [item], missing_parts: [] });
  const withMissing = (...missing_parts) => ({ ...v2, missing_parts });
  const p2 = { part: "p2", label: "Synthetic topic" };
  for (const [label, enabled, payload, accepted = false, sourceEdit = false] of [
    ["v2 with flag off", false, v2],
    ["v2 with flag on and boundary labels/count", true, v2, true],
    ["five missing parts", true, { ...v2, missing_parts: [...v2.missing_parts, { part: "p1", label: "five" }] }],
    ["answered p1 with empty missing parts", true, withItem(answered), true],
    ["same part in answers and missing", true, { ...withMissing(p2), items: [{ ...answered, part: "p2" }] }],
    ["duplicate missing part ids", true, withMissing(p2, { ...p2, label: "Different wording" })],
    ["item omits part", true, withItem(legacy.items[0])],
    ["missing entry omits part", true, withMissing({ label: p2.label })],
    ["item has extra key", true, withItem({ ...answered, extra: true })],
    ...["p5", "P1", "", 1].flatMap((part) => [
      [`invalid item part ${JSON.stringify(part)}`, true, withItem({ ...answered, part })],
      [`invalid missing part ${JSON.stringify(part)}`, true, withMissing({ ...p2, part })],
    ]),
    ["null missing part", true, withMissing({ ...p2, part: null })],
    ["citation from another transcript", true, withItem({
      ...answered, evidence: [{ ...citation, segment_id: sb, quote: "Synthetic B" }],
    })],
    ["citation has wrong start_ms", true, withItem({
      ...answered, evidence: [{ ...citation, start_ms: 1 }],
    })],
    ["empty label", true, { ...v2, missing_parts: [{ part: "p1", label: "" }] }],
    ["301-character label", true, { ...v2, missing_parts: [{ part: "p1", label: "x".repeat(301) }] }],
    ["extra top-level key", true, { ...v2, extra: true }],
    ["wrong version", true, { ...v2, version: "chat-v3" }],
    ["oversize multibyte v2", true, wideV2, false, true],
    ["same multibyte items in v1 below the byte limit", true, wideLegacy, true, true],
    ["legacy v1 with flag off", false, legacy, true],
    ["legacy v1 with flag on", true, legacy, true],
    ["citation embedded in missing part", true, {
      ...v2, missing_parts: [{ part: "p1", label: "Synthetic A", evidence: [citation] }],
    }],
    ["item citation outside source", true, {
      ...v2, items: [{ ...v2.items[0], evidence: [{ ...citation, quote: "Absent quote" }] }],
    }],
    // The declared IDs carry the association, even when free text is identical.
    ["missing label can overlap a grounded item", true, {
      ...v2, items: [{ ...v2.items[0], part: "p1" }],
      missing_parts: [{ part: "p2", label: citation.quote }],
    }, true],
  ]) {
    const output = json(payload);
    check(
      `chat finish: ${label} => ${accepted ? "SUCCEEDED" : "ai_invalid_output"}`,
      `${setup({ enabled, sourceEdit })}
      select public.save_ai_window(${job},'${claim}',0,${json(sourceEdit ? wideLegacy : legacy)});
      select octet_length(${output}::text) ${payload === wideV2 ? ">" : "<="} 64000;
      select ${finish("SUCCEEDED", output)};
      reset role;
      select status='${accepted ? "SUCCEEDED" : "FAILED"}'
        and error_code is not distinct from ${accepted ? "null" : "'ai_invalid_output'"}
        from public.ai_jobs where id=${job};
      select ${accepted
        ? `exists(select 1 from public.ai_results where job_id=${job} and content=${output})`
        : `not exists(select 1 from public.ai_results where job_id=${job})`};
      rollback;`,
      "t\nt\nt\nt\nt\nt\nt",
    );
  }

  for (const [outcome, code] of [
    ["INVALID_OUTPUT", "ai_invalid_output"],
    ["COVERAGE_INCOMPLETE", "ai_coverage_incomplete"],
  ]) {
    check(
      `local finish: ${outcome} => ${code}`,
      `${setup({ provider: "local", task: "notes" })}
      select ${finish(outcome)};
      reset role;
      select status='FAILED' and error_code='${code}' and spent_micro_usd=0
        from public.ai_jobs where id=${job};
      rollback;`,
      "t\nt\nt\nt",
    );
  }
  check(
    "non-local finish: INVALID_OUTPUT raises invalid_request (P0001)",
    `${setup({ task: "notes" })}
    ${denial(`perform ${finish("INVALID_OUTPUT")}`, "P0001", "invalid_request")};
    reset role;
    select status='RUNNING' and error_code is null from public.ai_jobs where id=${job};
    rollback;`,
    "t\nt\nt",
  );

  runInvitationChecks({ check, denial });
}

function runInvitationChecks({ check, denial }) {
  const email = "invitee@example.test";
  const user = "11000000-0000-4000-8000-000000000001";
  const inviteOnly = "begin; update private.beta_access_settings set invite_only=true;";
  const issue = `do $$ begin
    perform set_config('test.beta_invitation',
      private.create_beta_invitation('${email}',1,'Native synthetic signup')::text,true);
  end $$;`;
  const invitation = "current_setting('test.beta_invitation')::jsonb";
  const inviteId = `(${invitation}->>'invitation_id')::uuid`;
  const token = `${invitation}->>'token'`;
  const signup = (address = email, inviteToken = null, id = user) => `
    insert into auth.users(id,email,raw_user_meta_data) values (
      '${id}','${address}',jsonb_build_object('fixture',true)
      ${inviteToken ? `|| jsonb_build_object('beta_invite_token',${inviteToken})` : ""})`;

  check(
    "invite gate: issued token redeems and is stripped from stored metadata",
    `${inviteOnly} ${issue} ${signup(email, token)};
    select email='${email}' and raw_user_meta_data='{"fixture":true}'::jsonb
      from auth.users where id='${user}';
    select redeemed_at is not null and redeemed_user_id='${user}' and email_hash is null
      from private.beta_invitations where id=${inviteId};
    rollback;`,
    "t\nt",
  );
  // An OAuth signup reaches this same auth.users insert without a token and is
  // rejected in invite-only mode, as the web layer expects. GoTrue is not run here.
  for (const [label, prepare, statement, expected = "beta_invitation_invalid"] of [
    ["missing token", inviteOnly, signup()],
    ["wrong email", `${inviteOnly} ${issue}`, signup("other@example.test", token)],
    ["expired token", `${inviteOnly} ${issue}
      update private.beta_invitations set created_at=now()-interval '2 hours',
        expires_at=now()-interval '1 hour' where id=${inviteId};`, signup(email, token)],
    ["revoked token", `${inviteOnly} ${issue}
      do $$ begin
        if not private.revoke_beta_invitation(${inviteId},'Native synthetic revoke') then
          raise exception 'fixture revocation failed';
        end if;
      end $$;`, signup(email, token)],
    ["already-redeemed token", `${inviteOnly} ${issue}
      ${signup(email, token, "11000000-0000-4000-8000-000000000002")};`, signup(email, token)],
    ["malformed token", inviteOnly, signup(email, "'tdbi_invalid'")],
    ["missing settings", "begin; delete from private.beta_access_settings;", signup(),
      "beta_access_unavailable"],
  ]) {
    check(
      `invite gate: ${label} raises ${expected} (P0001)`,
      `${prepare} ${denial(statement, "P0001", expected)};
      select not exists(select 1 from auth.users where id='${user}');
      rollback;`,
    );
  }
  check(
    "invite gate: open signup accepts a tokenless insert",
    `begin; update private.beta_access_settings set invite_only=false;
    ${signup()};
    select email='${email}' from auth.users where id='${user}';
    rollback;`,
  );
}
