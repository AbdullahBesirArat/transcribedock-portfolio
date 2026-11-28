// Optional SQL integration. No dotenv, npm dependencies, service or remote target.
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { once } from "node:events";
import fs from "node:fs";
import net from "node:net";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { runPaddleReviews, seedLegacyPaddleSubscription } from "../tests/native-postgres/paddle-reviews.mjs";
import { runAiSecurity } from "../tests/native-postgres/ai-security.mjs";
import { runCatalogInvariants } from "../tests/native-postgres/catalog-invariants.mjs";
import { runPaddleReviewReport } from "../tests/native-postgres/paddle-review-report.mjs";
import { runMediaAccessRateLimit } from "../tests/native-postgres/media-access-rate-limit.mjs";
import { finishAcl, runChatV2AndInvitations } from "../tests/native-postgres/chat-v2-and-invitations.mjs";
import {
  checkProviderGateUpgrade,
  checkProviderGateTriggerPrivileges,
  runProviderGate,
} from "../tests/native-postgres/provider-gate.mjs";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
assert.equal(process.argv[2], "--isolated-local", "Explicit --isolated-local opt-in required");
assert.ok(process.argv.length <= 4, "Unexpected target arguments rejected");
assert.equal(process.platform, "win32", "This runner requires Windows PostgreSQL binaries");
const bin = path.resolve(process.argv[3] ?? "C:/Program Files/PostgreSQL/15/bin");
const migrations = fs
  .readdirSync(path.join(root, "supabase/migrations"))
  .filter((name) => /^\d{14}_.*\.sql$/.test(name))
  .sort();
assert.ok(migrations.length >= 53, "Complete release chain required");
const temporaryRoot = path.join(root, ".tmp");
fs.mkdirSync(temporaryRoot, { recursive: true });
assert.equal(
  fs.realpathSync(temporaryRoot).toLowerCase(),
  temporaryRoot.toLowerCase(),
  "Scratch root must not redirect outside the checkout",
);
const scratch = fs.mkdtempSync(path.join(temporaryRoot, "postgres-backend-"));
const data = path.join(scratch, "data");
const passwordFile = path.join(scratch, "password");
const marker = path.join(scratch, "isolated-run.json");
const markerValue = JSON.stringify({ data, nonce: randomBytes(16).toString("hex") });
fs.writeFileSync(marker, markerValue, { flag: "wx" });
const env = { SystemRoot: process.env.SystemRoot, TEMP: scratch, TMP: scratch };
let server;
let port;
let checks = 0;
let cleanupPromise;
for (const [signal, code] of [
  ["SIGINT", 130],
  ["SIGTERM", 143],
]) {
  process.once(signal, () => {
    shutdown().then(
      () => process.exit(code),
      () => process.exit(1),
    );
  });
}
function run(exe, args, input, timeout = 30000) {
  const result = spawnSync(exe, args, {
    env,
    input,
    encoding: "utf8",
    windowsHide: true,
    timeout,
    maxBuffer: 4e6,
  });
  assert.equal(
    result.status,
    0,
    `${path.basename(exe)} exit=${result.status}: ${result.error?.code ?? ""}\n${result.stderr ?? ""}`,
  );
  return result.stdout.replaceAll("\r\n", "\n").trim();
}
function sql(query) {
  assert.equal(fs.readFileSync(marker, "utf8"), markerValue, "Cluster marker changed");
  return run(
    path.join(bin, "psql.exe"),
    [
      "-X",
      "-w",
      "-h",
      "127.0.0.1",
      "-p",
      String(port),
      "-U",
      "fixture_owner",
      "-d",
      "postgres",
      "-v",
      "ON_ERROR_STOP=1",
      "-Atq",
    ],
    query,
  );
}
function check(label, query, expected = "t") {
  assert.equal(sql(query), expected, label);
  console.log(`PASS ${++checks} ${label}`);
}
// Two genuinely separate PostgreSQL connections (separate psql processes), so
// the row lock in claim_transcription_job is exercised, not simulated.
function sqlAsync(query) {
  return new Promise((resolve) => {
    const child = spawn(
      path.join(bin, "psql.exe"),
      [
        "-X",
        "-w",
        "-h",
        "127.0.0.1",
        "-p",
        String(port),
        "-U",
        "fixture_owner",
        "-d",
        "postgres",
        "-v",
        "ON_ERROR_STOP=1",
        "-Atq",
      ],
      { env, windowsHide: true },
    );
    let stdout = "";
    let stderr = "";
    const timer = setTimeout(() => child.kill(), 30000);
    child.stdout.on("data", (d) => (stdout += d));
    child.stderr.on("data", (d) => (stderr += d));
    child.on("close", (status) => {
      clearTimeout(timer);
      resolve({ status, stdout: stdout.replaceAll("\r\n", "\n").trim(), stderr });
    });
    child.stdin.end(query);
  });
}
async function runClaimConcurrency() {
  const jc = "20000000-0000-4000-8000-000000000003";
  const asset = "60000000-0000-4000-8000-000000000001";
  sql(`begin; select private.set_job_transition_context('user','fixture');
    insert into public.transcription_jobs(id,user_id,client_request_id) values ('${jc}','${a}',gen_random_uuid());
    select private.clear_job_transition_context();
    insert into public.media_assets(id,user_id,job_id,bucket_id,file_extension,object_path,original_filename,content_type,declared_size_bytes,size_bytes,storage_object_id,upload_completed_at)
      values ('${asset}','${a}','${jc}','user-media','mp3','${a}/${jc}/${asset}.mp3','synthetic.mp3','audio/mpeg',1000,1000,gen_random_uuid(),now());
    select private.transition_job('${jc}','UPLOADING','user','fixture');
    select private.transition_job('${jc}','QUEUED','user','fixture');
    commit;`);
  const claim = (token, hold) =>
    `begin; set local role service_role;
     select public.claim_transcription_job('${jc}','${token}')->>'replayed';
     select pg_sleep(${hold}); commit;`;
  // The first session holds its row lock; the second must wait and then lose.
  const first = sqlAsync(claim("70000000-0000-4000-8000-000000000001", 2));
  await new Promise((resolve) => setTimeout(resolve, 700));
  const second = sqlAsync(claim("70000000-0000-4000-8000-000000000002", 0));
  const results = await Promise.all([first, second]);
  const winners = results.filter((r) => r.status === 0);
  const losers = results.filter((r) => r.status !== 0);
  assert.equal(
    winners.length,
    1,
    `exactly one concurrent claimant wins; ${results.map((r) => r.stderr.trim().slice(0, 200)).join(" | ")}`,
  );
  assert.equal(winners[0].stdout.split("\n")[0], "false", "winner is a fresh claim, not a replay");
  assert.equal(losers.length, 1, "exactly one concurrent claimant loses");
  assert.match(losers[0].stderr, /job_not_claimable/, "loser sees a non-QUEUED job");
  console.log(
    `PASS ${++checks} two separate connections: one claim wins, the other gets job_not_claimable`,
  );
  check(
    "concurrent claim leaves exactly one claim row for the winning token",
    `select count(*)=1 and bool_and(claim_token_hash=private.claim_token_hash(
       case when ${winners[0] === results[0]} then '70000000-0000-4000-8000-000000000001'::uuid
            else '70000000-0000-4000-8000-000000000002'::uuid end))
     from private.transcription_job_claims where job_id='${jc}'`,
  );
}
const a = "10000000-0000-4000-8000-000000000001";
const b = "10000000-0000-4000-8000-000000000002";
const ja = "20000000-0000-4000-8000-000000000001";
const jb = "20000000-0000-4000-8000-000000000002";
const ta = "30000000-0000-4000-8000-000000000001";
const tb = "30000000-0000-4000-8000-000000000002";
const sa = "40000000-0000-4000-8000-000000000001";
const sb = "40000000-0000-4000-8000-000000000002";
const asUser = (query, user = a, role = "authenticated") =>
  `begin; set local role ${role}; set local request.jwt.claim.sub='${user}'; ${query}; rollback;`;
const denial = (statement, state, message) => `do $$ begin
  begin ${statement}; exception when sqlstate '${state}' then
    ${message ? `if sqlerrm <> '${message}' then raise; end if;` : ""} return; end;
  raise exception 'expected SQLSTATE ${state}'; end $$`;
try {
  const password = randomBytes(32).toString("hex");
  fs.writeFileSync(passwordFile, password, { flag: "wx", mode: 0o600 });
  const version = run(path.join(bin, "postgres.exe"), ["--version"]);
  assert.match(version, /PostgreSQL\) 15\./);
  console.log(version);
  run(path.join(bin, "initdb.exe"), [
    "-D",
    data,
    "-U",
    "fixture_owner",
    "--pwfile",
    passwordFile,
    "--auth-host=scram-sha-256",
    "--auth-local=scram-sha-256",
    "--encoding=UTF8",
    "--no-locale",
  ]);
  fs.unlinkSync(passwordFile);

  const listener = net.createServer();
  listener.listen(0, "127.0.0.1");
  await once(listener, "listening");
  port = listener.address().port;
  await new Promise((resolve, reject) =>
    listener.close((error) => (error ? reject(error) : resolve())),
  );
  env.PGPASSWORD = password;
  const log = fs.openSync(path.join(scratch, "server.log"), "wx");
  try {
    server = spawn(
      path.join(bin, "postgres.exe"),
      [
        "-D",
        data,
        "-h",
        "127.0.0.1",
        "-p",
        String(port),
        "-c",
        "max_connections=10",
        "-c",
        "unix_socket_directories=",
        "-c",
        "logging_collector=off",
      ],
      { env, windowsHide: true, stdio: ["ignore", log, log] },
    );
  } finally {
    fs.closeSync(log);
  }
  await new Promise((resolve, reject) => {
    const deadline = Date.now() + 15000;
    const poll = () => {
      if (server.exitCode !== null)
        return reject(new Error("postgres exited before readiness; inspect task scratch"));
      const r = spawnSync(
        path.join(bin, "pg_isready.exe"),
        ["-h", "127.0.0.1", "-p", String(port)],
        { env, windowsHide: true, timeout: 2000 },
      );
      if (r.status === 0) return resolve();
      if (Date.now() >= deadline) return reject(new Error("postgres readiness timeout"));
      setTimeout(poll, 100);
    };
    server.once("error", reject);
    poll();
  });
  check(
    "authenticated cluster identity, path and loopback",
    `select current_user='fixture_owner' and current_setting('data_directory')='${data.replaceAll("\\", "/")}' and current_setting('listen_addresses')='127.0.0.1'`,
  );
  check(
    "HBA is SCRAM and local/loopback only",
    `select bool_and(auth_method='scram-sha-256' and (type='local' or address in ('127.0.0.1','::1'))) from pg_hba_file_rules where error is null`,
  );
  console.log(`ISOLATED server_pid=${server.pid} port=${port}; fresh cluster identity verified`);
  sql(fs.readFileSync(path.join(root, "tests/native-postgres/compat.sql"), "utf8"));
  for (const migration of migrations) {
    const body = fs.readFileSync(path.join(root, "supabase/migrations", migration), "utf8");
    // Roll back the fixture and rehearsal together, then install on the clean
    // cluster so the existing RLS and worker RPC checks see their normal setup.
    if (migration.startsWith("20261118120000_"))
      checkProviderGateUpgrade({ check, migration: body });
    const finishAclCheck = migration.startsWith("20261124140000_")
      ? "local settlement repair"
      : migration.startsWith("20261125100000_") ? "chat v2 part association" : null;
    const finishAclBefore = finishAclCheck ? sql(finishAcl) : null;
    if (migration.startsWith("20261124150000_")) seedLegacyPaddleSubscription(sql, b);
    sql(body);
    if (finishAclBefore !== null)
      check(`finish_ai_job owner and ACL preserved by ${finishAclCheck}`, finishAcl, finishAclBefore);
    console.log(`APPLIED ${migration}`);
  }
  sql(`begin; grant select,update,insert,delete on public.profiles to authenticated;
    insert into auth.users(id) values ('${a}');
    select private.set_job_transition_context('user','fixture');
    insert into public.transcription_jobs(id,user_id,client_request_id) values ('${ja}','${a}',gen_random_uuid()),('${jb}','${b}',gen_random_uuid());
    select private.clear_job_transition_context();
    insert into public.transcripts(id,job_id,user_id,execution_id,provider,provider_model,segment_count) values
      ('${ta}','${ja}','${a}',gen_random_uuid(),'mock','fixture',1),('${tb}','${jb}','${b}',gen_random_uuid(),'mock','fixture',1);
    insert into public.transcript_segments(id,transcript_id,user_id,segment_index,start_ms,end_ms,text) values
      ('${sa}','${ta}','${a}',0,0,1000,'Synthetic A'),('${sb}','${tb}','${b}',0,0,1000,'Synthetic B');
    insert into public.media_assets(id,user_id,job_id,bucket_id,file_extension,object_path,original_filename,content_type,declared_size_bytes)
      select id,user_id,job_id,'user-media','wav',user_id::text||'/'||job_id::text||'/'||id::text||'.wav','synthetic.wav','audio/wav',100
      from (values (gen_random_uuid(),'${a}'::uuid,'${ja}'::uuid),(gen_random_uuid(),'${b}'::uuid,'${jb}'::uuid)) v(id,user_id,job_id);
    commit;`);
  const baseline = sql(`select md5(string_agg(value::text,',' order by value::text)) from (
    select to_jsonb(p) value from public.profiles p union all select to_jsonb(s) from public.transcript_segments s
    union all select to_jsonb(t) from public.transcripts t) rows`);
  check(
    "owner would bypass RLS: negative control",
    `select count(*)=2 and not row_security_active('public.profiles') from public.profiles`,
  );
  for (const user of [a, b]) {
    check(
      "non-owner non-bypass role with active RLS",
      asUser(
        `select not rolsuper and not rolbypassrls and row_security_active('public.profiles') and row_security_active('public.transcript_segments') from pg_roles where rolname=current_user`,
        user,
      ),
    );
    for (const table of ["profiles", "transcription_jobs", "transcripts", "transcript_segments"]) {
      const key = table === "profiles" ? "id" : "user_id";
      check(
        `${table} own SELECT only`,
        asUser(`select count(*)=1 and bool_and(${key}='${user}') from public.${table}`, user),
      );
    }
  }
  check(
    "owner profile UPDATE",
    asUser(
      `with changed as (update public.profiles set updated_at=clock_timestamp() where id='${a}' returning *) select count(*)=1 from changed`,
    ),
  );
  check(
    "cross-user profile UPDATE zero rows",
    asUser(
      `with changed as (update public.profiles set updated_at=clock_timestamp() where id='${b}' returning *) select count(*)=0 from changed`,
    ),
  );
  check(
    "profile DELETE denied by absent policy",
    asUser(
      `with changed as (delete from public.profiles returning *) select count(*)=0 from changed`,
    ),
  );
  sql(asUser(denial(`insert into public.profiles(id) values(gen_random_uuid())`, "42501")));
  console.log(`PASS ${++checks} actual RLS INSERT SQLSTATE=42501`);
  sql(asUser(denial(`update public.profiles set id=gen_random_uuid() where id='${a}'`, "42501")));
  console.log(`PASS ${++checks} actual RLS ownership UPDATE SQLSTATE=42501`);
  for (const statement of [
    `insert into public.transcripts(job_id,user_id) values('${jb}','${a}')`,
    `update public.transcript_segments set text='forged' where id='${sb}'`,
    `delete from public.transcript_segments where id='${sb}'`,
  ]) {
    sql(asUser(denial(statement, "42501")));
    console.log(`PASS ${++checks} direct transcript write privilege denial SQLSTATE=42501`);
  }
  sql(
    denial(
      `insert into public.transcript_segments(transcript_id,user_id,segment_index,start_ms,end_ms,text) values('${tb}','${a}',1,0,1000,'forged')`,
      "23503",
    ),
  );
  console.log(`PASS ${++checks} composite FK rejects cross-tenant transcript SQLSTATE=23503`);
  sql(
    `begin; delete from public.transcripts where id='${tb}'; ` +
      denial(
        `insert into public.transcripts(job_id,user_id,execution_id,provider,provider_model,segment_count) values('${jb}','${a}',gen_random_uuid(),'mock','fixture',0)`,
        "23503",
      ) +
      "; rollback;",
  );
  console.log(`PASS ${++checks} composite FK rejects forged job ownership SQLSTATE=23503`);
  sql(
    denial(
      `insert into public.transcript_segments(transcript_id,user_id,segment_index,start_ms,end_ms,text) values('${ta}','${a}',1,1000,999,'invalid')`,
      "23514",
    ),
  );
  console.log(`PASS ${++checks} malformed timing rejects SQLSTATE=23514`);
  check(
    "own edit succeeds and stale version conflicts",
    asUser(`select (public.edit_transcript_segment('${sa}',0,'Edited A')->>'ok')::boolean;
    select public.edit_transcript_segment('${sa}',0,'Stale A')->>'code'`),
    "t\nconflict",
  );
  check(
    "idempotent edit leaves version/revision unchanged",
    asUser(`select public.edit_transcript_segment('${sa}',0,'Edited A')->>'revision';
    select public.edit_transcript_segment('${sa}',1,'Edited A')->>'revision'`),
    "1\n1",
  );
  sql(
    asUser(
      denial(`perform public.edit_transcript_segment('${sb}',0,'forged')`, "P0001", "not_found"),
    ),
  );
  console.log(`PASS ${++checks} cross-user edit RPC rejects not_found/P0001`);
  sql(
    asUser(
      denial(
        `perform public.edit_transcript_segment('${sa}',0,'forged')`,
        "P0001",
        "not_authenticated",
      ),
      "",
    ),
  );
  console.log(`PASS ${++checks} missing identity edit rejected`);
  check(
    "cross-user export page returns NULL",
    asUser(`select public.read_transcript_page('${jb}') is null`),
  );
  check(
    "own export page reflects edit and revision consistently",
    asUser(`select public.edit_transcript_segment('${sa}',0,'Export A')->>'revision';
    select (public.read_transcript_page('${ja}')->>'revision')='1' and public.read_transcript_page('${ja}')->'segments'->0->>'text'='Export A'`),
    "1\nt",
  );
  check(
    "denied and rolled-back operations preserve original state",
    `select count(*)=2 and bool_and(version=0 and text in ('Synthetic A','Synthetic B')) from public.transcript_segments`,
  );
  check(
    "profile denials preserve both identities",
    `select count(*)=2 and bool_and(id in ('${a}','${b}')) from public.profiles`,
  );
  check(
    "exact fixture state unchanged after denial/rollback matrix",
    `select md5(string_agg(value::text,',' order by value::text)) from (
    select to_jsonb(p) value from public.profiles p union all select to_jsonb(s) from public.transcript_segments s
    union all select to_jsonb(t) from public.transcripts t) rows`,
    baseline,
  );
  console.log(
    `REAL_SQL_RLS checks=${checks}; Auth identity emulated; migrations=${migrations.length}`,
  );
  // Release-chain invariants over all migrations (hard assertions, not logs).
  check(
    "every public table has RLS enabled and at least one explicit policy",
    `select not exists(select 1 from pg_class c where c.relnamespace='public'::regnamespace and c.relkind in ('r','p')
       and (not c.relrowsecurity or not exists(select 1 from pg_policy p where p.polrelid=c.oid)))`,
  );
  check(
    "private schema is unreachable for anon and authenticated (RLS-less tables stay unexposed)",
    `select not has_schema_privilege('anon','private','USAGE') and not has_schema_privilege('authenticated','private','USAGE')`,
  );
  check(
    "no SECURITY DEFINER function lacks an empty search_path or is executable by PUBLIC",
    `select not exists(select 1 from pg_proc p where p.pronamespace in ('public'::regnamespace,'private'::regnamespace)
       and p.prosecdef and (not coalesce(p.proconfig @> array['search_path=""'],false)
       or exists(select 1 from aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a where a.grantee=0 and a.privilege_type='EXECUTE')))`,
  );
  runChatV2AndInvitations({ check, denial, a, ta, sa, sb });
  runAiSecurity({ root, sql, check, asUser, denial, a, b, ta, tb, ja, jb });
  checkProviderGateTriggerPrivileges({ check });
  runProviderGate({ check, ja, a });
  runPaddleReviews({ sql, check, denial, a, b, ja });
  runCatalogInvariants({ root, sql, check });
  runPaddleReviewReport({ check, denial, a, b });
  runMediaAccessRateLimit({ check, denial, a, b, ja, jb });
  await runClaimConcurrency();
} finally {
  await shutdown();
}
function shutdown() {
  cleanupPromise ??= cleanup();
  return cleanupPromise;
}
async function cleanup() {
  if (fs.existsSync(passwordFile)) fs.unlinkSync(passwordFile);
  if (server && server.pid) {
    const stop = spawnSync(
      path.join(bin, "pg_ctl.exe"),
      ["-D", data, "-m", "fast", "-w", "-t", "15", "stop"],
      { env, windowsHide: true, encoding: "utf8", timeout: 20000 },
    );
    assert.equal(stop.status, 0, "controlled PostgreSQL shutdown failed; task scratch retained");
    if (server.exitCode === null) {
      let timer;
      try {
        await Promise.race([
          once(server, "exit"),
          new Promise((_, reject) => {
            timer = setTimeout(() => reject(new Error("postgres exit timeout")), 5000);
          }),
        ]);
      } finally {
        clearTimeout(timer);
      }
    }
    assert.equal(
      spawnSync(path.join(bin, "pg_ctl.exe"), ["-D", data, "status"], {
        env,
        windowsHide: true,
        timeout: 5000,
      }).status,
      3,
    );
    const open = await new Promise((resolve) => {
      const s = net.connect({ host: "127.0.0.1", port });
      s.once("connect", () => {
        s.destroy();
        resolve(true);
      });
      s.once("error", () => resolve(false));
      s.setTimeout(2000, () => {
        s.destroy();
        resolve(true);
      });
    });
    assert.equal(open, false, "listener remains after shutdown");
    console.log(
      `PASS teardown: direct server exited pid=${server.pid} exit=${server.exitCode}, pg_ctl status=3, loopback port=${port} closed`,
    );
  }
  delete env.PGPASSWORD;
  console.log(`Scratch retained (no credential file): ${path.relative(root, scratch)}`);
}
