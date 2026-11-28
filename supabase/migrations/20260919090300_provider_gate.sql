-- Phase 7 — provider gate / circuit breaker.
--
-- Design notes:
--   * No token bucket. This repository has no verified provider capacity or
--     refill rate, and inventing numbers would either throttle incorrectly or
--     contradict the real limits. Throughput is governed by explicit
--     configuration (worker job concurrency x instances x chunk concurrency).
--   * blocked_until comes from the provider's own Retry-After where it gave one,
--     otherwise from a configured operator backoff that doubles per consecutive
--     failure up to a cap.
--   * gate_key embeds a NON-SECRET account label. A credential, key prefix,
--     hash or fingerprint must never appear here, and the check constraint
--     enforces the shape rather than trusting callers.

create table private.provider_gate (
  gate_key text primary key
    check (gate_key ~ '^[a-z0-9][a-z0-9_.-]{0,31}:[A-Za-z0-9._:-]{1,64}:[a-z0-9][a-z0-9_-]{0,31}$'),
  state text not null default 'CLOSED' check (state in ('CLOSED', 'OPEN', 'HALF_OPEN')),
  blocked_until timestamptz,
  reason text check (reason is null or reason in ('RATE_LIMITED', 'AUTH', 'QUOTA', 'UNAVAILABLE')),
  consecutive_failures integer not null default 0 check (consecutive_failures >= 0),
  -- The single half-open probe. Always tied to a real acquired execution.
  probe_execution_id uuid,
  probe_started_at timestamptz,
  updated_at timestamptz not null default now(),
  constraint provider_gate_probe_pairing
    check ((state = 'HALF_OPEN') = (probe_execution_id is not null)),
  constraint provider_gate_probe_started
    check (probe_execution_id is null or probe_started_at is not null)
);

comment on table private.provider_gate is
  'Durable provider admission state. gate_key is provider:model:account_ref, where account_ref is a non-secret configured label.';
comment on column private.provider_gate.probe_execution_id is
  'HALF_OPEN is only ever entered together with a real job acquisition, so a probe can never own zero jobs.';

alter table private.provider_gate enable row level security;
revoke all on table private.provider_gate from public, anon, authenticated, service_role;

create function private.gate_auth_backoff_seconds() returns integer
language sql immutable set search_path = '' as $$ select 300 $$;

create function private.gate_max_backoff_seconds() returns integer
language sql immutable set search_path = '' as $$ select 3600 $$;

revoke execute on function private.gate_auth_backoff_seconds() from public, anon, authenticated, service_role;
revoke execute on function private.gate_max_backoff_seconds() from public, anon, authenticated, service_role;

-- Rejects anything credential-shaped in the account label. Belt and braces
-- alongside the gate_key check constraint and the worker-side validation.
create function private.assert_non_secret_account_ref(p_account_ref text)
returns void
language plpgsql
immutable
set search_path = ''
as $$
begin
  if p_account_ref is null or p_account_ref !~ '^[a-z0-9][a-z0-9_-]{0,31}$' then
    raise exception 'invalid_account_ref' using errcode = 'P0001';
  end if;
  if p_account_ref ~* '(sk|sb|pk|api|key|secret|token|bearer)[-_]' or length(p_account_ref) > 32 then
    raise exception 'invalid_account_ref' using errcode = 'P0001';
  end if;
end;
$$;

revoke execute on function private.assert_non_secret_account_ref(text) from public, anon, authenticated, service_role;

-- Admission decision for a gate key, evaluated inside the caller's transaction.
-- p_execution_id identifies the caller so the half-open probe holder (and only
-- it) is admitted while the gate is probing.
create function private.gate_admits(p_gate_key text, p_execution_id uuid)
returns boolean
language sql
stable
set search_path = ''
as $$
  select case
    when g.gate_key is null then true                         -- never tripped
    when g.state = 'CLOSED' then true
    when g.state = 'HALF_OPEN' then g.probe_execution_id = p_execution_id
    else false                                                -- OPEN
  end
  from (select 1) one
  left join private.provider_gate g on g.gate_key = p_gate_key;
$$;

revoke execute on function private.gate_admits(text, uuid) from public, anon, authenticated, service_role;

-- Records a provider-side failure and extends the block.
create function private.trip_provider_gate(
  p_gate_key text,
  p_reason text,
  p_retry_after_ms integer default null
)
returns timestamptz
language plpgsql
set search_path = ''
as $$
declare
  v_failures integer;
  v_seconds numeric;
  v_until timestamptz;
begin
  select coalesce(g.consecutive_failures, 0) + 1 into v_failures
    from private.provider_gate g where g.gate_key = p_gate_key;
  v_failures := coalesce(v_failures, 1);

  if p_retry_after_ms is not null and p_retry_after_ms >= 0 then
    -- The provider told us how long to wait; believe it.
    v_seconds := ceil(p_retry_after_ms::numeric / 1000.0);
  else
    v_seconds := least(
      private.gate_auth_backoff_seconds()::numeric * (2 ^ least(v_failures - 1, 16)),
      private.gate_max_backoff_seconds()::numeric
    );
  end if;
  v_until := now() + make_interval(secs => greatest(v_seconds, 1));

  insert into private.provider_gate as g (gate_key, state, blocked_until, reason, consecutive_failures, updated_at)
  values (p_gate_key, 'OPEN', v_until, p_reason, v_failures, now())
  on conflict (gate_key) do update
    set state = 'OPEN',
        blocked_until = greatest(excluded.blocked_until, g.blocked_until),
        reason = excluded.reason,
        consecutive_failures = g.consecutive_failures + 1,
        probe_execution_id = null,
        probe_started_at = null,
        updated_at = now()
  returning g.blocked_until into v_until;

  return v_until;
end;
$$;

revoke execute on function private.trip_provider_gate(text, text, integer) from public, anon, authenticated, service_role;

create function private.close_provider_gate(p_gate_key text)
returns void
language sql
set search_path = ''
as $$
  update private.provider_gate
     set state = 'CLOSED', blocked_until = null, reason = null,
         consecutive_failures = 0, probe_execution_id = null,
         probe_started_at = null, updated_at = now()
   where gate_key = p_gate_key;
$$;

revoke execute on function private.close_provider_gate(text) from public, anon, authenticated, service_role;
