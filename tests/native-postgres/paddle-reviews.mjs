const legacy = "sub_" + "c".repeat(24);

export function seedLegacyPaddleSubscription(sql, legacyUser) {
  sql(`
    insert into auth.users(id) values ('${legacyUser}');
    insert into public.billing_subscriptions(
      paddle_subscription_id, user_id, paddle_customer_id, paddle_product_id, paddle_price_id,
      status, last_event_id, last_event_type, last_event_occurred_at
    ) values ('${legacy}', '${legacyUser}', 'ctm_cccccccccccccccccccccccc',
      'pro_cccccccccccccccccccccccc', 'pri_cccccccccccccccccccccccc', 'canceled',
      'evt_legacyfixture', 'subscription.created', now());`);
}

export function runPaddleReviews({ sql, check, denial, a, b, ja }) {
  const sub = "sub_" + "a".repeat(24);
  const otherSub = "sub_" + "b".repeat(24);
  const price = "pri_" + "a".repeat(24);
  const product = "pro_" + "a".repeat(24);
  sql(`
    update auth.users set email_confirmed_at=now() where id in ('${a}', '${b}');
    select private.configure_billing_plan_contract('${price}', '${product}', 'starter', 'month', 'review-fixture');
    insert into public.billing_subscriptions(paddle_subscription_id, user_id, paddle_customer_id,
      paddle_product_id, paddle_price_id, status, billing_interval, current_period_start,
      current_period_end, last_event_id, last_event_type, last_event_occurred_at)
    values ('${sub}', '${a}', 'ctm_aaaaaaaaaaaaaaaaaaaaaaaa', '${product}', '${price}',
      'active', 'month', date_trunc('day', now()), date_trunc('day', now()) + interval '2 days', 'evt_reviewfixture', 'subscription.created', now()),
      ('${otherSub}', '${b}', 'ctm_bbbbbbbbbbbbbbbbbbbbbbbb', '${product}', '${price}',
      'active', 'month', date_trunc('day', now()), date_trunc('day', now()) + interval '2 days', 'evt_reviewfixture', 'subscription.created', now());
    insert into private.paddle_credit_transactions(transaction_id, subscription_id, price_id,
      period_start, period_end, currency, total_minor, granted_seconds)
    select 'txn_review', paddle_subscription_id, paddle_price_id, current_period_start, current_period_end,
      'USD', 1000, 18000 from public.billing_subscriptions where paddle_subscription_id = '${sub}'
    union all
    select 'txn_other', paddle_subscription_id, paddle_price_id, current_period_start, current_period_end,
      'USD', 1000, 18000 from public.billing_subscriptions where paddle_subscription_id = '${otherSub}';
    with bucket as (
      insert into private.billing_credit_periods(user_id, subscription_id, period_start, period_end)
      select user_id, paddle_subscription_id, current_period_start, current_period_end
      from public.billing_subscriptions where paddle_subscription_id = '${sub}' returning id
    )
    insert into private.billing_job_credits(job_id, user_id, period_id, seconds, state, contract_version)
    select '${ja}', '${a}', id, 400, 'CONSUMED', 'review-fixture' from bucket;`);
  const entitlement = `select private.resolve_billing_entitlement('${a}')::text`;
  const credits = "select jsonb_agg(to_jsonb(c) order by job_id)::text from private.billing_job_credits c";
  const before = sql(entitlement);
  const jobCredits = sql(credits);
  const event = (id, adjustment, day, status, action = "refund", type = "full", txn = "txn_review", amount = "1000") =>
    `select public.apply_paddle_adjustment_event('evt_review${id}', 'adjustment.updated', now(),
      '2026-01-${day}', '${adjustment}', '${txn}', '${action}', '${status}', '${type}', 'USD', '${amount}')`;
  check("Paddle review fixture is eligible", `${entitlement} like '%"eligible": true%'`);
  check("Paddle pending is evidence", event("pending", "pending", "01", "pending_approval"), "recorded");
  check("Paddle rejected is evidence", event("rejected", "rejected", "01", "rejected"), "recorded");
  check("Paddle pure evidence has no review", "select count(*)=0 from private.paddle_adjustment_reviews");
  const approved = event("approved", "refund", "02", "approved");
  check("Paddle approved refund requires review", approved, "review_required");
  check("Paddle entitlement JSON is byte-identical", entitlement, before);
  check("Paddle existing job credits are byte-identical", credits, jobCredits);
  check("Paddle redelivery is duplicate", approved, "duplicate");
  check("Paddle older version is stale", event("older", "refund", "01", "pending_approval"), "stale");
  check("Paddle stale leaves newer snapshot", "select status from private.paddle_adjustments where adjustment_id='refund'", "approved");
  check("Paddle review belongs to persisted tenant only",
    `select count(*)=1 and bool_and(user_id='${a}') from private.paddle_adjustment_reviews`);
  check("Paddle rebinding to another tenant quarantines the event",
    event("rebind", "refund", "03", "approved", "refund", "full", "txn_other"), "conflict");
  check("Paddle rebinding leaves original review and other tenant untouched",
    `select count(*)=1 and bool_and(user_id='${a}' and transaction_id='txn_review')
    from private.paddle_adjustment_reviews`);
  check("Paddle unknown transaction remains unresolved", event("unknown", "unknown", "01", "approved", "refund", "full", "missing"), "unresolved_user");
  check("Paddle legacy subscription mirror exists without a transaction",
    `select exists(select 1 from public.billing_subscriptions where paddle_subscription_id='${legacy}')
      and not exists(select 1 from private.paddle_credit_transactions where subscription_id='${legacy}')`);
  check("Paddle legacy subscription without transaction evidence remains unresolved",
    event("legacy", "legacy", "01", "approved", "refund", "full", legacy), "unresolved_user");
  check("Paddle ordered old", event("order1", "ordered", "01", "pending_approval"), "recorded");
  check("Paddle ordered new", event("order2", "ordered", "02", "credited"), "review_required");
  check("Paddle reordered new", event("order3", "reordered", "02", "credited"), "review_required");
  check("Paddle reordered old", event("order4", "reordered", "01", "pending_approval"), "stale");
  check("Paddle ordering converges on same evidence and review state", `
    select (to_jsonb(x)-'adjustment_id')=(to_jsonb(y)-'adjustment_id')
      and (r.status,r.reason,r.user_id)=(s.status,s.reason,s.user_id)
    from private.paddle_adjustments x join private.paddle_adjustment_reviews r using(adjustment_id)
    cross join private.paddle_adjustments y join private.paddle_adjustment_reviews s
      on s.adjustment_id=y.adjustment_id
    where x.adjustment_id='ordered' and y.adjustment_id='reordered'`);
  check("Paddle reversal requires review", event("rev", "rev", "01", "reversed", "chargeback_reverse"), "review_required");
  check("Paddle warning requires review", event("warning", "warning", "01", "pending_approval", "chargeback_warning"), "review_required");
  check("Paddle partial requires review", event("partial", "partial", "01", "rejected", "refund", "partial"), "review_required");
  const resolve = "select public.resolve_paddle_adjustment_review('refund', 'Reviewed with support')";
  check("Paddle service role can list reviews", "set role service_role; select count(*)>0 from public.list_open_paddle_adjustment_reviews(2)");
  check("Paddle service role can resolve", `set role service_role; ${resolve}`, "resolved");
  check("Paddle resolution is idempotent", `set role service_role; ${resolve}`, "already_resolved");
  check("Paddle repeat preserves first resolution note",
    "select resolved_note from private.paddle_adjustment_reviews where adjustment_id='refund'", "Reviewed with support");
  check("Paddle refuses blank resolution note",
    `set role service_role; ${denial("select public.resolve_paddle_adjustment_review('refund', ' ')", "P0001", "invalid_request")}`, "");
  check("Paddle changed later snapshot reopens", event("reopen", "refund", "03", "credited", "refund", "full", "txn_review", "900"), "review_required");
  check("Paddle reopened review is open", "select status from private.paddle_adjustment_reviews where adjustment_id='refund'", "open");
  check("Paddle revised review lifecycle leaves credits byte-identical", credits, jobCredits);
  check("Paddle revised review lifecycle leaves entitlement byte-identical", entitlement, before);
  check("Paddle contradictory version quarantined", event("conflict", "refund", "03", "credited"), "conflict");
  check("Paddle quarantine retries remain conflicts", event("conflict", "refund", "03", "credited"), "conflict");
  for (const role of ["anon", "authenticated"]) {
    for (const [label, query] of [
      ["list", "select * from public.list_open_paddle_adjustment_reviews(1)"],
      ["resolve", resolve],
      ["apply", approved],
      ...["paddle_adjustment_reviews", "paddle_adjustments", "paddle_credit_transactions",
        "paddle_adjustment_quarantine", "paddle_adjustment_reversals"].map(table => [table, `select * from private.${table}`]),
    ]) {
      check(`Paddle ${role} denied ${label} (42501)`, `set role ${role}; ${denial(query, "42501")}`, "");
    }
  }
  for (const mutation of [
    "update private.paddle_credit_transactions set reversed_seconds=1",
    "update private.paddle_credit_transactions set fully_reversed=true",
    "insert into private.paddle_adjustment_reversals(event_id, adjustment_id, intended_reversal_seconds, deficit_seconds, reserved_seconds) values ('disabled','refund',1,0,0)",
  ]) {
    check(`Paddle disabled reversal write rejected (23514) ${mutation.split(" ").slice(0, 4).join(" ")}`, denial(mutation, "23514"), "");
  }
}
