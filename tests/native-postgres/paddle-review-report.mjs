export function runPaddleReviewReport({ check, denial, a, b }) {
  const report = "public.paddle_review_report()";
  const row = `(${report}->0)`;
  const service = "set role service_role;";
  const keys = (value, expected) => `array(select jsonb_object_keys(${value}) order by 1)
    = array[${expected.split(" ").sort().map(key => "'" + key + "'").join(",")}]`;
  check("Review report gives oldest review with reason and timeline", `${service}
    select ${row}->>'adjustment_id'='ordered'
      and ${row}->'total_minor'='"1000"'::jsonb
      and ${row}->>'reason'='effective_adjustment'
      and ${row}->'event_timeline' @> '[{"event_id":"evt_reviewapproved","event_type":"adjustment.updated"}]'
      and ${row}->'quarantine' @> '[{"event_id":"evt_reviewconflict","reason":"adjustment_version_conflict"}]'`);
  check("Review report has exactly the permitted JSON keys", `${service} select
    ${keys(row, "adjustment_id transaction_id subscription_id user_id reason opened_at action status adjustment_type currency total_minor version duplicate_events event_timeline quarantine")}
    and ${keys(row + "->'event_timeline'->0", "event_id event_type occurred_at")}
    and ${keys(row + "->'quarantine'->0", "event_id reason recorded_at")}
    and ${keys("public.paddle_review_metrics()", "open_review_count oldest_open_review_opened_at quarantined_event_count unresolved_user_quarantine_count resolved_review_count")}
    and ${row}->'duplicate_events' = 'null'::jsonb`);
  check("Review report does not mix tenant B IDs into tenant A reviews", `
    begin;
    select public.apply_paddle_adjustment_event('evt_report_b','adjustment.updated',now(),'2026-01-04',
      'report_b','txn_other','refund','approved','full','USD','1000');
    ${service}
    select ${report} @> '[{"user_id":"${b}","transaction_id":"txn_other","adjustment_id":"report_b"}]'
      and bool_and(entry::text not like '%${b}%'
      and entry::text not like '%txn_other%' and entry::text not like '%sub_bbbbbbbbbbbbbbbbbbbbbbbb%'
      and entry::text not like '%evt_reviewrebind%' and entry::text not like '%evt_report_b%')
    from jsonb_array_elements(${report}) as entry where entry->>'user_id'='${a}';
    rollback;`, "review_required\nt");
  check("Review report resolution removes review and updates metrics", `
    begin; ${service}
    select public.resolve_paddle_adjustment_review('refund', 'Synthetic disposition');
    select not (${report} @> '[{"adjustment_id":"refund"}]')
      and (public.paddle_review_metrics()->>'resolved_review_count')::int = 1
      and (public.paddle_review_metrics()->>'open_review_count')::int = jsonb_array_length(${report})
      and public.paddle_review_metrics()->>'oldest_open_review_opened_at' = ${row}->>'opened_at'
      and (public.paddle_review_metrics()->>'quarantined_event_count')::int >= 3
      and (public.paddle_review_metrics()->>'unresolved_user_quarantine_count')::int = 2;
    rollback;`, "resolved\nt");
  check("Review report clamps all arrays and orders ties deterministically", `
    begin;
    insert into private.paddle_adjustments
    select 'bulk-' || lpad(i::text,3,'0'),transaction_id,version,action,status,adjustment_type,currency,total_minor,effective
    from private.paddle_adjustments cross join generate_series(1,220) i where adjustment_id='refund';
    insert into private.paddle_adjustment_reviews(adjustment_id,transaction_id,user_id,reason,opened_at)
    select adjustment_id,transaction_id,'${a}','partial','2020-01-01'
    from private.paddle_adjustments where adjustment_id like 'bulk-%';
    insert into private.paddle_webhook_events(event_id,event_type,occurred_at,paddle_transaction_id)
    select 'bulk-event-' || lpad(i::text,3,'0'),'adjustment.updated','2020-01-01','txn_review' from generate_series(1,21) i;
    insert into private.paddle_adjustment_quarantine(event_id,transaction_id,reason,recorded_at)
    select 'bulk-event-' || lpad(i::text,3,'0'),'txn_review','conflict','2020-01-01' from generate_series(1,21) i;
    ${service}
    select jsonb_array_length(${report}) = 50
      and jsonb_array_length(public.paddle_review_report(null)) = 50
      and jsonb_array_length(public.paddle_review_report(-1)) = 1
      and jsonb_array_length(public.paddle_review_report(999)) = 200
      and not exists (select from jsonb_array_elements(${report}) with ordinality as r(entry, i)
        where entry->>'adjustment_id' <> 'bulk-' || lpad(i::text,3,'0'))
      and jsonb_array_length(${row}->'event_timeline') = 20
      and ${row}->'event_timeline'->0->>'event_id' = 'bulk-event-001'
      and ${row}->'event_timeline'->19->>'event_id' = 'bulk-event-020'
      and jsonb_array_length(${row}->'quarantine') = 20
      and ${row}->'quarantine'->19->>'event_id' = 'bulk-event-020';
    rollback;`);
  for (const role of ["anon", "authenticated"]) {
    for (const fn of [report, "public.paddle_review_metrics()"]) {
      check(`Review operator ${role} denied ${fn} (42501)`,
        `set role ${role}; ${denial("select " + fn, "42501")}`, "");
    }
  }
}
