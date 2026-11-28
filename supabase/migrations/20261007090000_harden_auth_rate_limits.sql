-- S01 pre-merge security correction. Committed migrations are immutable
-- (CLAUDE.md and .claude/rules/database.md). Retain 20261006120000 and fix forward.
-- The user authorized removing the unsafe caller-configurable RPC during this
-- fix pass. No production migration is run by this task.
-- Fixed policies: password reset 5/15min, resend 3/15min. Subject only.
-- Counters are atomic, private, pruned opportunistically; boolean result only.
drop function if exists public.consume_auth_rate_limit(text, text, integer, integer);
-- Old draft scopes are disposable counters, not user data. Removing unknown
-- namespaces permits the fixed-policy CHECK and cannot grant extra authority.
delete from private.auth_rate_limits
 where scope not in ('password_reset', 'resend_confirmation');
alter table private.auth_rate_limits drop constraint auth_rate_limits_scope_check;
alter table private.auth_rate_limits add constraint auth_rate_limits_scope_check
 check (scope in ('password_reset', 'resend_confirmation'));
revoke all on table private.auth_rate_limits from public, anon, authenticated;
create index auth_rate_limits_expiry on private.auth_rate_limits (scope, window_started_at);
comment on table private.auth_rate_limits is
 'Fixed-policy auth counters. No public read/reset access.';

create or replace function public.consume_password_reset_rate_limit(p_subject text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_subject text;
  v_allowed boolean;
begin
  -- Match JavaScript trim's whitespace set, including tabs/newlines and NBSP.
  v_subject := lower(left(btrim(coalesce(p_subject, ''),
    U&'\0009\000A\000B\000C\000D\0020\00A0\1680\2000\2001\2002\2003\2004\2005\2006\2007\2008\2009\200A\2028\2029\202F\205F\3000\FEFF'), 320));
  if v_subject = '' then
    return false;
  end if;

  insert into private.auth_rate_limits (scope, subject, window_started_at, hits)
  values ('password_reset', v_subject, now(), 1)
  on conflict (scope, subject) do update
    set window_started_at = case
          when private.auth_rate_limits.window_started_at
               < now() - interval '15 minutes'
          then now()
          else private.auth_rate_limits.window_started_at
        end,
        hits = case
          when private.auth_rate_limits.window_started_at
               < now() - interval '15 minutes'
          then 1
          else least(private.auth_rate_limits.hits + 1, 6)
        end
  returning (hits <= 5) into v_allowed;

  delete from private.auth_rate_limits
   where scope = 'password_reset'
     and window_started_at < now() - interval '15 minutes';

  return v_allowed;
end;
$$;

comment on function public.consume_password_reset_rate_limit(text) is
  'Fixed policy: 5 password-reset emails per email address per 15 minutes. Caller supplies only the subject; returns true when the request is allowed.';

create or replace function public.consume_resend_confirmation_rate_limit(p_subject text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_subject text;
  v_allowed boolean;
begin
  v_subject := lower(left(btrim(coalesce(p_subject, ''),
    U&'\0009\000A\000B\000C\000D\0020\00A0\1680\2000\2001\2002\2003\2004\2005\2006\2007\2008\2009\200A\2028\2029\202F\205F\3000\FEFF'), 320));
  if v_subject = '' then
    return false;
  end if;

  insert into private.auth_rate_limits (scope, subject, window_started_at, hits)
  values ('resend_confirmation', v_subject, now(), 1)
  on conflict (scope, subject) do update
    set window_started_at = case
          when private.auth_rate_limits.window_started_at
               < now() - interval '15 minutes'
          then now()
          else private.auth_rate_limits.window_started_at
        end,
        hits = case
          when private.auth_rate_limits.window_started_at
               < now() - interval '15 minutes'
          then 1
          else least(private.auth_rate_limits.hits + 1, 4)
        end
  returning (hits <= 3) into v_allowed;

  delete from private.auth_rate_limits
   where scope = 'resend_confirmation'
     and window_started_at < now() - interval '15 minutes';

  return v_allowed;
end;
$$;

comment on function public.consume_resend_confirmation_rate_limit(text) is
  'Fixed policy: 3 confirmation resends per email address per 15 minutes. Caller supplies only the subject; returns true when the request is allowed.';

revoke execute on function public.consume_password_reset_rate_limit(text) from public;
grant execute on function public.consume_password_reset_rate_limit(text)
  to anon, authenticated, service_role;

revoke execute on function public.consume_resend_confirmation_rate_limit(text) from public;
grant execute on function public.consume_resend_confirmation_rate_limit(text)
  to anon, authenticated, service_role;
