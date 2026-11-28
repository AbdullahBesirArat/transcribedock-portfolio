-- S01 — bounded auth request limiter (password reset / confirmation resend).
--
-- Why a database limiter: the web tier is stateless serverless (Vercel), so an
-- in-memory counter does not survive across instances and cannot protect the
-- forgot-password and resend-confirmation endpoints. This is the smallest
-- compatible bounded alternative: a fixed-window counter per (scope, subject)
-- enforced inside Postgres, following the repo's established private-schema /
-- SECURITY DEFINER patterns.
--
-- Threat model and limits:
--   * subject is the client-supplied email (normalized, lowercased) — using it
--     avoids trusting proxy headers (an untrusted basis for a security
--     control) and reveals nothing: limiting a subject does not leak whether
--     an account exists.
--   * A malicious actor can still exhaust a victim's window by spamming the
--     public form; they could equally spam the underlying email send. GoTrue's
--     own max_frequency throttle, the per-hour email cap and the SMTP
--     provider's limits remain the outer ring. Documented, accepted residual.
--   * The counter table lives in the `private` schema, which the Data API does
--     not expose; the SECURITY DEFINER function below is the only writer.

create table private.auth_rate_limits (
  scope text not null check (char_length(scope) between 1 and 64),
  subject text not null check (char_length(subject) between 1 and 320),
  window_started_at timestamptz not null default now(),
  hits integer not null default 0 check (hits >= 0),
  primary key (scope, subject)
);

comment on table private.auth_rate_limits is
  'Fixed-window request counters for sensitive auth endpoints. Written only by public.consume_auth_rate_limit.';

create function public.consume_auth_rate_limit(
  p_scope text,
  p_subject text,
  p_limit integer,
  p_window_seconds integer
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_allowed boolean;
begin
  -- Clamp caller-supplied knobs so a misbehaving client cannot widen the
  -- window or raise the limit through this entry point. The subject is
  -- lowercased here so every caller counts the same address into the same
  -- bucket regardless of casing.
  p_limit := greatest(1, least(coalesce(p_limit, 1), 100));
  p_window_seconds := greatest(1, least(coalesce(p_window_seconds, 1), 86400));
  p_scope := left(coalesce(p_scope, ''), 64);
  p_subject := lower(left(coalesce(p_subject, ''), 320));

  if p_scope = '' or p_subject = '' then
    return false;
  end if;

  -- Reset a window that has fully elapsed. Single row, so the row lock held
  -- until the end of the statement (and this function call) serializes
  -- concurrent requests for the same subject.
  update private.auth_rate_limits
     set window_started_at = now(),
         hits = 0
   where scope = p_scope
     and subject = p_subject
     and window_started_at < now() - make_interval(secs => p_window_seconds);

  -- Consume one slot: insert the first hit, or increment within the window.
  insert into private.auth_rate_limits (scope, subject, window_started_at, hits)
  values (p_scope, p_subject, now(), 1)
  on conflict (scope, subject) do update
    set hits = private.auth_rate_limits.hits + 1;

  select hits <= p_limit
    into v_allowed
    from private.auth_rate_limits
   where scope = p_scope
     and subject = p_subject;

  return v_allowed;
end;
$$;

comment on function public.consume_auth_rate_limit(text, text, integer, integer) is
  'Atomically consume one slot of a fixed window for (scope, subject); returns true when the request is allowed.';

revoke execute on function public.consume_auth_rate_limit(text, text, integer, integer) from public;
grant execute on function public.consume_auth_rate_limit(text, text, integer, integer) to anon;
grant execute on function public.consume_auth_rate_limit(text, text, integer, integer) to authenticated;
-- Integration harnesses authenticate with the secret key; the limiter is not
-- an authorization boundary, so the service role keeps execute as well.
grant execute on function public.consume_auth_rate_limit(text, text, integer, integer) to service_role;
