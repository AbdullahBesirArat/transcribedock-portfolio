export function runMediaAccessRateLimit({ check, denial, a, b, ja, jb }) {
  const identity = (user) => `set local role authenticated; set local request.jwt.claim.sub='${user}';`;
  const consume = (job) => `public.consume_media_access('${job}')`;
  check("Media limiter allows 60 then denies within the same minute", `
    begin; ${identity(a)}
    select count(*) filter (where allowed)=60 from (
      select ${consume(ja)} as allowed from generate_series(1,60)
    ) attempts;
    select not ${consume(ja)};
    rollback;`, "t\nt");
  const full = `insert into private.media_access_limits values
    ('${a}', date_trunc('minute', now()), 60);`;
  check("Media limiter keeps user B independent of user A", `
    begin; ${full} ${identity(b)} select ${consume(jb)}; rollback;`);
  check("Media limiter resets after a previous minute", `
    begin; ${full}
    update private.media_access_limits set window_start=window_start-interval '1 minute';
    ${identity(a)} select ${consume(ja)};
    reset role; select requests=1 from private.media_access_limits where user_id='${a}';
    rollback;`, "t\nt");
  check("Media limiter denies anon (42501)",
    `set role anon; ${denial("select " + consume(ja), "42501")}`, "");
  check("Media limiter denies an authenticated caller using another owner's job",
    `begin; ${identity(b)} ${denial("select " + consume(ja), "P0001", "not_found")}; rollback;`, "");
}
