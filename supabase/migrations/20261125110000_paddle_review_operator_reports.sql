-- NOT APPLIED — requires explicit human approval
create function public.paddle_review_report(p_limit int default 50) returns jsonb
language sql stable security definer set search_path = '' as $$
  with open_reviews as (
    select adjustment_id, transaction_id, user_id, reason, opened_at
    from private.paddle_adjustment_reviews where status = 'open'
    order by opened_at, adjustment_id
    limit greatest(1, least(coalesce(p_limit, 50), 200))
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'adjustment_id', r.adjustment_id, 'transaction_id', r.transaction_id,
    'subscription_id', t.subscription_id, 'user_id', r.user_id,
    'reason', r.reason, 'opened_at', r.opened_at,
    'action', a.action, 'status', a.status, 'adjustment_type', a.adjustment_type,
    'currency', a.currency, 'total_minor', a.total_minor::text, 'version', a.version,
    'duplicate_events', null::integer,
    'event_timeline', (
      select coalesce(jsonb_agg(to_jsonb(e) order by e.occurred_at, e.event_id), '[]'::jsonb)
      from (
        select event_id, event_type, occurred_at from private.paddle_webhook_events
        where paddle_transaction_id = r.transaction_id
        order by occurred_at, event_id limit 20
      ) e
    ),
    'quarantine', (
      select coalesce(jsonb_agg(to_jsonb(q) order by q.recorded_at, q.event_id), '[]'::jsonb)
      from (
        select event_id, reason, recorded_at from private.paddle_adjustment_quarantine
        where transaction_id = r.transaction_id
        order by recorded_at, event_id limit 20
      ) q
    )
  ) order by r.opened_at, r.adjustment_id), '[]'::jsonb)
  from open_reviews r
  join private.paddle_adjustments a
    on a.adjustment_id = r.adjustment_id and a.transaction_id = r.transaction_id
  join private.paddle_credit_transactions t on t.transaction_id = r.transaction_id;
$$;

create function public.paddle_review_metrics() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'open_review_count', r.open_count,
    'oldest_open_review_opened_at', r.oldest_opened_at,
    'quarantined_event_count', q.total,
    'unresolved_user_quarantine_count', q.unresolved,
    'resolved_review_count', r.resolved_count
  )
  from (
    select count(*) filter (where status = 'open') as open_count,
      min(opened_at) filter (where status = 'open') as oldest_opened_at,
      count(*) filter (where status = 'resolved') as resolved_count
    from private.paddle_adjustment_reviews
  ) r
  cross join (
    select count(*) as total, count(*) filter (where reason = 'unresolved_user') as unresolved
    from private.paddle_adjustment_quarantine
  ) q;
$$;

revoke all on function public.paddle_review_report(int), public.paddle_review_metrics()
  from public, anon, authenticated, service_role;
grant execute on function public.paddle_review_report(int), public.paddle_review_metrics() to service_role;
